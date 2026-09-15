import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';

/// One saved ring: the snapshot, and the clip once recording finishes.
class Capture {
  Capture({
    required this.at,
    required this.trigger,
    required this.snapshotPath,
    this.clipPath,
  });

  final DateTime at;
  final String trigger;
  final String snapshotPath;
  String? clipPath;
}

/// Writes snapshots and short clips to disk so you can see who called while
/// you were out.
class CaptureStore {
  CaptureStore({String? directoryOverride}) : _override = directoryOverride;

  final String? _override;
  Directory? _dir;

  Future<Directory> directory() async {
    final cached = _dir;
    if (cached != null) return cached;
    Directory base;
    if (_override != null && _override.isNotEmpty) {
      base = Directory(_override);
    } else {
      final docs = await getApplicationDocumentsDirectory();
      base = Directory('${docs.path}/ReolinkDoorbell');
    }
    await base.create(recursive: true);
    return _dir = base;
  }

  String _stamp(DateTime at) {
    String two(int v) => v.toString().padLeft(2, '0');
    return '${at.year}${two(at.month)}${two(at.day)}'
        '-${two(at.hour)}${two(at.minute)}${two(at.second)}';
  }

  Future<String> writeSnapshot(
    DateTime at,
    String trigger,
    Uint8List jpeg,
  ) async {
    final dir = await directory();
    final file = File('${dir.path}/${_stamp(at)}-$trigger.jpg');
    await file.writeAsBytes(jpeg, flush: true);
    return file.path;
  }

  /// The on-disk path an event's clip will use (does not create it).
  Future<String> clipPath(DateTime at, String trigger) async {
    final dir = await directory();
    return '${dir.path}/${_stamp(at)}-$trigger.mp4';
  }

  /// Saves a manual screenshot (a frame grabbed from the player). Named with a
  /// `screenshot` tag so it is easy to tell apart from event snapshots.
  Future<String> writeScreenshot(
    DateTime at,
    Uint8List bytes, {
    String extension = 'png',
  }) async {
    final dir = await directory();
    final file = File('${dir.path}/${_stamp(at)}-screenshot.$extension');
    await file.writeAsBytes(bytes, flush: true);
    return file.path;
  }

  /// Records [seconds] of the RTSP stream with ffmpeg, copying the codecs so
  /// there is no transcoding cost. Returns null when ffmpeg is missing.
  Future<String?> recordClip({
    required DateTime at,
    required String trigger,
    required String rtspUrl,
    required int seconds,
  }) async {
    if (!await hasFfmpeg()) return null;
    final dir = await directory();
    final path = '${dir.path}/${_stamp(at)}-$trigger.mp4';
    final process = await Process.start('ffmpeg', [
      '-hide_banner',
      '-loglevel',
      'error',
      '-rtsp_transport',
      'tcp',
      '-i',
      rtspUrl,
      '-t',
      '$seconds',
      '-c',
      'copy',
      '-movflags',
      '+faststart',
      '-y',
      path,
    ]);
    // Drain the pipes and close stdin, or the fds and their buffers linger for
    // every clip (hundreds a day) until the process is garbage collected.
    unawaited(process.stdout.drain<void>());
    unawaited(process.stderr.drain<void>());
    unawaited(process.stdin.close());
    final code = await process.exitCode.timeout(
      Duration(seconds: seconds + 20),
      onTimeout: () {
        // SIGTERM first, then make sure it is really gone.
        process.kill();
        Future<void>.delayed(const Duration(seconds: 2), () {
          process.kill(ProcessSignal.sigkill);
        });
        return -1;
      },
    );
    if (code != 0) return null;
    return path;
  }

  static bool? _ffmpegCached;

  static Future<bool> hasFfmpeg() async {
    final cached = _ffmpegCached;
    if (cached != null) return cached;
    try {
      final res = await Process.run('sh', ['-c', 'command -v ffmpeg']);
      return _ffmpegCached = res.exitCode == 0;
    } catch (_) {
      return _ffmpegCached = false;
    }
  }

  /// Newest first, for the history list.
  Future<List<File>> recent({int limit = 60}) async {
    final dir = await directory();
    final files = await dir
        .list()
        .where(
          (e) =>
              e is File &&
              (e.path.endsWith('.jpg') ||
                  e.path.endsWith('.png') ||
                  e.path.endsWith('.mp4')),
        )
        .cast<File>()
        .toList();
    files.sort((a, b) => b.path.compareTo(a.path));
    return files.take(limit).toList();
  }
}
