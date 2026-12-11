import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'config/credential_store.dart';
import 'config/device_config.dart';
import 'config/settings.dart';
import 'ml/face_service.dart';
import 'notify/notifier.dart';
import 'reolink/discovery.dart';
import 'reolink/event_poller.dart';
import 'reolink/reolink_api.dart';
import 'storage/capture_store.dart';
import 'storage/face_store.dart';
import 'storage/prebuffer.dart';
import 'xprs/xprs_client.dart';
import 'xprs/xprs_wire.dart';

class LogLine {
  LogLine(this.at, this.text);
  final DateTime at;
  final String text;
}

/// Result of running face recognition on one event's frame.
class _FaceOutcome {
  const _FaceOutcome(this.facesFound, this.match);
  final int facesFound;
  final FaceMatch? match;
}

/// Owns the doorbell connection and turns triggers into user-visible actions.
class AppController extends ChangeNotifier {
  AppController({
    required this.settings,
    required this.credentials,
    required this.notifier,
  });

  final Settings settings;
  final CredentialStore credentials;
  final Notifier notifier;

  final _discovery = DoorbellDiscovery();
  final _log = <LogLine>[];
  final _captures = <Capture>[];

  DeviceConfig? _config;
  ReolinkApi? _api;
  EventPoller? _poller;
  CaptureStore? _store;
  final PreBuffer _preBuffer = PreBuffer();
  final XprsClient _xprs = XprsClient();
  DeviceInfo? _info;

  PollerStatus _status = PollerStatus.stopped;
  String? _statusMessage;
  DateTime? _lastPoll;
  EventSnapshot? _lastSnapshot;
  double _searchProgress = 0;
  final Map<DoorbellTrigger, DateTime> _lastFired = {};
  DateTime? _lastMotionFaceScan;
  bool _wasMuted = false;

  /// Notifications raised while the window was not in front of the user. Shown
  /// as a badge on the system-tray icon; cleared when the window is brought up.
  int _unread = 0;
  DoorbellTrigger? _lastUnreadTrigger;
  int _popupRequests = 0; // times the app was asked to pop to the front

  /// Raised when a trigger should bring the live view to the front.
  final _openLiveView = StreamController<DoorbellEvent>.broadcast();
  Stream<DoorbellEvent> get openLiveView => _openLiveView.stream;

  /// Bumped whenever new faces are filed, so the Faces tab can live-refresh.
  final ValueNotifier<int> facesRevision = ValueNotifier<int>(0);

  DeviceConfig? get config => _config;
  DeviceInfo? get deviceInfo => _info;
  PollerStatus get status => _status;
  String? get statusMessage => _statusMessage;
  DateTime? get lastPoll => _lastPoll;
  EventSnapshot? get lastSnapshot => _lastSnapshot;
  double get searchProgress => _searchProgress;
  List<LogLine> get log => List.unmodifiable(_log.reversed);
  List<Capture> get captures => List.unmodifiable(_captures.reversed);
  bool get isConfigured => _config != null;

  int get unread => _unread;
  int get popupRequests => _popupRequests;
  DoorbellTrigger? get lastUnreadTrigger => _lastUnreadTrigger;

  /// The live API client, for screens that talk to the camera directly.
  ReolinkApi? get api => _api;

  /// Where snapshots and clips are saved, for the gallery.
  CaptureStore get captureStore =>
      _store ??= CaptureStore(directoryOverride: settings.captureDir);

  final FaceService _faceService = FaceService();
  FaceStore? _faceStore;

  /// On-device face detector/embedder, shared across reconnects.
  FaceService get faceService => _faceService;

  /// The labeled per-person face folders + recognizer, for the Faces tab.
  FaceStore get faceStore => _faceStore ??= FaceStore(
    directoryOverride: settings.facesDir,
    service: _faceService,
  );

  /// Public log hook for UI-layer diagnostics (e.g. tray events).
  void logDebug(String text) => _addLog(text);

