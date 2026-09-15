import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';
import 'dart:ui' show Rect;

import 'package:face_detection_tflite/face_detection_tflite.dart';
import 'package:image/image.dart' as img;

/// One face found in an image: where it is, a saved-quality crop of it, and
/// its identity embedding.
class FaceHit {
  FaceHit({
    required this.box,
    required this.cropJpeg,
    required this.embedding,
  });

  /// Face box in pixels of the source image.
  final Rect box;

  /// A JPEG crop of the face (with a little margin), for the labeling gallery.
  final Uint8List cropJpeg;

  /// 192-d identity vector from MobileFaceNet.
  final Float32List embedding;
}

/// On-device face detection + embedding, wrapping `face_detection_tflite`.
///
/// Two things matter for a doorbell that runs for days:
///   * cropping runs on ONE long-lived worker isolate, not a fresh `Isolate.run`
///     per face, which leaked an eventfd/pipe on every call; and
///   * the native detector is disposed and recreated every [_recycleEvery]
///     analyses, because its native side (opencv/litert) leaks a few fds per
///     call. Recycling reclaims them so a busy day cannot exhaust the fd table.
class FaceService {
  FaceDetector? _detector;
  Future<FaceDetector>? _pending;
  int _sinceRecycle = 0;
  static const int _recycleEvery = 25;

  Future<FaceDetector> _ensure() async {
    // Recycle the detector periodically to reclaim leaked native handles.
    final live = _detector;
    if (live != null && _sinceRecycle >= _recycleEvery) {
      _detector = null;
      _sinceRecycle = 0;
      try {
        await live.dispose();
      } catch (_) {
        // Disposing a spent detector must never break the next analysis.
      }
    }
    final ready = _detector;
    if (ready != null) return ready;
    return _pending ??= FaceDetector.create().then((d) {
      _detector = d;
      _pending = null;
      return d;
    });
  }

  /// Detects faces in an encoded JPEG and returns a crop + embedding for each.
  /// Faces without usable eye landmarks (needed for alignment) are skipped.
  Future<List<FaceHit>> analyze(Uint8List jpeg) async {
    final det = await _ensure();
    _sinceRecycle++;
    final faces = await det.detectFacesFromBytes(
      jpeg,
      mode: FaceDetectionMode.full,
    );
    if (faces.isEmpty) return const [];

    final hits = <FaceHit>[];
    for (final f in faces) {
      Float32List emb;
      try {
        emb = await det.getFaceEmbedding(f, jpeg);
      } catch (_) {
        // No eye landmarks on this detection, cannot align/embed it.
        continue;
      }
      final bb = f.boundingBox;
      final rect = Rect.fromLTRB(
        bb.topLeft.x.toDouble(),
        bb.topLeft.y.toDouble(),
        bb.bottomRight.x.toDouble(),
        bb.bottomRight.y.toDouble(),
      );
      final crop = await _cropWorker.crop(jpeg, rect);
      if (crop.isEmpty) continue;
      hits.add(FaceHit(box: rect, cropJpeg: crop, embedding: emb));
    }
    return hits;
  }

  /// Re-embeds an already-cropped face image (used when rebuilding the index
  /// from the on-disk folders). Returns null if no face is found in the crop.
  Future<Float32List?> embedCrop(Uint8List cropJpeg) async {
    final det = await _ensure();
    _sinceRecycle++;
    final faces = await det.detectFacesFromBytes(
      cropJpeg,
      mode: FaceDetectionMode.full,
    );
    if (faces.isEmpty) return null;
    try {
      return await det.getFaceEmbedding(faces.first, cropJpeg);
    } catch (_) {
      return null;
    }
  }

  /// Cosine similarity of two embeddings, -1..1 (higher = more alike).
  static double similarity(Float32List a, Float32List b) =>
      FaceDetector.compareFaces(a, b);

  final _CropWorker _cropWorker = _CropWorker();

  Future<void> dispose() async {
    await _cropWorker.dispose();
    await _detector?.dispose();
    _detector = null;
  }
}

/// A single long-lived isolate that decodes+crops faces. Reused for every crop
/// so no per-call isolate (and its fds) is created or leaked.
class _CropWorker {
  Isolate? _iso;
  SendPort? _toWorker;
  Future<void>? _spawning;
  final ReceivePort _fromWorker = ReceivePort();
  final Map<int, Completer<Uint8List>> _pending = {};
  int _seq = 0;
  bool _wired = false;

  Future<SendPort> _ensure() async {
    final ready = _toWorker;
    if (ready != null) return ready;
    await (_spawning ??= _spawn());
    return _toWorker!;
  }

  Future<void> _spawn() async {
    if (!_wired) {
      _wired = true;
      _fromWorker.listen((msg) {
        final list = msg as List;
        final id = list[0] as int;
        final bytes = list[1] as Uint8List;
        _pending.remove(id)?.complete(bytes);
      });
    }
    final ready = ReceivePort();
    _iso = await Isolate.spawn(_cropWorkerMain, ready.sendPort);
    _toWorker = await ready.first as SendPort;
    ready.close();
    _spawning = null;
  }

  Future<Uint8List> crop(Uint8List jpeg, Rect r) async {
    final port = await _ensure();
    final id = _seq++;
    final completer = Completer<Uint8List>();
    _pending[id] = completer;
    port.send([
      id,
      _fromWorker.sendPort,
      jpeg,
      r.left,
      r.top,
      r.width,
      r.height,
    ]);
    return completer.future;
  }

  Future<void> dispose() async {
    _iso?.kill(priority: Isolate.immediate);
    _iso = null;
    _toWorker = null;
    _fromWorker.close();
    for (final c in _pending.values) {
      if (!c.isCompleted) c.complete(Uint8List(0));
    }
    _pending.clear();
  }
}

/// Entry point of the crop worker isolate: a loop that crops each request and
/// sends the JPEG back on the reply port carried by the message.
void _cropWorkerMain(SendPort ready) {
  final rx = ReceivePort();
  ready.send(rx.sendPort);
  rx.listen((msg) {
    final list = msg as List;
    final id = list[0] as int;
    final reply = list[1] as SendPort;
    final jpeg = list[2] as Uint8List;
    final rect = Rect.fromLTWH(
      list[3] as double,
      list[4] as double,
      list[5] as double,
      list[6] as double,
    );
    reply.send([id, _cropFace(jpeg, rect)]);
  });
}

/// Decodes [jpeg] and crops the face [rect] with margin, re-encoding to JPEG.
/// Returns empty on failure.
Uint8List _cropFace(Uint8List jpeg, Rect rect) {
  final src = img.decodeImage(jpeg);
  if (src == null) return Uint8List(0);
  // Extra margin: wider than the tight box, and a bit more above for hair.
  final mx = rect.width * 0.30;
  final myTop = rect.height * 0.45;
  final myBottom = rect.height * 0.25;
  final x = (rect.left - mx).round().clamp(0, src.width - 1);
  final y = (rect.top - myTop).round().clamp(0, src.height - 1);
  final w = (rect.width + 2 * mx).round().clamp(1, src.width - x);
  final h = (rect.height + myTop + myBottom).round().clamp(1, src.height - y);
  final cropped = img.copyCrop(src, x: x, y: y, width: w, height: h);
  return Uint8List.fromList(img.encodeJpg(cropped, quality: 90));
}
