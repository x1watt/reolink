import 'dart:async';

import 'package:flutter/foundation.dart';

import '../config/device_config.dart';
import 'mic_source.dart';
import 'rtsp_backchannel.dart';

enum TalkState { idle, connecting, live, failed }

/// Push-to-talk: microphone -> µ-law -> RTP -> the doorbell speaker.
class TalkSession extends ChangeNotifier {
  TalkSession(this._configOf);

  /// Resolved on every [start], never captured: the doorbell's address changes
  /// under us when the app re-discovers it after a DHCP move.
  final DeviceConfig? Function() _configOf;

  RtspBackchannel? _channel;
  MicSource? _mic;
  StreamSubscription<Uint8List>? _sub;

  TalkState _state = TalkState.idle;
  String? _error;
  int _framesSent = 0;

  TalkState get state => _state;
  String? get error => _error;
  bool get isLive => _state == TalkState.live;

  /// Rough indicator that audio is really flowing, for the UI.
  int get framesSent => _framesSent;

  void _setState(TalkState s, {String? error}) {
    _state = s;
    _error = error;
    notifyListeners();
  }

  Future<void> start() async {
    if (_state == TalkState.connecting || _state == TalkState.live) return;
    _setState(TalkState.connecting);
    _framesSent = 0;
    final mic = MicSource.create();
    try {
      final config = _configOf();
      if (config == null) {
        throw StateError('No camera address known yet');
      }
      if (!await mic.isAvailable()) {
        throw StateError('No microphone available on this system');
      }
      final channel = RtspBackchannel(config);
      await channel.open();
      _channel = channel;

      await mic.start();
      _mic = mic;
      _sub = mic.frames.listen(
        (frame) {
          channel.sendPcm16Frame(frame);
          _framesSent++;
          // Repainting every frame would be 50 rebuilds a second; the counter
          // is only a coarse liveness hint.
          if (_framesSent % 25 == 0) notifyListeners();
        },
        onError: (Object e) {
          _setState(TalkState.failed, error: '$e');
          unawaited(stop());
        },
      );
      _setState(TalkState.live);
    } catch (e) {
      await _cleanup();
      _setState(TalkState.failed, error: '$e');
    }
  }

  Future<void> stop() async {
    await _cleanup();
    if (_state != TalkState.failed) _setState(TalkState.idle);
  }

  Future<void> _cleanup() async {
    await _sub?.cancel();
    _sub = null;
    await _mic?.stop();
    _mic = null;
    await _channel?.close();
    _channel = null;
  }

  @override
  void dispose() {
    _cleanup();
    super.dispose();
  }
}
