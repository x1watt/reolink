import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../config/device_config.dart';
import '../config/settings.dart';
import '../storage/capture_store.dart';
import '../reolink/reolink_api.dart';
import '../reolink/talk_session.dart';

/// Full-screen door camera with push-to-talk.
class LiveViewScreen extends StatefulWidget {
  const LiveViewScreen({
    super.key,
    required this.config,
    required this.settings,
    this.headline,
    this.api,
  });

  final DeviceConfig config;
  final Settings settings;

  /// Live API client, used to fetch an instant still while the stream loads.
  final ReolinkApi? api;

  /// Shown as a banner, e.g. "Someone is at the door".
  final String? headline;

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
  Uint8List? _placeholder; // instant still shown until the first video frame
  bool _videoReady = false;
  StreamSubscription<int?>? _widthSub;
  Timer? _watchdog;
  int _retries = 0;
  String? _streamError;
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
        title: 'Reolink doorbell',
      ),
    );
    _video = VideoController(_player);
    _talk = TalkSession(widget.config);
    // Show a still from the camera right away so the screen is never blank
    // while the RTSP stream connects — a black view reads as "not working".
    _loadPlaceholder();
    // The first decoded frame reports a width; that is when we drop the still.
    _widthSub = _player.stream.width.listen((w) {
      if (w != null && w > 0 && mounted && !_videoReady) {
        _watchdog?.cancel();
        setState(() => _videoReady = true);
      }
    });
    _openStream();
    if (widget.settings.talkOnOpen) unawaited(_talk.start());
  }

  Future<void> _loadPlaceholder() async {
    final api = widget.api;
    if (api == null) return;
    try {
      final bytes = await api.snapshot();
      if (mounted && !_videoReady) setState(() => _placeholder = bytes);
    } catch (_) {
      // No still available; the stream will fill in shortly.
    }
  }

  Future<void> _openStream() async {
    final native = _player.platform;
    if (native is NativePlayer) {
      // TCP avoids UDP packet loss on WiFi, and disabling the cache keeps the
      // picture close to real time. A door conversation is useless several
      // seconds late.
      //
      // Each option is set independently: libmpv rejects unknown properties by
      // throwing, and one unsupported option must not stop the stream from
      // opening at all.
      for (final entry in const {
        'rtsp-transport': 'tcp',
        'cache': 'no',
        'cache-secs': '0',
        'demuxer-readahead-secs': '0',
        'hr-seek-framedrop': 'no',
      }.entries) {
        try {
          await native.setProperty(entry.key, entry.value);
        } catch (e) {
          debugPrint('mpv option ${entry.key} rejected: $e');
        }
      }
    }
    final url = widget.config.rtspUrl(main: _useMain);
    debugPrint('opening $url');
    _watchdog?.cancel();
    try {
      await _player.open(Media(url));
      await _player.setVolume(_muted ? 0 : 100);
      // If no frame shows within a few seconds the RTSP session probably stalled
      // (a common camera/WiFi hiccup); reopen it once or twice automatically so
      // the user does not have to click around to get a picture.
      _watchdog = Timer(const Duration(seconds: 6), () {
        if (!mounted || _videoReady) return;
        if (_retries < 2) {
          _retries++;
          debugPrint('stream stalled, retry $_retries');
          _openStream();
        }
      });
    } catch (e) {
      debugPrint('failed to open stream: $e');
      if (mounted) setState(() => _streamError = '$e');
    }
  }

  Future<void> _toggleStream() async {
    setState(() {
      _useMain = !_useMain;
      _videoReady = false;
      _retries = 0;
    });
    await _openStream();
  }

  @override
  void dispose() {
    _watchdog?.cancel();
    _widthSub?.cancel();
    _talk.dispose();
    _player.dispose();
    super.dispose();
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

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        title: Text(widget.headline ?? widget.config.name ?? 'Front door'),
        backgroundColor: widget.headline != null
            ? theme.colorScheme.errorContainer
            : null,
      ),
      body: Column(
        children: [
          Expanded(
            child: Center(
              child: _streamError != null
                  ? Padding(
                      padding: const EdgeInsets.all(24),
                      child: Text(
                        'Could not open the stream:\n$_streamError',
                        textAlign: TextAlign.center,
                        style: const TextStyle(color: Colors.white70),
                      ),
                    )
                  : Stack(
                      fit: StackFit.expand,
                      children: [
                        Video(
                          controller: _video,
                          controls: NoVideoControls,
                          fit: BoxFit.contain,
                        ),
                        if (!_videoReady && _placeholder != null)
                          Image.memory(_placeholder!, fit: BoxFit.contain),
                        if (!_videoReady)
                          const Center(
                            child: SizedBox(
                              width: 28,
                              height: 28,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            ),
                          ),
                      ],
                    ),
            ),
          ),
          _controls(theme),
        ],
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
