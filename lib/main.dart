import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';
import 'package:window_manager/window_manager.dart';

import 'src/app_controller.dart';
import 'src/config/credential_store.dart';
import 'src/config/settings.dart';
import 'src/notify/notifier.dart';
import 'src/reolink/event_poller.dart';
import 'src/ui/home_screen.dart';
import 'src/ui/live_view.dart';

Future<void> main() async {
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
        await windowManager.show();
      },
    );
  }

  final settings = await Settings.load();
  final credentials = await CredentialStore.open();
  runApp(DoorbellApp(settings: settings, credentials: credentials));
}

class DoorbellApp extends StatefulWidget {
  const DoorbellApp({
    super.key,
    required this.settings,
    required this.credentials,
  });

  final Settings settings;
  final CredentialStore credentials;

  @override
  State<DoorbellApp> createState() => _DoorbellAppState();
}

class _DoorbellAppState extends State<DoorbellApp> {
  final _navigator = GlobalKey<NavigatorState>();
  late final Notifier _notifier;
  late final AppController _controller;
  StreamSubscription<DoorbellEvent>? _openSub;
  bool _liveOpen = false;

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
    unawaited(_controller.start());
  }

  @override
  void dispose() {
    _openSub?.cancel();
    _controller.dispose();
    super.dispose();
  }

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

  /// Brings the window in front of whatever the user was doing. On a door
  /// notification this is the whole point, so it is deliberate, not polite.
  Future<void> _raiseWindow() async {
    if (!(Platform.isLinux || Platform.isWindows || Platform.isMacOS)) return;
    try {
      if (await windowManager.isMinimized()) await windowManager.restore();
      await windowManager.show();
      await windowManager.focus();
    } catch (_) {
      // Window manager may refuse focus stealing; the notification still fired.
    }
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Reolink doorbell',
      navigatorKey: _navigator,
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorSchemeSeed: const Color(0xFF2E7D32),
        useMaterial3: true,
      ),
      darkTheme: ThemeData(
        colorSchemeSeed: const Color(0xFF2E7D32),
        brightness: Brightness.dark,
        useMaterial3: true,
      ),
      home: HomeScreen(
        controller: _controller,
        settings: widget.settings,
        onOpenLive: () => _openLive(),
      ),
    );
  }
}
