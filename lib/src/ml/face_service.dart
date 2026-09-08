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
/// The detector already runs all inference on its own background isolate, so
/// the UI thread is never blocked. The only work we do on the calling isolate
/// is decode+crop of the saved thumbnail, which we push to [Isolate.run] to
/// keep it off the UI isolate as well.
class FaceService {
  FaceDetector? _detector;
  Future<FaceDetector>? _pending;

  Future<FaceDetector> _ensure() {
    final ready = _detector;
    if (ready != null) return Future.value(ready);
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
        // No eye landmarks on this detection — cannot align/embed it.
        continue;
      }
      final bb = f.boundingBox;
      final rect = Rect.fromLTRB(
        bb.topLeft.x.toDouble(),
        bb.topLeft.y.toDouble(),
        bb.bottomRight.x.toDouble(),
        bb.bottomRight.y.toDouble(),
      );
      final crop = await Isolate.run(() => _cropFace(jpeg, rect));
      if (crop.isEmpty) continue;
      hits.add(FaceHit(box: rect, cropJpeg: crop, embedding: emb));
    }
    return hits;
  }

  /// Re-embeds an already-cropped face image (used when rebuilding the index
  /// from the on-disk folders). Returns null if no face is found in the crop.
  Future<Float32List?> embedCrop(Uint8List cropJpeg) async {
    final det = await _ensure();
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

  Future<void> dispose() async {
    await _detector?.dispose();
    _detector = null;
  }
}

/// Decodes [jpeg] and crops the face [rect] with margin, re-encoding to JPEG.
/// Top-level so it can run inside [Isolate.run]. Returns empty on failure.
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
