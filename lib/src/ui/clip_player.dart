import 'dart:io';

import 'package:flutter/material.dart';

import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

/// Reveal-in-folder / share / copy actions for a saved media file, as AppBar
/// icons. Linux desktop: uses the FileManager1 D-Bus interface, xclip and
/// external apps (telegram-desktop, xdg-open) via short-lived processes — all
/// off the UI isolate.
List<Widget> mediaFileActions(BuildContext context, File file) {
  return [
    IconButton(
      tooltip: 'Show in folder',
      icon: const Icon(Icons.folder_open),
      onPressed: () => _revealInFolder(context, file),
    ),
    IconButton(
      tooltip: 'Share',
      icon: const Icon(Icons.share),
      onPressed: () => _share(context, file),
    ),
    IconButton(
      tooltip: 'Copy file to clipboard',
      icon: const Icon(Icons.content_copy),
      onPressed: () => _copyToClipboard(context, file),
    ),
  ];
}

void _toast(ScaffoldMessengerState messenger, String msg) {
  messenger
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(msg)));
}

Future<bool> _has(String cmd) async {
  try {
    final r = await Process.run('which', [cmd]);
    return r.exitCode == 0;
  } catch (_) {
    return false;
  }
}

/// Opens the file manager with the file selected (FileManager1.ShowItems),
/// falling back to just opening the containing folder.
Future<void> _revealInFolder(BuildContext context, File file) async {
  final messenger = ScaffoldMessenger.of(context);
  final uri = Uri.file(file.path).toString();
  try {
    final r = await Process.run('dbus-send', [
      '--session',
      '--print-reply',
      '--dest=org.freedesktop.FileManager1',
      '--type=method_call',
      '/org/freedesktop/FileManager1',
      'org.freedesktop.FileManager1.ShowItems',
      'array:string:$uri',
      'string:',
    ]);
    if (r.exitCode == 0) return;
  } catch (_) {
    // fall through
  }
  try {
    await Process.run('xdg-open', [file.parent.path]);
  } catch (e) {
    _toast(messenger, 'Could not open the folder: $e');
  }
}

/// Puts the file itself on the clipboard as a `text/uri-list`, so it can be
/// pasted into a chat (Telegram), a file manager, an email, etc.
Future<void> _copyToClipboard(BuildContext context, File file) async {
  final messenger = ScaffoldMessenger.of(context);
  final uriList = '${Uri.file(file.path)}\n';
  try {
    if (!await _has('xclip')) {
      _toast(messenger, 'Install xclip to copy files to the clipboard');
      return;
    }
    // xclip forks to keep serving the selection while the app is alive.
    final p = await Process.start('xclip', [
      '-selection',
      'clipboard',
      '-t',
      'text/uri-list',
    ]);
    p.stdin.write(uriList);
    await p.stdin.flush();
    await p.stdin.close();
    _toast(messenger, 'Clip copied, paste it into Telegram, a folder, etc.');
  } catch (e) {
    _toast(messenger, 'Copy failed: $e');
  }
}

/// Shows the available ways to send the clip to another app.
Future<void> _share(BuildContext context, File file) async {
  final messenger = ScaffoldMessenger.of(context);
  final hasTelegram = await _has('telegram-desktop');
  if (!context.mounted) return;
  await showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    builder: (sheetCtx) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (hasTelegram)
            ListTile(
              leading: const Icon(Icons.send),
              title: const Text('Send via Telegram'),
              onTap: () async {
                Navigator.of(sheetCtx).pop();
                try {
                  await Process.start('telegram-desktop', [
                    '-sendpath',
                    file.path,
                  ]);
                } catch (e) {
                  _toast(messenger, 'Telegram launch failed: $e');
                }
              },
            ),
          ListTile(
            leading: const Icon(Icons.open_in_new),
            title: const Text('Open in default app'),
            onTap: () async {
              Navigator.of(sheetCtx).pop();
              try {
                await Process.run('xdg-open', [file.path]);
              } catch (e) {
                _toast(messenger, 'Open failed: $e');
              }
            },
          ),
          ListTile(
            leading: const Icon(Icons.content_copy),
            title: const Text('Copy file to clipboard'),
            onTap: () {
              Navigator.of(sheetCtx).pop();
              _copyToClipboard(context, file);
            },
          ),
        ],
      ),
    ),
  );
}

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
      appBar: AppBar(
        title: Text(widget.file.path.split(Platform.pathSeparator).last),
        actions: mediaFileActions(context, widget.file),
      ),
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
      appBar: AppBar(
        title: Text(title ?? file.path.split(Platform.pathSeparator).last),
        actions: mediaFileActions(context, file),
      ),
      body: Center(
        child: file.existsSync()
            ? InteractiveViewer(child: Image.file(file))
            : const Icon(Icons.image_not_supported, color: Colors.white38, size: 64),
      ),
    );
  }
}
