import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// Keeps a short rolling recording of the doorbell's substream so an event
/// clip can include the seconds *before* it happened — a doorbell clip that
/// starts only when the button is pressed misses the person walking up.
///
/// A single ffmpeg writes fixed-length MPEG-TS segments into a ring directory
/// (`-segment_wrap` reuses the files), copying the codecs so it is cheap. On an
/// event, the segments covering the window around the event time are
/// concatenated into one mp4.
class PreBuffer {
  PreBuffer({
    this.segmentSeconds = 2,
    this.ringSegments = 20, // 40 s of history at 2 s each
  });

  final int segmentSeconds;
  final int ringSegments;

  Process? _process;
  Directory? _dir;
  String? _rtspUrl;
  bool _stopping = false;

  bool get isRunning => _process != null;

  Future<Directory> _bufferDir() async {
    final cached = _dir;
    if (cached != null) return cached;
    final tmp = await getTemporaryDirectory();
    final dir = Directory('${tmp.path}/reolinkside_buffer');
    await dir.create(recursive: true);
    return _dir = dir;
  }

  /// Starts (or restarts) the rolling recorder for [rtspUrl].
  Future<void> start(String rtspUrl) async {
    _stopping = false;
    if (!await _hasFfmpeg()) {
      debugPrint('[prebuffer] ffmpeg not found; no rolling buffer');
      return;
    }
    _rtspUrl = rtspUrl;
    try {
      await _spawn();
    } catch (e) {
      debugPrint('[prebuffer] start failed: $e');
    }
  }

  Future<void> _spawn() async {
    final url = _rtspUrl;
    if (url == null || _stopping) return;
    await _process?.exitCode.timeout(Duration.zero, onTimeout: () => 0);
    final dir = await _bufferDir();
    debugPrint('[prebuffer] recording ${dir.path}');
    final process = await Process.start('ffmpeg', [
      '-hide_banner', '-loglevel', 'error',
      '-rtsp_transport', 'tcp',
      '-i', url,
      '-an', // video only in the buffer keeps concat simple and small
      '-c:v', 'copy',
      '-f', 'segment',
      '-segment_time', '$segmentSeconds',
      '-segment_format', 'mpegts',
      '-segment_wrap', '$ringSegments',
      '-reset_timestamps', '1',
      '${dir.path}/seg_%03d.ts',
    ]);
    _process = process;
    // Restart if it dies while we still want it (WiFi hiccup, camera reboot).
    unawaited(
      process.exitCode.then((_) {
        if (_stopping || _process != process) return;
        _process = null;
        Future<void>.delayed(const Duration(seconds: 3), _spawn);
      }),
    );
  }

  /// Builds a clip spanning roughly [pre] seconds before and [post] after
  /// [at], writing it to [outPath]. Returns the path, or null if no footage
  /// was available.
  Future<String?> captureAround(
    DateTime at,
    String outPath, {
    int pre = 5,
    int post = 5,
  }) async {
    if (!await _hasFfmpeg()) return null;
    // Wait for the post-event segments to be written and closed.
    await Future<void>.delayed(Duration(seconds: post + segmentSeconds));
    final dir = await _bufferDir();
    if (!await dir.exists()) return null;

    // A segment's mtime is about when it finished, i.e. its end. Keep those
    // whose span [mtime - segment, mtime] overlaps [at - pre, at + post].
    final windowStart = at.subtract(Duration(seconds: pre + segmentSeconds));
    final windowEnd = at.add(Duration(seconds: post + segmentSeconds));
    final segments = <FileSystemEntity>[];
    await for (final e in dir.list()) {
      if (e is File && e.path.endsWith('.ts')) {
        final m = await e.stat();
        if (m.modified.isAfter(windowStart) && m.modified.isBefore(windowEnd)) {
          segments.add(e);
        }
      }
    }
    if (segments.isEmpty) return null;
    segments.sort((a, b) => a.path.compareTo(b.path)); // seg_000 < seg_001 ...
    // Order by write time so concatenation is chronological even across the
    // ring wrap.
    final withTimes = <MapEntry<File, DateTime>>[];
    for (final e in segments) {
      withTimes.add(MapEntry(e as File, (await e.stat()).modified));
    }
    withTimes.sort((a, b) => a.value.compareTo(b.value));

    final listFile = File(
      '${dir.path}/concat_${at.millisecondsSinceEpoch}.txt',
    );
    await listFile.writeAsString(
      withTimes.map((e) => "file '${e.key.path}'").join('\n'),
    );
    try {
      final process = await Process.start('ffmpeg', [
        '-hide_banner',
        '-loglevel',
        'error',
        '-f',
        'concat',
        '-safe',
        '0',
        '-i',
        listFile.path,
        '-t',
        '${pre + post}',
        '-c',
        'copy',
        '-movflags',
        '+faststart',
        '-y',
        outPath,
      ]);
      final code = await process.exitCode.timeout(
        const Duration(seconds: 30),
        onTimeout: () {
          process.kill();
          return -1;
        },
      );
      if (code != 0) return null;
      return outPath;
    } finally {
      try {
        await listFile.delete();
      } catch (_) {}
    }
  }

  Future<void> stop() async {
    _stopping = true;
    _process?.kill();
    await _process?.exitCode;
    _process = null;
  }

  static bool? _ffmpeg;
  static Future<bool> _hasFfmpeg() async {
    final c = _ffmpeg;
    if (c != null) return c;
    try {
      final r = await Process.run('sh', ['-c', 'command -v ffmpeg']);
      return _ffmpeg = r.exitCode == 0;
    } catch (_) {
      return _ffmpeg = false;
    }
  }
}
