import 'dart:async';

import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../config/device_config.dart';
import '../config/settings.dart';
import '../reolink/talk_session.dart';

/// Full-screen door camera with push-to-talk.
class LiveViewScreen extends StatefulWidget {
  const LiveViewScreen({
    super.key,
    required this.config,
    required this.settings,
    this.headline,
  });

  final DeviceConfig config;
  final Settings settings;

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
  bool _muted = false;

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
    _openStream();
    if (widget.settings.talkOnOpen) unawaited(_talk.start());
  }

  Future<void> _openStream() async {
    final native = _player.platform;
    if (native is NativePlayer) {
      // TCP avoids UDP packet loss on WiFi, and the low-latency profile stops
      // mpv from buffering ahead.
      await native.setProperty('rtsp-transport', 'tcp');
      await native.setProperty('profile', 'low-latency');
      await native.setProperty('cache', 'no');
      await native.setProperty('untimed', 'yes');
    }
    await _player.open(Media(widget.config.rtspUrl(main: _useMain)));
  }

  Future<void> _toggleStream() async {
    setState(() => _useMain = !_useMain);
    await _openStream();
  }

  @override
  void dispose() {
    _talk.dispose();
    _player.dispose();
    super.dispose();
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
              child: Video(
                controller: _video,
                controls: NoVideoControls,
                fit: BoxFit.contain,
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
      color: theme.colorScheme.surface,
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
