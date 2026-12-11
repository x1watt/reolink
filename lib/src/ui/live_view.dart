import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../app_controller.dart';
import '../config/settings.dart';
import '../storage/capture_store.dart';
import '../reolink/talk_session.dart';
import 'live_recovery_policy.dart';
import 'live_view_link.dart';

/// Full-screen door camera with push-to-talk.
///
/// The stream is treated as something that will break: a doorbell on WiFi
/// drops sessions, changes address and reboots. Nothing here is allowed to end
/// in a state that only an app restart can leave, so the view watches its own
/// picture and re-opens the stream for as long as it is on screen.
class LiveViewScreen extends StatefulWidget {
  const LiveViewScreen({
    super.key,
    required this.controller,
    required this.settings,
    required this.link,
  });

  /// Read for the current address and API client on every open: both change
  /// under the view's feet when the app reconnects or re-discovers the camera.
  final AppController controller;
  final Settings settings;
  final LiveViewLink link;

  @override
  State<LiveViewScreen> createState() => _LiveViewScreenState();
}

class _LiveViewScreenState extends State<LiveViewScreen> {
  late final Player _player;
  late final VideoController _video;
  late final TalkSession _talk;
  late bool _useMain = widget.settings.useMainStream;
  bool _muted = true; // door audio starts muted so a popup does not blare
  bool _shooting = false;

  // Instant still shown whenever the video is not known to be current.
  Uint8List? _placeholder;
  DateTime? _placeholderAt;

  LivePhase _phase = LivePhase.connecting;
  int _attempt = 0;

  /// Bumped on every open, release and dispose. Anything that resumes after an
  /// await compares it and gives up if a newer attempt took over; this is what
  /// keeps overlapping re-opens from fighting each other.
  int _generation = 0;
  bool _opening = false;
  bool _reopenQueued = false;
  bool _disposed = false;
  bool _optionsLogged = false;
  String? _reason;
  String? _openedHost;

  // Liveness: mpv advances time-pos only as frames are presented, so a
  // standing position is exactly the user's complaint expressed as a number.
  Duration _lastPosition = const Duration(microseconds: -1);
  DateTime _lastProgressAt = DateTime.now();
  bool _buffering = false;

  /// Whether mpv's playback clock has ever moved for this camera. If a libmpv
  /// build never reports one for a live RTSP feed, a standing clock means
  /// nothing and the health check falls back to mpv's own flags instead of
  /// re-opening a stream that is fine.
  bool _positionEverAdvanced = false;
  int _resumeNudges = 0;
  DateTime? _lastNudgeAt;
  int _staleSeconds = 0;

  Timer? _heartbeat;
  Timer? _backoff;
  Timer? _releaseDebounce;
  final _subs = <StreamSubscription<dynamic>>[];

  late final CaptureStore _store = CaptureStore(
    directoryOverride: widget.settings.captureDir,
  );

