import 'dart:io';

import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../storage/capture_store.dart';

/// One saved event on disk: a still and/or a clip sharing a timestamp.
class _Event {
  _Event(this.stamp, this.at, this.tag);

  final String stamp; // YYYYMMDD-HHMMSS
  final DateTime at;
  final String tag; // visitor / person / motion / screenshot
  File? image;
  File? clip;

  String get title {
    final label = tag[0].toUpperCase() + tag.substring(1);
    String two(int v) => v.toString().padLeft(2, '0');
    return '$label · ${two(at.hour)}:${two(at.minute)}';
  }

  String get day {
    String two(int v) => v.toString().padLeft(2, '0');
    return '${at.year}-${two(at.month)}-${two(at.day)}';
  }
}

/// Browse saved doorbell events (photos and clips) from disk.
class GalleryScreen extends StatefulWidget {
  const GalleryScreen({super.key, required this.store});

  final CaptureStore store;

  @override
  State<GalleryScreen> createState() => _GalleryScreenState();
}

class _GalleryScreenState extends State<GalleryScreen> {
  List<_Event> _events = [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    final files = await widget.store.recent(limit: 500);
    // Filenames are `YYYYMMDD-HHMMSS-<tag>.<ext>`; group by the timestamp.
    final byStamp = <String, _Event>{};
    final re = RegExp(r'(\d{8}-\d{6})-([a-zA-Z_]+)\.(jpg|png|mp4)$');
    for (final f in files) {
      final m = re.firstMatch(f.path.split('/').last);
      if (m == null) continue;
      final stamp = m.group(1)!;
      final tag = m.group(2)!;
      final ext = m.group(3)!;
      final ev = byStamp.putIfAbsent(
        stamp,
        () => _Event(stamp, _parseStamp(stamp), tag),
      );
      if (ext == 'mp4') {
        ev.clip = f;
      } else {
        ev.image ??= f;
      }
    }
    final events = byStamp.values.toList()
      ..sort((a, b) => b.stamp.compareTo(a.stamp)); // newest first
    if (!mounted) return;
    setState(() {
      _events = events;
      _loading = false;
    });
  }

  static DateTime _parseStamp(String s) {
    // YYYYMMDD-HHMMSS
    int p(int a, int b) => int.parse(s.substring(a, b));
    return DateTime(p(0, 4), p(4, 6), p(6, 8), p(9, 11), p(11, 13), p(13, 15));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Doorbell gallery'),
        actions: [
          IconButton(
            tooltip: 'Reload',
            onPressed: _loading ? null : _load,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _events.isEmpty
          ? const Center(child: Text('No saved events yet.'))
          : _grid(),
    );
  }

  Widget _grid() {
    // Group events under day headers.
    final widgets = <Widget>[];
    String? currentDay;
    final row = <_Event>[];

    void flushRow() {
      if (row.isEmpty) return;
      widgets.add(
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final e in row) Expanded(child: _tile(e)),
            for (var i = row.length; i < 3; i++)
              const Expanded(child: SizedBox()),
          ],
        ),
      );
      row.clear();
    }

    for (final e in _events) {
      if (e.day != currentDay) {
        flushRow();
        currentDay = e.day;
        widgets.add(
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 16, 12, 4),
            child: Text(e.day, style: Theme.of(context).textTheme.titleSmall),
          ),
        );
      }
      row.add(e);
      if (row.length == 3) flushRow();
    }
    flushRow();

    return ListView(children: widgets);
  }

  Widget _tile(_Event e) {
    final img = e.image;
    return Padding(
      padding: const EdgeInsets.all(4),
      child: InkWell(
        onTap: () => Navigator.of(
          context,
        ).push(MaterialPageRoute<void>(builder: (_) => _EventDetail(event: e))),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            AspectRatio(
              aspectRatio: 4 / 3,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    if (img != null && img.existsSync())
                      Image.file(img, fit: BoxFit.cover)
                    else
                      Container(
                        color: Colors.black26,
                        child: const Icon(
                          Icons.videocam,
                          color: Colors.white38,
                        ),
                      ),
                    if (e.clip != null)
                      const Positioned(
                        right: 4,
                        bottom: 4,
                        child: Icon(
                          Icons.play_circle_fill,
                          color: Colors.white,
                          size: 26,
                        ),
                      ),
                  ],
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.only(top: 4, left: 2),
              child: Text(
                e.title,
                style: Theme.of(context).textTheme.bodySmall,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _EventDetail extends StatelessWidget {
  const _EventDetail({required this.event});

  final _Event event;

  @override
  Widget build(BuildContext context) {
    final img = event.image;
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(title: Text('${event.title}  ·  ${event.day}')),
      body: Column(
        children: [
          Expanded(
            child: Center(
              child: img != null && img.existsSync()
                  ? InteractiveViewer(child: Image.file(img))
                  : const Icon(
                      Icons.image_not_supported,
                      color: Colors.white38,
                      size: 64,
                    ),
            ),
          ),
          if (event.clip != null)
            Padding(
              padding: const EdgeInsets.all(12),
              child: FilledButton.icon(
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => _ClipPlayer(file: event.clip!),
                  ),
                ),
                icon: const Icon(Icons.play_arrow),
                label: const Text('Play clip'),
              ),
            ),
        ],
      ),
    );
  }
}

class _ClipPlayer extends StatefulWidget {
  const _ClipPlayer({required this.file});

  final File file;

  @override
  State<_ClipPlayer> createState() => _ClipPlayerState();
}

class _ClipPlayerState extends State<_ClipPlayer> {
  late final Player _player = Player();
  late final VideoController _controller = VideoController(_player);

  @override
  void initState() {
    super.initState();
    _player.open(Media(widget.file.path));
  }

  @override
  void dispose() {
    _player.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(title: Text(widget.file.path.split('/').last)),
      body: Center(child: Video(controller: _controller)),
    );
  }
}
