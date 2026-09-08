import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';

import '../ml/face_service.dart';

/// Folder name for faces that have been detected but not yet labeled.
const String kInboxFolder = '_inbox';

/// A recognized person and how confident the match is (cosine, -1..1).
class FaceMatch {
  const FaceMatch(this.label, this.score);
  final String label;
  final double score;
}

/// One stored crop's record in the index (a rebuildable cache).
class _Rec {
  _Rec({required this.embedding, this.label, this.source, this.at});
  Float32List embedding;
  String? label;
  String? source;
  DateTime? at;

  Map<String, dynamic> toJson() => {
    'embedding': embedding.toList(),
    if (label != null) 'label': label,
    if (source != null) 'source': source,
    if (at != null) 'at': at!.toIso8601String(),
  };

  static _Rec fromJson(Map<String, dynamic> j) => _Rec(
    embedding: Float32List.fromList(
      (j['embedding'] as List).map((e) => (e as num).toDouble()).toList(),
    ),
    label: j['label'] as String?,
    source: j['source'] as String?,
    at: j['at'] is String ? DateTime.tryParse(j['at'] as String) : null,
  );
}

/// Owns the `faces/` tree on disk and the recognizer built from it.
///
/// The per-person folders are the source of truth; `index.json` is only a
/// cache of embeddings that [reindex] can always rebuild from the images. That
/// is what makes re-learning cheap as folders fill over time.
class FaceStore {
  FaceStore({String? directoryOverride, required this.service})
    : _override = directoryOverride;

  final String? _override;
  final FaceService service;

  Directory? _dir;
  final Map<String, _Rec> _index = {}; // key: relative path under faces/
  bool _indexLoaded = false;

  Future<Directory> facesDir() async {
    final cached = _dir;
    if (cached != null) return cached;
    Directory base;
    if (_override != null && _override.isNotEmpty) {
      base = Directory(_override);
    } else {
      final docs = await getApplicationDocumentsDirectory();
      base = Directory('${docs.path}/ReolinkDoorbell/faces');
    }
    await base.create(recursive: true);
    await Directory('${base.path}/$kInboxFolder').create(recursive: true);
    _dir = base;
    await _loadIndex();
    return base;
  }

  File _indexFile(Directory base) => File('${base.path}/index.json');

  Future<void> _loadIndex() async {
    if (_indexLoaded) return;
    _indexLoaded = true;
    final base = _dir;
    if (base == null) return;
    final f = _indexFile(base);
    if (!await f.exists()) return;
    try {
      final map = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      _index.clear();
      map.forEach((k, v) {
        _index[k] = _Rec.fromJson(v as Map<String, dynamic>);
      });
    } catch (_) {
      // A corrupt cache is not fatal — reindex() rebuilds it from the folders.
    }
  }

  Future<void> _saveIndex() async {
    final base = await facesDir();
    final out = <String, dynamic>{};
    _index.forEach((k, v) => out[k] = v.toJson());
    await _indexFile(base).writeAsString(jsonEncode(out), flush: true);
  }

  String _stamp(DateTime at) {
    String two(int v) => v.toString().padLeft(2, '0');
    return '${at.year}${two(at.month)}${two(at.day)}'
        '-${two(at.hour)}${two(at.minute)}${two(at.second)}';
  }

  String _rel(Directory base, File f) =>
      f.path.substring(base.path.length + 1);