  @override
  void initState() {
    super.initState();
    _player = Player(
      configuration: const PlayerConfiguration(
        // Keep the picture close to real time; a door conversation is useless
        // several seconds late.
        bufferSize: 4 * 1024 * 1024,
        title: 'reolinkside',
        // media_kit only forwards a narrow slice of mpv's error logs, and RTSP
        // demuxer failures are not in it. The raw warn-level log is how this
        // view learns the session died.
        logLevel: MPVLogLevel.warn,
      ),
    );
    _video = VideoController(_player);
    _talk = TalkSession(() => widget.controller.config);
    _subs.add(_player.stream.width.listen(_onWidth));
    _subs.add(_player.stream.buffering.listen(_onBuffering));
    _subs.add(_player.stream.completed.listen(_onCompleted));
    _subs.add(_player.stream.error.listen((e) => _onFailure('mpv: $e')));
    _subs.add(_player.stream.log.listen(_onLog));
    widget.link.windowVisible.addListener(_onVisibilityChanged);
    widget.link.reopenRequests.addListener(_onReopenRequested);
    widget.link.headline.addListener(_onHeadlineChanged);
    _heartbeat = Timer.periodic(const Duration(seconds: 1), (_) => _tick());
    unawaited(_openStream(reason: 'opened'));
    if (widget.settings.talkOnOpen) unawaited(_talk.start());
  }

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    _heartbeat?.cancel();
    _backoff?.cancel();
    _releaseDebounce?.cancel();
    widget.link.windowVisible.removeListener(_onVisibilityChanged);
    widget.link.reopenRequests.removeListener(_onReopenRequested);
    widget.link.headline.removeListener(_onHeadlineChanged);
    for (final s in _subs) {
      unawaited(s.cancel());
    }
    _subs.clear();
    _talk.dispose();
    widget.link.status.value = const LiveStatus(
      phase: LivePhase.released,
      reason: 'live view closed',
    );
    // Not awaited on purpose: dispose() waits for the video controller to
    // finish initialising and can hang if the texture never came up.
    unawaited(
      Future<void>.sync(_player.dispose).catchError((Object e) {
        debugPrint('live: player dispose failed: $e');
      }),
    );
    super.dispose();
  }

  // ---- stream health -----------------------------------------------------

  void _onWidth(int? w) {
    if (!mounted || _disposed) return;
    // open() and stop() both emit a null width, so it only means trouble when
    // a stream that was running loses its video track.
    if ((w == null || w <= 0) && _phase == LivePhase.live) {
      _onFailure('picture dropped');
    }
  }

  void _onBuffering(bool buffering) {
    if (!mounted || _disposed) return;
    if (buffering == _buffering) return;
    setState(() => _buffering = buffering);
  }

  void _onCompleted(bool completed) {
    if (!completed) return;
    // A live feed never legitimately ends: this is the camera tearing the
    // session down, or the RTSP socket timeout firing.
    _onFailure('stream ended');
  }

  void _onLog(PlayerLog log) {
    if (!LiveRecoveryPolicy.isFailureLog(level: log.level, text: log.text)) {
      return;
    }
    _onFailure('${log.prefix}: ${log.text.trim()}', onlyIfStalled: true);
  }

  /// [onlyIfStalled] is for signals that can also appear while the stream is
  /// perfectly healthy. An RTSP server that complains in its log has not
  /// necessarily stopped sending pictures, and throwing away a session that is
  /// still delivering frames would be its own kind of breakage.
  void _onFailure(String reason, {bool onlyIfStalled = false}) {
    if (!mounted || _disposed) return;
    if (_phase == LivePhase.released) return;
    if (_opening) return; // the open path reports its own failures
    if (onlyIfStalled &&
        _phase == LivePhase.live &&
        DateTime.now().difference(_lastProgressAt) <
            const Duration(seconds: 2)) {
      debugPrint('live: ignoring while frames flow: $reason');
      return;
    }
    _scheduleRetry(reason);
  }

  /// One second heartbeat: the only thing that notices a stream which stopped
  /// without saying so, which is the failure that used to need a restart.
  void _tick() {
    if (!mounted || _disposed || _phase == LivePhase.released) return;
    final s = _player.state;
    final now = DateTime.now();

    if (s.position != _lastPosition) {
      _lastPosition = s.position;
      _lastProgressAt = now;
      _resumeNudges = 0;
      if (s.position > Duration.zero) _positionEverAdvanced = true;
    }
    // A frame with a size, and a playloop that is running, is the picture
    // being up. Promotion deliberately does not wait for the clock: see
    // [_positionEverAdvanced].
    if (_phase != LivePhase.live && (s.width ?? 0) > 0 && s.playing) {
      _attempt = 0;
      _setPhase(LivePhase.live, reason: null);
    }

    // The camera moved while the view was open: re-dial the new address.
    final host = widget.controller.config?.host;
    if (host != null && _openedHost != null && host != _openedHost) {
      _scheduleRetry('camera moved to $host', immediate: true);
      return;
    }

    if (_opening) {
      _refreshStaleLabel(now);
      _publish();
      return;
    }

    // Free recovery first: a paused player still holds a healthy session, so
    // resuming it costs the camera nothing. media_kit's Video widget used to
    // pause us whenever the window went to the background and never resumed,
    // which is the classic frozen-last-frame; that is off now, but anything
    // else that stops the playloop is caught here too.
    if (_phase == LivePhase.live && !s.playing) {
      final last = _lastNudgeAt;
      if (last == null || now.difference(last) > const Duration(seconds: 2)) {
        _lastNudgeAt = now;
        _resumeNudges++;
        debugPrint('live: player not playing, resuming (nudge $_resumeNudges)');
        unawaited(
          Future<void>.sync(_player.play).catchError((Object e) {
            debugPrint('live: resume failed: $e');
          }),
        );
      }
      if (_resumeNudges < 3) {
        _refreshStaleLabel(now);
        _publish();
        return;
      }
    }

    final stalled = now.difference(_lastProgressAt);
    final deadline = LiveRecoveryPolicy.stallDeadline(
      phase: _phase,
      buffering: _buffering,
    );
    if (stalled > deadline) {
      if (_phase != LivePhase.live || _positionEverAdvanced) {
        _scheduleRetry('no picture for ${stalled.inSeconds}s');
        return;
      }
      // No usable playback clock on this build: trust mpv's own flags rather
      // than re-opening a stream that may well be healthy.
      if (!s.playing || _buffering) {
        _scheduleRetry('stream stalled');
        return;
      }
      _lastProgressAt = now;
    }
    _refreshStaleLabel(now);
    _publish();
  }

  /// Keeps the "FROZEN 3s" badge honest without repainting every frame.
  void _refreshStaleLabel(DateTime now) {
    final age = now.difference(_lastProgressAt).inSeconds;
    final shown = age >= 2 ? age : 0;
    if (shown != _staleSeconds && mounted) {
      setState(() => _staleSeconds = shown);
    }
  }

  void _setPhase(LivePhase phase, {String? reason}) {
    if (!mounted || _disposed) return;
    setState(() {
      _phase = phase;
      _reason = reason;
      if (phase == LivePhase.live) _staleSeconds = 0;
    });
    _publish();
  }

  void _publish() {
    widget.link.status.value = LiveStatus(
      phase: _phase,
      attempt: _attempt,
      reason: _reason,
      host: _openedHost,
      useMain: _useMain,
      lastProgress: _lastProgressAt,
    );
  }

  // ---- opening and retrying ----------------------------------------------

  void _scheduleRetry(String reason, {bool immediate = false}) {
    if (!mounted || _disposed || _phase == LivePhase.released) return;
    if (_backoff?.isActive ?? false) return;
    if (_opening) return;
    _attempt++;
    var why = reason;
    if (LiveRecoveryPolicy.shouldFallbackToSub(_attempt, _useMain)) {
      _useMain = false;
      why = '$reason (falling back to 640x480)';
    }
    final delay = immediate
        ? Duration.zero
        : LiveRecoveryPolicy.backoff(_attempt);
    debugPrint('live: retry $_attempt in ${delay.inMilliseconds}ms: $why');
    _setPhase(LivePhase.reconnecting, reason: why);
    final gen = _generation;
    _backoff = Timer(delay, () {
      if (!mounted || _disposed || gen != _generation) return;
      unawaited(_openStream(reason: why));
    });
  }

  Future<void> _openStream({required String reason}) async {
    if (_disposed) return;
    if (_opening) {
      _reopenQueued = true;
      return;
    }
    _opening = true;
    final gen = ++_generation;
    _backoff?.cancel();
    String? failure;
    try {
      _setPhase(
        _attempt == 0 ? LivePhase.connecting : LivePhase.reconnecting,
        reason: _attempt == 0 ? null : reason,
      );
      unawaited(_refreshPlaceholder());
      // Hand the old session back before sitting in a backoff delay: the
      // doorbell only allows a few concurrent RTSP sessions, and a dead one of
      // ours keeps occupying a slot until its lease expires.
      try {
        await _player.stop().timeout(const Duration(seconds: 3));
      } catch (e) {
        debugPrint('live: stop before re-open failed: $e');
      }
      if (_disposed || gen != _generation) return;
      await _applyMpvOptions();
      final config = widget.controller.config;
      if (config == null) {
        _setPhase(LivePhase.failed, reason: 'no camera address yet');
        return;
      }
      _openedHost = config.host;
      _lastPosition = const Duration(microseconds: -1);
      _lastProgressAt = DateTime.now();
      _resumeNudges = 0;
      _positionEverAdvanced = false;
      debugPrint('live: opening ${config.host} ${_useMain ? 'main' : 'sub'}');
      await _player
          .open(Media(config.rtspUrl(main: _useMain)))
          .timeout(const Duration(seconds: 12));
      if (_disposed || gen != _generation) return;
      await _player.setVolume(_muted ? 0 : 100);
      _lastProgressAt = DateTime.now();
    } catch (e) {
      failure = '$e';
    } finally {
      _opening = false;
    }
    if (_disposed || gen != _generation) return;
    if (failure != null) {
      debugPrint('live: open failed: $failure');
      _scheduleRetry(failure);
      return;
    }
    if (_reopenQueued) {
      _reopenQueued = false;
      unawaited(_openStream(reason: 'queued re-open'));
    }
  }

  Future<void> _applyMpvOptions() async {
    final native = _player.platform;
    if (native is! NativePlayer) return;
    // TCP avoids UDP packet loss on WiFi, and disabling the cache keeps the
    // picture close to real time.
    //
    // `demuxer-lavf-o: timeout` is the important one: it is ffmpeg's RTSP
    // socket timeout in microseconds. Without it a silently dropped TCP
    // session leaves the demuxer waiting forever, so the view keeps showing
    // the last frame and nothing ever errors. With it, mpv reports end of
    // file after five quiet seconds and the retry path takes over.
    // libavformat 60 renamed the old `stimeout` option to `timeout`.
    const options = {
      'rtsp-transport': 'tcp',
      'demuxer-lavf-o': 'timeout=5000000,rtsp_flags=prefer_tcp',
      'network-timeout': '10',
      'demuxer-termination-timeout': '1',
      'cache': 'no',
      'cache-secs': '0',
      'demuxer-readahead-secs': '0',
      'hr-seek-framedrop': 'no',
    };
    for (final entry in options.entries) {
      try {
        await native.setProperty(entry.key, entry.value);
      } catch (e) {
        debugPrint('live: mpv option ${entry.key} rejected: $e');
      }
    }
    // media_kit ignores libmpv's return code when setting a property, so a
    // misspelt or unsupported option is accepted and silently dropped. Read
    // the two that matter back once, or a wrong name would send a future
    // debugging session after the wrong layer entirely.
    if (_optionsLogged) return;
    _optionsLogged = true;
    for (final key in const ['demuxer-lavf-o', 'network-timeout']) {
      try {
        debugPrint('live: mpv $key=${await native.getProperty(key)}');
      } catch (e) {
        debugPrint('live: mpv $key unreadable: $e');
      }
    }
  }

  Future<void> _refreshPlaceholder() async {
    final api = widget.controller.api;
    if (api == null) return;
    final last = _placeholderAt;
    // api.cgi calls count against the camera's login pool, so the recovery
    // path must not burn one per second.
    if (last != null &&
        DateTime.now().difference(last) < const Duration(seconds: 10)) {
      return;
    }
    _placeholderAt = DateTime.now();
    try {
      final bytes = await api.snapshot();
      if (!mounted || _disposed) return;
      setState(() {
        _placeholder = bytes;
        _placeholderAt = DateTime.now();
      });
    } catch (_) {
      // No still available; the stream will fill in shortly.
    }
  }

  // ---- window visibility and external re-open requests -------------------

  void _onVisibilityChanged() {
    if (!mounted || _disposed) return;
    if (widget.link.windowVisible.value) {
      _releaseDebounce?.cancel();
      if (_phase == LivePhase.released) {
        _attempt = 0;
        unawaited(_openStream(reason: 'window shown'));
      }
      return;
    }
    _releaseDebounce?.cancel();
    // Window managers flap hide/show; do not thrash the camera for a blink.
    _releaseDebounce = Timer(const Duration(seconds: 2), () {
      unawaited(_release());
    });
  }

  Future<void> _release() async {
    if (!mounted || _disposed) return;
    if (widget.link.windowVisible.value) return;
    _backoff?.cancel();
    _generation++; // abandon any open in flight
    _setPhase(LivePhase.released, reason: 'hidden in the tray');
    if (_talk.isLive) unawaited(_talk.stop());
    try {
      await _player.stop().timeout(const Duration(seconds: 3));
    } catch (e) {
      debugPrint('live: release stop failed: $e');
    }
  }

  void _onHeadlineChanged() {
    if (mounted && !_disposed) setState(() {});
  }

  void _onReopenRequested() {
    if (!mounted || _disposed) return;
    // A ring arriving at a genuinely healthy stream should not cost a
    // re-negotiation; anything else gets a fresh session.
    final healthy =
        _phase == LivePhase.live &&
        DateTime.now().difference(_lastProgressAt) < const Duration(seconds: 2);
    if (healthy) return;
    _attempt = 0;
    unawaited(_openStream(reason: 're-open requested'));
  }

  Future<void> _toggleStream() async {
    setState(() {
      _useMain = !_useMain;
      _attempt = 0;
    });
    await _openStream(
      reason: _useMain ? 'switched to main' : 'switched to sub',
    );
  }

  Future<void> _retryNow() async {
    _backoff?.cancel();
    _attempt = 0;
    await _openStream(reason: 'retry requested');
  }

  Future<void> _takeScreenshot() async {
    if (_shooting) return;
    setState(() => _shooting = true);
    try {
      final Uint8List? png = await _player.screenshot(format: 'image/png');
      if (png == null || png.isEmpty) {
        throw StateError('no frame yet');
      }
      final path = await _store.writeScreenshot(
        DateTime.now(),
        png,
        extension: 'png',
      );
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Saved ${path.split('/').last}')));
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Screenshot failed: $e')));
    } finally {
      if (mounted) setState(() => _shooting = false);
    }
  }

  // ---- UI ----------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final headline = widget.link.headline.value;
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        title: Text(headline ?? widget.controller.config?.name ?? 'Front door'),
        // A ring colours the bar, and a second ring on the same open view has
        // to recolour it, so both follow the headline.
        backgroundColor: headline != null
            ? theme.colorScheme.errorContainer
            : null,
      ),
      body: Column(
        children: [
          Expanded(
            child: Center(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  Video(
                    controller: _video,
                    controls: NoVideoControls,
                    fit: BoxFit.contain,
                    // media_kit pauses the player when the app goes to the
                    // background and, by default, never resumes it. This app
                    // hides itself to the tray constantly, so that default
                    // leaves a frozen frame that only a restart clears.
                    // Visibility is handled by LiveViewLink instead.
                    pauseUponEnteringBackgroundMode: false,
                  ),
                  if (_phase != LivePhase.live && _placeholder != null)
                    Image.memory(_placeholder!, fit: BoxFit.contain),
                  if (_phase != LivePhase.live) _overlay(theme),
                  if (_phase == LivePhase.live && _staleSeconds >= 2)
                    _staleBadge(theme),
                ],
              ),
            ),
          ),
          _controls(theme),
        ],
      ),
    );
  }

  Widget _overlay(ThemeData theme) {
    final headline = switch (_phase) {
      LivePhase.connecting => 'Connecting to the camera',
      LivePhase.reconnecting => 'Reconnecting, attempt $_attempt',
      LivePhase.released => 'Paused while in the tray',
      LivePhase.failed => 'No picture',
      LivePhase.live => '',
    };
    final age = _placeholderAt == null
        ? null
        : DateTime.now().difference(_placeholderAt!).inSeconds;
    return Container(
      color: Colors.black54,
      alignment: Alignment.center,
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_phase == LivePhase.connecting ||
              _phase == LivePhase.reconnecting)
            const SizedBox(
              width: 28,
              height: 28,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
          const SizedBox(height: 12),
          Text(
            headline,
            textAlign: TextAlign.center,
            style: const TextStyle(color: Colors.white, fontSize: 16),
          ),
          if (_reason != null) ...[
            const SizedBox(height: 6),
            Text(
              _reason!,
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.white60, fontSize: 12),
            ),
          ],
          if (_placeholder != null && age != null) ...[
            const SizedBox(height: 6),
            Text(
              'Still picture from ${age}s ago, not live',
              style: const TextStyle(color: Colors.white54, fontSize: 12),
            ),
          ],
          if (_phase != LivePhase.connecting) ...[
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: _retryNow,
              icon: const Icon(Icons.refresh),
              label: Text(
                _phase == LivePhase.released ? 'Resume' : 'Retry now',
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _staleBadge(ThemeData theme) {
    return Positioned.fill(
      child: Align(
        alignment: Alignment.topRight,
        child: Container(
          margin: const EdgeInsets.all(12),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          decoration: BoxDecoration(
            color: theme.colorScheme.error,
            borderRadius: BorderRadius.circular(4),
          ),
          child: Text(
            'FROZEN ${_staleSeconds}s',
            style: const TextStyle(
              color: Colors.white,
              fontSize: 12,
              fontWeight: FontWeight.bold,
            ),
          ),
        ),
      ),
    );
  }

  Widget _controls(ThemeData theme) {
    return Container(
      color: Colors.black,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      child: AnimatedBuilder(
        animation: _talk,
        builder: (context, _) {
          final live = _talk.isLive;
          final connecting = _talk.state == TalkState.connecting;
          return Row(
            children: [
              FilledButton.icon(
                onPressed: connecting
                    ? null
                    : () => live ? _talk.stop() : _talk.start(),
                style: FilledButton.styleFrom(
                  backgroundColor: live ? theme.colorScheme.error : null,
                ),
                icon: Icon(live ? Icons.mic : Icons.mic_none),
                label: Text(
                  connecting
                      ? 'Connecting'
                      : live
                      ? 'Talking — tap to stop'
                      : 'Talk',
                ),
              ),
              const SizedBox(width: 12),
              IconButton(
                tooltip: _muted ? 'Unmute door audio' : 'Mute door audio',
                onPressed: () {
                  setState(() => _muted = !_muted);
                  _player.setVolume(_muted ? 0 : 100);
                },
                icon: Icon(_muted ? Icons.volume_off : Icons.volume_up),
              ),
              const Spacer(),
              if (_talk.error != null)
                Flexible(
                  child: Text(
                    _talk.error!,
                    style: TextStyle(color: theme.colorScheme.error),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              IconButton(
                tooltip: 'Save a screenshot',
                onPressed: _shooting ? null : _takeScreenshot,
                icon: const Icon(Icons.photo_camera),
              ),
              const SizedBox(width: 12),
              TextButton.icon(
                onPressed: _toggleStream,
                icon: const Icon(Icons.hd),
                label: Text(_useMain ? 'Main 2560x1920' : 'Sub 640x480'),
              ),
            ],
          );
        },
      ),
    );
  }
}
