import 'dart:io';

import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

/// Plays a saved clip (mp4) with media_kit. Auto-plays on open.
class ClipPlayerScreen extends StatefulWidget {
  const ClipPlayerScreen({super.key, required this.file});

  final File file;

  @override
  State<ClipPlayerScreen> createState() => _ClipPlayerScreenState();
}

class _ClipPlayerScreenState extends State<ClipPlayerScreen> {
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
      appBar: AppBar(title: Text(widget.file.path.split(Platform.pathSeparator).last)),
      body: Center(child: Video(controller: _controller)),
    );
  }
}

/// Shows a still image full-screen with pinch/drag zoom.
class PhotoScreen extends StatelessWidget {
  const PhotoScreen({super.key, required this.file, this.title});

  final File file;
  final String? title;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(title: Text(title ?? file.path.split(Platform.pathSeparator).last)),
      body: Center(
        child: file.existsSync()
            ? InteractiveViewer(child: Image.file(file))
            : const Icon(Icons.image_not_supported, color: Colors.white38, size: 64),
      ),
    );
  }
}