  /// Only letters, digits, space, dash and underscore survive, so a typed name
  /// is always a safe single folder.
  static String sanitizeLabel(String label) {
    final cleaned = label
        .trim()
        .replaceAll(RegExp(r'[^A-Za-z0-9 _-]'), '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    return cleaned;
  }

  /// The full-frame companion path for a crop (`<name>.jpg` -> `<name>.full.jpg`).
  String _fullPathFor(String cropPath) =>
      '${cropPath.substring(0, cropPath.length - 4)}.full.jpg';

  /// Writes a detected face crop into `_inbox/` and records its embedding. When
  /// [fullJpeg] is given, the whole camera frame is stored alongside the crop
  /// as `<name>.full.jpg` so the gallery can show the complete picture.
  Future<File> saveToInbox(
    FaceHit hit,
    String trigger,
    DateTime at, {
    required int index,
    String? source,
    Uint8List? fullJpeg,
  }) async {
    final base = await facesDir();
    final name = '${_stamp(at)}-$trigger-$index.jpg';
    final file = File('${base.path}/$kInboxFolder/$name');
    await file.writeAsBytes(hit.cropJpeg, flush: true);
    if (fullJpeg != null) {
      await File(_fullPathFor(file.path)).writeAsBytes(fullJpeg, flush: true);
    }
    _index['$kInboxFolder/$name'] = _Rec(
      embedding: hit.embedding,
      source: source,
      at: at,
    );
    await _saveIndex();
    return file;
  }

  /// The stored full-frame photo for a crop, or null if none was kept.
  Future<File?> fullFor(String cropPath) async {
    final f = File(_fullPathFor(cropPath));
    return await f.exists() ? f : null;
  }

  /// Moves a crop into `faces/<label>/`, creating the person folder. Used both
  /// when the user labels a face and when a confident auto-match is confirmed.
  Future<void> assign(String cropPath, String label) async {
    final base = await facesDir();
    final person = sanitizeLabel(label);
    if (person.isEmpty) return;
    final src = File(cropPath);
    if (!await src.exists()) return;
    final destDir = Directory('${base.path}/$person');
    await destDir.create(recursive: true);
    final name = cropPath.split(Platform.pathSeparator).last;
    final dest = File('${destDir.path}/$name');
    await src.rename(dest.path);
    // Carry the full-frame companion along so the person folder keeps the
    // complete picture, not just the face.
    final srcFull = File(_fullPathFor(src.path));
    if (await srcFull.exists()) {
      await srcFull.rename(_fullPathFor(dest.path));
    }

    final oldKey = _rel(base, src);
    final rec = _index.remove(oldKey) ?? _Rec(embedding: Float32List(0));
    rec.label = person;
    _index[_rel(base, dest)] = rec;
    await _saveIndex();
  }

  Future<void> deleteCrop(String cropPath) async {
    final base = await facesDir();
    final f = File(cropPath);
    final key = _rel(base, f);
    if (await f.exists()) await f.delete();
    final full = File(_fullPathFor(cropPath));
    if (await full.exists()) await full.delete();
    _index.remove(key);
    await _saveIndex();
  }

  /// Best matching person for an embedding, or null if none is close enough.
  /// Nearest-neighbour over every stored (labeled) embedding.
  FaceMatch? classify(Float32List embedding, double threshold) {
    if (embedding.isEmpty) return null;
    String? bestLabel;
    double bestScore = -1;
    for (final rec in _index.values) {
      final label = rec.label;
      if (label == null || rec.embedding.isEmpty) continue;
      final s = FaceService.similarity(embedding, rec.embedding);
      if (s > bestScore) {
        bestScore = s;
        bestLabel = label;
      }
    }
    if (bestLabel == null || bestScore < threshold) return null;
    return FaceMatch(bestLabel, bestScore);
  }

  /// Convenience: analyze [jpeg], store each face in the inbox, and return the
  /// best match found across all faces in it.
  Future<FaceMatch?> ingest(
    Uint8List jpeg,
    String trigger,
    DateTime at,
    double threshold, {
    String? source,
  }) async {
    final hits = await service.analyze(jpeg);
    if (hits.isEmpty) return null;
    FaceMatch? best;
    var i = 0;
    for (final hit in hits) {
      await saveToInbox(hit, trigger, at, index: i++, source: source);
      final m = classify(hit.embedding, threshold);
      if (m != null && (best == null || m.score > best.score)) best = m;
    }
    return best;
  }

  /// The auto-suggested person for an inbox crop (uses its stored embedding),
  /// or null if unknown / not indexed.
  Future<FaceMatch?> suggestFor(String cropPath, double threshold) async {
    final base = await facesDir();
    final rec = _index[_rel(base, File(cropPath))];
    if (rec == null) return null;
    return classify(rec.embedding, threshold);
  }

  Future<List<File>> _jpgsIn(Directory d) async {
    if (!await d.exists()) return [];
    final out = <File>[];
    await for (final e in d.list()) {
      final p = e.path.toLowerCase();
      // Skip the full-frame companions; only face crops are listed/embedded.
      if (e is File && p.endsWith('.jpg') && !p.endsWith('.full.jpg')) {
        out.add(e);
      }
    }
    out.sort((a, b) => b.path.compareTo(a.path)); // newest first (stamped names)
    return out;
  }

  Future<List<File>> inboxCrops() async {
    final base = await facesDir();
    return _jpgsIn(Directory('${base.path}/$kInboxFolder'));
  }

  Future<List<String>> personNames() async {
    final base = await facesDir();
    final names = <String>[];
    await for (final e in base.list()) {
      if (e is Directory) {
        final n = e.path.split(Platform.pathSeparator).last;
        if (n != kInboxFolder) names.add(n);
      }
    }
    names.sort();
    return names;
  }

  Future<List<File>> cropsFor(String label) async {
    final base = await facesDir();
    return _jpgsIn(Directory('${base.path}/${sanitizeLabel(label)}'));
  }

  /// Counts per person plus the inbox size, for the debug API / UI headers.
  Future<Map<String, int>> summary() async {
    final out = <String, int>{};
    out['_inbox'] = (await inboxCrops()).length;
    for (final n in await personNames()) {
      out[n] = (await cropsFor(n)).length;
    }
    return out;
  }

  /// Re-embeds every image under every person folder and rebuilds the index
  /// from scratch. This is the "re-learn" step: run it after adding images to
  /// the folders by hand, or to pick up an improved model. Returns how many
  /// labeled crops were embedded.
  Future<int> reindex() async {
    final base = await facesDir();
    // Keep inbox entries; rebuild all labeled entries from disk.
    _index.removeWhere((_, rec) => rec.label != null);
    var count = 0;
    for (final person in await personNames()) {
      for (final f in await cropsFor(person)) {
        final emb = await service.embedCrop(await f.readAsBytes());
        if (emb == null) continue;
        _index[_rel(base, f)] = _Rec(label: person, embedding: emb);
        count++;
      }
    }
    await _saveIndex();
    return count;
  }
}
