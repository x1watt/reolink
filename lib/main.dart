import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

import 'src/app_controller.dart';
import 'src/config/credential_store.dart';
import 'src/config/settings.dart';
import 'src/debug/debug_server.dart';
import 'src/notify/notifier.dart';
import 'src/reolink/event_poller.dart';
import 'src/ui/home_screen.dart';
import 'src/ui/live_view.dart';

Future<void> main(List<String> args) async {
  // Started by the autostart entry at login, the window would otherwise jump
  // in front of whatever you are doing every boot. Minimised it still polls,
  // and a ring raises it.
  final startMinimized = args.contains('--start-minimized');
  final debugApi = _debugApiPort(args);
  final debugApiPublic = args.contains('--debug-api-public');

  WidgetsFlutterBinding.ensureInitialized();
  MediaKit.ensureInitialized();

  final isDesktop = Platform.isLinux || Platform.isWindows || Platform.isMacOS;
  if (isDesktop) {
    await windowManager.ensureInitialized();
    await windowManager.waitUntilReadyToShow(
      const WindowOptions(
        size: Size(1000, 720),
        minimumSize: Size(560, 480),
        title: 'Reolink doorbell',
      ),
      () async {
        if (!startMinimized) await windowManager.show();
      },
    );
  }

  final settings = await Settings.load();
  final credentials = await CredentialStore.open();
  runApp(
    DoorbellApp(
      settings: settings,
      credentials: credentials,
      startMinimized: startMinimized && isDesktop,
      debugApiPort: debugApi,
      debugApiPublic: debugApiPublic,
    ),
  );
}

/// Reads `--debug-api` (default 8787) or `--debug-api=<port>`; null if absent.
/// On by default in debug builds so the control API is always there while
/// developing; release builds must pass the flag.
int? _debugApiPort(List<String> args) {
  for (final a in args) {
    if (a == '--debug-api') return 8787;
    if (a.startsWith('--debug-api=')) {
      return int.tryParse(a.substring('--debug-api='.length)) ?? 8787;
    }
  }
  var isDebug = false;
  assert(() {
    isDebug = true;
    return true;
  }());
  return isDebug ? 8787 : null;
}

class DoorbellApp extends StatefulWidget {
  const DoorbellApp({
    super.key,
    required this.settings,
    required this.credentials,
    this.startMinimized = false,
    this.debugApiPort,
    this.debugApiPublic = false,
  });

  final Settings settings;
  final CredentialStore credentials;
  final bool startMinimized;
  final int? debugApiPort;
  final bool debugApiPublic;

  @override
  State<DoorbellApp> createState() => _DoorbellAppState();
}