  void _addLog(String text) {
    _log.add(LogLine(DateTime.now(), text));
    if (_log.length > 300) _log.removeRange(0, _log.length - 300);
    notifyListeners();
  }

  Future<void> start() async {
    await notifier.init();
    final loaded = await credentials.load();
    if (loaded == null) {
      _addLog('No credentials yet. Add them in Settings.');
      return;
    }
    await connect(loaded);
  }

  Timer? _muteTicker;
  Timer? _reconnectTimer;

  /// Retries connect() after a delay while the doorbell is unreachable, so the
  /// app self-heals when the network returns (sleep/resume, Wi-Fi reconnect).
  void _scheduleReconnect(DeviceConfig config) {
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(const Duration(seconds: 15), () {
      _addLog('Retrying connection to the doorbell...');
      unawaited(connect(config));
    });
  }

  Future<void> connect(DeviceConfig config) async {
    await _teardown();
    // Flip mute state and refresh the tray/menu around expiry.
    _muteTicker ??= Timer.periodic(const Duration(seconds: 30), (_) {
      if (_wasMuted != settings.isMuted) {
        _wasMuted = settings.isMuted;
        if (!_wasMuted) _addLog('Doorbell unmuted');
        notifyListeners();
      }
    });
    _config = config;
    _store = CaptureStore(directoryOverride: settings.captureDir);
    _status = PollerStatus.searching;
    _statusMessage = 'Locating doorbell';
    notifyListeners();

    final located = await _discovery.locate(
      config,
      onProgress: (p) {
        _searchProgress = p;
        notifyListeners();
      },
      onLog: _addLog,
    );
    if (located == null) {
      _status = PollerStatus.error;
      final why = _discovery.lastError;
      _statusMessage = why == null
          ? 'Doorbell not found on the LAN'
          : 'Doorbell not confirmed: $why';
      if (why != null) _addLog('Identity check failed: $why');
      notifyListeners();
      // Keep trying: the network may be down (sleep/resume, Wi-Fi dropped) and
      // will come back. Without this the app would sit dead until restarted.
      _scheduleReconnect(config);
      return;
    }

    _config = located;
    await credentials.save(located);
    // Optional rolling recording so a ring clip can include the seconds before
    // the press. Off by default — it would hold a constant RTSP connection to
    // the doorbell and contend with the live view.
    if (settings.preBufferEnabled) {
      unawaited(_preBuffer.start(located.rtspUrl()));
    }
    final api = ReolinkApi(located);
    _api = api;
    try {
      _info = await api.getDeviceInfo();
      _addLog(
        'Connected to ${_info!.model} "${_info!.name}" '
        'at ${located.host} (fw ${_info!.firmware})',
      );
    } catch (e) {
      _addLog('Connected but GetDevInfo failed: $e');
    }

    final poller = EventPoller(api: api, interval: settings.pollInterval)
      ..onLost = _rediscover;
    _poller = poller;
    poller.events.listen(_handleEvent);
    poller.states.listen((s) {
      _status = s.status;
      _statusMessage = s.message;
      _lastPoll = s.lastPoll ?? _lastPoll;
      notifyListeners();
    });
    poller.snapshots.listen((s) {
      _lastSnapshot = s;
      notifyListeners();
    });
    poller.start();
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
  }

  Future<void> _rediscover() async {
    final current = _config;
    if (current == null) return;
    _addLog('Connection lost, re-scanning the LAN for the doorbell');
    final located = await _discovery.locate(
      current,
      onProgress: (p) {
        _searchProgress = p;
        notifyListeners();
      },
      onLog: _addLog,
    );
    if (located == null) {
      _addLog('Still not found; will keep retrying');
      return;
    }
    _config = located;
    await credentials.save(located);
    final api = _api;
    if (api != null) {
      api.config = located;
      api.invalidateToken();
    }
    _addLog('Doorbell moved to ${located.host}');
    notifyListeners();
  }

