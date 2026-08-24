import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:record/record.dart';

/// 20 ms of 8 kHz mono signed 16-bit PCM, which is what one RTP µ-law packet
/// carries.
const int kFrameSamples = 160;
const int kFrameBytes = kFrameSamples * 2;
const int kSampleRate = 8000;

/// A microphone that yields fixed-size PCM frames.
abstract class MicSource {
  Stream<Uint8List> get frames;
  Future<void> start();
  Future<void> stop();

  /// Whether this platform can capture at all, checked before offering Talk.
  Future<bool> isAvailable();

  static MicSource create() =>
      Platform.isLinux ? ArecordMicSource() : RecordPackageMicSource();
}

/// Splits an arbitrary byte stream into exact [kFrameBytes] frames.
class _FrameSplitter {
  final _pending = BytesBuilder(copy: false);

  Iterable<Uint8List> add(List<int> chunk) sync* {
    _pending.add(chunk);
    if (_pending.length < kFrameBytes) return;
    var bytes = _pending.takeBytes();
    var offset = 0;
    while (bytes.length - offset >= kFrameBytes) {
      yield Uint8List.sublistView(bytes, offset, offset + kFrameBytes);
      offset += kFrameBytes;
    }
    if (offset < bytes.length) {
      _pending.add(Uint8List.sublistView(bytes, offset));
    }
  }

  void reset() => _pending.clear();
}

/// Linux capture via ALSA `arecord`.
///
/// The `record` package's Linux backend cannot stream raw PCM, and `arecord`
/// ships with alsa-utils on every desktop that has working audio, so it is the
/// dependable path here.
class ArecordMicSource implements MicSource {
  ArecordMicSource({this.device = 'default'});

  final String device;

  Process? _process;
  final _controller = StreamController<Uint8List>.broadcast();
  final _splitter = _FrameSplitter();

  @override
  Stream<Uint8List> get frames => _controller.stream;

  @override
  Future<bool> isAvailable() async {
    try {
      final res = await Process.run('sh', ['-c', 'command -v arecord']);
      return res.exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<void> start() async {
    if (_process != null) return;
    _splitter.reset();
    final process = await Process.start('arecord', [
      '-q',
      '-D',
      device,
      '-t',
      'raw',
      '-f',
      'S16_LE',
      '-r',
      '$kSampleRate',
      '-c',
      '1',
    ]);
    _process = process;
    process.stdout.listen((chunk) {
      for (final frame in _splitter.add(chunk)) {
        if (!_controller.isClosed) _controller.add(frame);
      }
    }, onError: (Object e) => _controller.addError(e));
    // Surface a failure to open the device instead of going silently mute.
    process.stderr.transform(const SystemEncoding().decoder).listen((line) {
      if (line.trim().isNotEmpty) _controller.addError(StateError(line.trim()));
    });
  }

  @override
  Future<void> stop() async {
    final process = _process;
    _process = null;
    process?.kill();
    await process?.exitCode;
    _splitter.reset();
  }
}

/// Android, Windows and macOS capture via the `record` package.
class RecordPackageMicSource implements MicSource {
  final _recorder = AudioRecorder();
  final _controller = StreamController<Uint8List>.broadcast();
  final _splitter = _FrameSplitter();
  StreamSubscription<Uint8List>? _sub;

  @override
  Stream<Uint8List> get frames => _controller.stream;

  @override
  Future<bool> isAvailable() => _recorder.hasPermission();

  @override
  Future<void> start() async {
    if (_sub != null) return;
    _splitter.reset();
    final stream = await _recorder.startStream(
      const RecordConfig(
        encoder: AudioEncoder.pcm16bits,
        sampleRate: kSampleRate,
        numChannels: 1,
        echoCancel: true,
        noiseSuppress: true,
      ),
    );
    _sub = stream.listen((chunk) {
      for (final frame in _splitter.add(chunk)) {
        if (!_controller.isClosed) _controller.add(frame);
      }
    });
  }

  @override
  Future<void> stop() async {
    await _sub?.cancel();
    _sub = null;
    await _recorder.stop();
    _splitter.reset();
  }
}