class _DoorbellAppState extends State<DoorbellApp>
    with WindowListener, TrayListener {
  final _navigator = GlobalKey<NavigatorState>();
  late final Notifier _notifier;
  late final AppController _controller;
  StreamSubscription<DoorbellEvent>? _openSub;
  bool _liveOpen = false;
  // True while the app raises its own window (a ring popup, tray open), so the
  // resulting focus event is not mistaken for the user acknowledging alerts.
  bool _autoRaising = false;

  @override
  void initState() {
    super.initState();
    _notifier = Notifier(onOpenRequested: () => _openLive());
    _controller = AppController(
      settings: widget.settings,
      credentials: widget.credentials,
      notifier: _notifier,
    );
    _openSub = _controller.openLiveView.listen((event) {
      _openLive(headline: '${event.trigger.label} at the door');
    });
    if (Platform.isLinux || Platform.isWindows || Platform.isMacOS) {
      // Intercept the close button so the camera session is handed back
      // instead of being left dangling until its lease expires.
      windowManager.addListener(this);
      unawaited(windowManager.setPreventClose(true));
    }
    unawaited(_controller.start());
    _maybeStartDebugServer();
    _controller.addListener(_refreshTray);
    if (Platform.isLinux || Platform.isWindows || Platform.isMacOS) {
      unawaited(_initTray());
    }
    if (widget.startMinimized) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _goToBackground());
    }
  }

  DebugServer? _debug;

  void _maybeStartDebugServer() {
    final port = widget.debugApiPort;
    if (port == null) return;
    final server = DebugServer(
      controller: _controller,
      settings: widget.settings,
      port: port,
      public: widget.debugApiPublic,
      onOpenLive: ({String? headline}) => _openLive(headline: headline),
      onCloseLive: () => _navigator.currentState?.popUntil((r) => r.isFirst),
    );
    _debug = server;
    unawaited(server.start());
  }

  @override
  void dispose() {
    _debug?.stop();
    _controller.removeListener(_refreshTray);
    trayManager.removeListener(this);
    unawaited(trayManager.destroy());
    windowManager.removeListener(this);
    _openSub?.cancel();
    _controller.dispose();
    super.dispose();
  }

  // ---- system tray -------------------------------------------------------

  int _trayUnread = -1; // forces the first refresh to run

  Future<void> _initTray() async {
    trayManager.addListener(this);
    // Each call is isolated: on GNOME/ayatana setToolTip throws (the item has
    // no ToolTip property), and it must not stop the icon or — the important
    // one — the context menu from being set. An empty menu is why clicking the
    // icon did nothing: GNOME shows the menu on click, so no items means no
    // reaction.
    await _tray(() => trayManager.setIcon('assets/tray/tray.png'));
    await _buildTrayMenu();
    await _tray(() => trayManager.setToolTip('Reolink doorbell'));
  }

  Future<void> _tray(Future<void> Function() op) async {
    try {
      await op();
    } catch (_) {
      // Unsupported on this desktop; keep going.
    }
  }

  Future<void> _buildTrayMenu() async {
    await trayManager.setContextMenu(
      Menu(
        items: [
          MenuItem(key: 'open', label: 'Open Reolink doorbell'),
          MenuItem(key: 'ring', label: 'Test ring'),
          MenuItem.separator(),
          MenuItem(key: 'quit', label: 'Quit'),
        ],
      ),
    );
  }

  /// Reflects the unread count on the tray icon and tooltip.
  void _refreshTray() {
    final unread = _controller.unread;
    if (unread == _trayUnread) return;
    _trayUnread = unread;
    if (!(Platform.isLinux || Platform.isWindows || Platform.isMacOS)) return;
    final icon = unread <= 0
        ? 'assets/tray/tray.png'
        : unread > 9
        ? 'assets/tray/tray_9plus.png'
        : 'assets/tray/tray_$unread.png';
    final tip = unread <= 0
        ? 'Reolink doorbell'
        : '$unread missed ${unread == 1 ? 'alert' : 'alerts'} at the door';
    () async {
      await _tray(() => trayManager.setIcon(icon));
      await _tray(() => trayManager.setToolTip(tip));
    }();
  }

  @override
  void onTrayIconMouseDown() => _showFromTray();

  @override
  void onTrayIconRightMouseDown() => trayManager.popUpContextMenu();

  @override
  void onTrayMenuItemClick(MenuItem item) {
    switch (item.key) {
      case 'open':
        _showFromTray();
      case 'ring':
        unawaited(_controller.simulateRing());
      case 'quit':
        unawaited(_quit());
    }
  }

  /// Brings the window up from the tray and clears the unread badge.
  Future<void> _showFromTray() async {
    await _raiseWindow();
    _controller.markSeen();
  }

  bool _quitting = false;

  Future<void> _quit() async {
    _quitting = true;
    await _controller.shutdown();
    await trayManager.destroy();
    await windowManager.destroy();
  }

  @override
  void onWindowClose() async {
    if (_quitting) return;
    // Closing the window hides it to the tray so the doorbell keeps being
    // watched; the tray's Quit item is the way to actually exit.
    await windowManager.hide();
  }

  @override
  void onWindowFocus() {
    if (_autoRaising) return; // our own raise, not the user looking
    _controller.markSeen();
  }

  @override
  void onWindowRestore() => _controller.markSeen();

  Future<void> _openLive({String? headline}) async {
    final config = _controller.config;
    if (config == null) return;
    await _raiseWindow();
    if (_liveOpen) return;
    final navigator = _navigator.currentState;
    if (navigator == null) return;
    _liveOpen = true;
    await navigator.push(
      MaterialPageRoute<void>(
        builder: (_) => LiveViewScreen(
          config: config,
          settings: widget.settings,
          headline: headline,
        ),
      ),
    );
    _liveOpen = false;
  }

  /// Gets out of the way at login.
  ///
  /// hide() alone is not enough. GTK maps the window when the first frame is
  /// rendered, and some window managers ignore the hide entirely, so the
  /// result is verified and minimise is used as the fallback.
  Future<void> _goToBackground() async {
    try {
      await Future<void>.delayed(const Duration(milliseconds: 400));
      await windowManager.hide();
      if (await windowManager.isVisible()) {
        await windowManager.show();
        await windowManager.minimize();
      }
    } catch (_) {
      // Never fail startup over window placement; it still polls either way.
    }
  }

  /// Brings the window in front of whatever the user was doing. On a door
  /// notification this is the whole point, so it is deliberate, not polite.
  Future<void> _raiseWindow() async {
    if (!(Platform.isLinux || Platform.isWindows || Platform.isMacOS)) return;
    _autoRaising = true;
    try {
      if (await windowManager.isMinimized()) await windowManager.restore();
      await windowManager.show();
      await windowManager.focus();
    } catch (_) {
      // Window manager may refuse focus stealing; the notification still fired.
    } finally {
      // Clear the guard after the focus event has had time to arrive, so a
      // later genuine focus still counts as the user acknowledging alerts.
      Future<void>.delayed(const Duration(milliseconds: 1200), () {
        _autoRaising = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Reolink doorbell',
      navigatorKey: _navigator,
      debugShowCheckedModeBanner: false,
      theme: _blackTheme,
      darkTheme: _blackTheme,
      themeMode: ThemeMode.dark,
      home: HomeScreen(
        controller: _controller,
        settings: widget.settings,
        onOpenLive: () => _openLive(),
      ),
    );
  }
}

/// Black on purpose: this window can be thrown in front of you at night, and
/// a bright surface around a door camera is unpleasant. The camera picture
/// stays the only bright thing on screen.
final ThemeData _blackTheme = () {
  const scheme = ColorScheme.dark(
    primary: Color(0xFFE6E6E6),
    onPrimary: Color(0xFF0A0A0A),
    secondary: Color(0xFFB0B0B0),
    onSecondary: Color(0xFF0A0A0A),
    surface: Color(0xFF0E0E0E),
    onSurface: Color(0xFFE6E6E6),
    surfaceContainerHighest: Color(0xFF1A1A1A),
    error: Color(0xFFFF6B6B),
    onError: Color(0xFF1A0000),
    errorContainer: Color(0xFF8B0000),
    onErrorContainer: Color(0xFFFFE6E6),
    outline: Color(0xFF3A3A3A),
  );
  return ThemeData(
    useMaterial3: true,
    brightness: Brightness.dark,
    colorScheme: scheme,
    scaffoldBackgroundColor: Colors.black,
    canvasColor: Colors.black,
    appBarTheme: const AppBarTheme(
      backgroundColor: Colors.black,
      foregroundColor: Color(0xFFE6E6E6),
      elevation: 0,
    ),
    cardTheme: const CardThemeData(
      color: Color(0xFF121212),
      elevation: 0,
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.all(Radius.circular(12)),
        side: BorderSide(color: Color(0xFF2A2A2A)),
      ),
    ),
    chipTheme: const ChipThemeData(
      backgroundColor: Color(0xFF161616),
      side: BorderSide(color: Color(0xFF2A2A2A)),
    ),
    dividerColor: const Color(0xFF2A2A2A),
    sliderTheme: const SliderThemeData(
      activeTrackColor: Color(0xFFE6E6E6),
      thumbColor: Color(0xFFE6E6E6),
      inactiveTrackColor: Color(0xFF2A2A2A),
    ),
    switchTheme: SwitchThemeData(
      thumbColor: WidgetStateProperty.resolveWith(
        (s) => s.contains(WidgetState.selected)
            ? const Color(0xFF0A0A0A)
            : const Color(0xFF8A8A8A),
      ),
      trackColor: WidgetStateProperty.resolveWith(
        (s) => s.contains(WidgetState.selected)
            ? const Color(0xFFE6E6E6)
            : const Color(0xFF1A1A1A),
      ),
    ),
  );
}();