  Future<void> _handleEvent(DoorbellEvent event) async {
    if (!settings.triggerEnabled(event.trigger)) return;
    final last = _lastFired[event.trigger];
    if (last != null && event.at.difference(last) < settings.cooldown) return;
    _lastFired[event.trigger] = event.at;

    final isRing = event.trigger == DoorbellTrigger.visitor;
    final muted = settings.isMuted;
    _addLog('${event.trigger.label} triggered${muted ? ' (muted)' : ''}');

    // Recording happens whether or not we are muted, so nothing is missed.
    var wantFaces = settings.faceCaptureFor(event.trigger);
    // Motion fires far more often than the doorbell or a person detection, so
    // face analysis on motion is throttled: at most once per 30 seconds. Rings
    // and person detections are always analysed immediately.
    if (wantFaces && event.trigger == DoorbellTrigger.motion) {
      final last = _lastMotionFaceScan;
      if (last != null &&
          event.at.difference(last) < const Duration(seconds: 30)) {
        wantFaces = false;
      } else {
        _lastMotionFaceScan = event.at;
      }
    }
    Uint8List? jpeg;
    if (settings.saveSnapshot || wantFaces) {
      jpeg = await _grabSnapshot();
    }
    String? snapshotPath;
    if (jpeg != null && settings.saveSnapshot) {
      snapshotPath = await _saveSnapshot(event, jpeg);
    }
    _FaceOutcome? faces;
    if (jpeg != null && wantFaces) {
      faces = await _recognizeFaces(event, jpeg, snapshotPath);
    }
    if (settings.saveClip) _enqueueClip(event);

    // The unread badge is a passive tally, not a disturbance, so it counts
    // even while muted — that is exactly "what I missed".
    _unread++;
    _lastUnreadTrigger = event.trigger;
    notifyListeners();

    // Everything below disturbs the user, so mute skips it.
    if (muted) return;

    if (settings.playChime && isRing) unawaited(notifier.playChime());

    await notifier.showRing(
      title: _ringTitle(event, isRing, faces),
      body: _formatTime(event.at),
      thumbnailPath: snapshotPath,
      urgent: isRing,
    );

    // The doorbell button and a detected person bring the app to the front.
    // Motion and other AI detections still notify and record, but must not
    // interrupt with a popup.
    final popsUp =
        event.trigger == DoorbellTrigger.visitor ||
        event.trigger == DoorbellTrigger.person;
    if (settings.ringAction == RingAction.popup && popsUp) {
      _popupRequests++;
      _openLiveView.add(event);
    }

    if (settings.xprsForwards(event.trigger)) unawaited(_forwardToXprs(event));
  }

  /// Broadcasts a doorbell event to every XPRS station on the LAN.
  ///
  /// Best-effort: the doorbell path must never wait on or be broken by the
  /// bridge, so this only ever logs its outcome.
  Future<void> _forwardToXprs(DoorbellEvent event) async {
    final wire = XprsWire.build(
      from: settings.xprsCallsign,
      message: 'Someone at the front door',
      scopeLocal: settings.xprsScopeLocal,
      at: event.at,
    );
    try {
      final ok = await _xprs.broadcast(wire);
      _addLog(
        ok
            ? 'XPRS: broadcast on the LAN'
            : 'XPRS: broadcast failed (no interface took it)',
      );
    } catch (e) {
      _addLog('XPRS: broadcast error $e');
    }
  }

  /// Sends a one-off test broadcast, for the settings screen.
  Future<bool> sendXprsTest() async {
    final wire = XprsWire.build(
      from: settings.xprsCallsign,
      message: 'Doorbell bridge test',
      scopeLocal: settings.xprsScopeLocal,
    );
    final ok = await _xprs.broadcast(wire);
    _addLog(ok ? 'XPRS: test broadcast sent' : 'XPRS: test broadcast failed');
    return ok;
  }

  /// Fetches one JPEG frame from the camera, or null on failure. Shared by the
  /// saved snapshot and face recognition so the doorbell is only asked once.
  Future<Uint8List?> _grabSnapshot() async {
    final api = _api;
    if (api == null) return null;
    try {
      return await api.snapshot();
    } catch (e) {
      _addLog('Snapshot failed: $e');
      return null;
    }
  }

  Future<String?> _saveSnapshot(DoorbellEvent event, Uint8List jpeg) async {
    final store = _store;
    if (store == null) return null;
    try {
      final path = await store.writeSnapshot(
        event.at,
        event.trigger.name,
        jpeg,
      );
      _captures.add(
        Capture(at: event.at, trigger: event.trigger.label, snapshotPath: path),
      );
      notifyListeners();
      return path;
    } catch (e) {
      _addLog('Snapshot save failed: $e');
      return null;
    }
  }

  /// Detects faces in the frame, files each crop in the labeling inbox, and
  /// returns what was recognized so the notification can name the visitor.
  Future<_FaceOutcome> _recognizeFaces(
    DoorbellEvent event,
    Uint8List jpeg,
    String? source,
  ) async {
    try {
      final hits = await _faceService.analyze(jpeg);
      if (hits.isEmpty) return const _FaceOutcome(0, null);
      FaceMatch? best;
      var i = 0;
      for (final hit in hits) {
        await faceStore.saveToInbox(
          hit,
          event.trigger.name,
          event.at,
          index: i++,
          source: source,
          fullJpeg: jpeg,
        );
        final m = faceStore.classify(
          hit.embedding,
          settings.faceMatchThreshold,
        );
        if (m != null && (best == null || m.score > best.score)) best = m;
      }
      _addLog(
        best != null
            ? 'Recognized ${best.label} (${(best.score * 100).round()}%)'
            : '${hits.length} face(s) seen, no match',
      );
      facesRevision.value++;
      notifyListeners();
      return _FaceOutcome(hits.length, best);
    } catch (e) {
      _addLog('Face recognition error: $e');
      return const _FaceOutcome(0, null);
    }
  }

  String _ringTitle(DoorbellEvent event, bool isRing, _FaceOutcome? faces) {
    if (faces != null && faces.match != null) {
      return '${faces.match!.label} at the front door';
    }
    if (faces != null && faces.facesFound > 0) {
      return isRing ? 'Unknown visitor' : 'Unknown person at the door';
    }
    return isRing
        ? 'Someone is at the door'
        : '${event.trigger.label} at the door';
  }

  /// Clips run one at a time, with at most one waiting.
  ///
  /// Each clip is an ffmpeg RTSP session, and the doorbell only allows a few at
  /// once. A motion burst used to stack them, starve the live view and leave
  /// the camera refusing new sessions until the app was restarted.
  Future<void> _clipChain = Future<void>.value();
  bool _clipQueued = false;

  void _enqueueClip(DoorbellEvent event) {
    if (_clipQueued) {
      _addLog('Clip skipped, one is already waiting');
      return;
    }
    _clipQueued = true;
    _clipChain = _clipChain
        .then((_) async {
          _clipQueued = false;
          await _recordClip(event);
        })
        .catchError((Object e) {
          _clipQueued = false;
          _addLog('Clip recording failed: $e');
        });
  }

  Future<void> _recordClip(DoorbellEvent event) async {
    final config = _config, store = _store;
    if (config == null || store == null) return;
    if (!await CaptureStore.hasFfmpeg()) {
      _addLog('ffmpeg not installed, skipping clip recording');
      return;
    }
    // The rolling buffer gives us footage from before the event, so a ring
    // clip spans the approach and the moments after. If the buffer is not
    // running (just started, or ffmpeg missing) fall back to a post-only clip.
    String? path;
    final outPath = await store.clipPath(event.at, event.trigger.name);
    if (_preBuffer.isRunning) {
      path = await _preBuffer.captureAround(
        event.at,
        outPath,
        pre: settings.clipPreSeconds,
        post: settings.clipPostSeconds,
      );
    }
    path ??= await store.recordClip(
      at: event.at,
      trigger: event.trigger.name,
      // Record from the substream: light on the doorbell and it does not fight
      // the (HD) live view that pops up on the same ring.
      rtspUrl: config.rtspUrl(main: false),
      seconds: settings.clipPreSeconds + settings.clipPostSeconds,
    );
    if (path == null) {
      _addLog('Clip recording failed');
      return;
    }
    for (final c in _captures.reversed) {
      if (c.at == event.at) {
        c.clipPath = path;
        break;
      }
    }
    _addLog('Saved clip ${path.split(Platform.pathSeparator).last}');
  }

  static String _formatTime(DateTime at) {
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(at.hour)}:${two(at.minute)}:${two(at.second)}';
  }

  bool get isMuted => settings.isMuted;
  Duration? get muteRemaining => settings.muteRemaining;

  Future<void> muteFor(Duration d) async {
    await settings.muteFor(d);
    _wasMuted = true;
    _addLog('Doorbell muted for ${_fmtDuration(d)}');
    notifyListeners();
  }

  Future<void> unmute() async {
    await settings.unmute();
    _wasMuted = false;
    _addLog('Doorbell unmuted');
    notifyListeners();
  }

  static String fmtShort(Duration d) => _fmtDuration(d);

  static String _fmtDuration(Duration d) {
    final h = d.inHours, m = d.inMinutes % 60;
    if (h > 0) return m > 0 ? '${h}h ${m}m' : '${h}h';
    return '${m}m';
  }

  /// Clears the unread badge; called when the window comes to the front.
  void markSeen() {
    if (_unread == 0) return;
    _unread = 0;
    _lastUnreadTrigger = null;
    notifyListeners();
  }

  /// Runs face detection + recognition on a local image file, filing any faces
  /// into the labeling inbox. For headless testing of the recognizer with
  /// sample photos (see the debug API `POST /faces/analyze`).
  Future<Map<String, dynamic>> analyzeImageFile(String path) async {
    final f = File(path);
    if (!await f.exists()) {
      return {'ok': false, 'error': 'no file at $path'};
    }
    try {
      final bytes = await f.readAsBytes();
      final hits = await _faceService.analyze(bytes);
      final results = <Map<String, dynamic>>[];
      var i = 0;
      for (final h in hits) {
        await faceStore.saveToInbox(
          h,
          'test',
          DateTime.now(),
          index: i++,
          source: path,
          fullJpeg: bytes,
        );
        final m = faceStore.classify(h.embedding, settings.faceMatchThreshold);
        results.add({
          'match': m?.label,
          'score': m?.score,
          'embLen': h.embedding.length,
        });
      }
      if (hits.isNotEmpty) facesRevision.value++;
      return {'ok': true, 'faces': hits.length, 'results': results};
    } catch (e) {
      return {'ok': false, 'error': '$e'};
    }
  }

  /// Manual test path used by the "Test ring" button.
  Future<void> simulateRing() =>
      _handleEvent(DoorbellEvent(DoorbellTrigger.visitor, DateTime.now()));

  /// Fires an arbitrary trigger, for testing that only the button pops up.
  Future<void> simulateTrigger(DoorbellTrigger t) =>
      _handleEvent(DoorbellEvent(t, DateTime.now()));

  Future<void> _teardown() async {
    _muteTicker?.cancel();
    _muteTicker = null;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    await _preBuffer.stop();
    await _poller?.dispose();
    _poller = null;
    final api = _api;
    _api = null;
    if (api != null) {
      // Hand the session back before dropping the client, or reconnecting a
      // few times exhausts the camera's login slots.
      await api.logout();
      api.dispose();
    }
  }

  /// Releases the camera session on a clean shutdown.
  Future<void> shutdown() => _teardown();

  @override
  void dispose() {
    _teardown();
    unawaited(_faceService.dispose());
    _openLiveView.close();
    facesRevision.dispose();
    notifier.dispose();
    super.dispose();
  }
}
