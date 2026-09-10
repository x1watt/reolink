import 'dart:io';

import 'package:flutter/material.dart';

import '../app_controller.dart';
import '../config/settings.dart';
import '../reolink/event_poller.dart';
import 'clip_player.dart';
import 'faces_screen.dart';
import 'gallery_screen.dart';
import 'zone_editor.dart';
import 'settings_screen.dart';

/// The app shell: a bottom tab bar over the dashboard, gallery and faces.
class HomeScreen extends StatefulWidget {
  const HomeScreen({
    super.key,
    required this.controller,
    required this.settings,
    required this.onOpenLive,
  });

  final AppController controller;
  final Settings settings;
  final VoidCallback onOpenLive;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  int _tab = 0;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: IndexedStack(
        index: _tab,
        children: [
          _DashboardScreen(
            controller: widget.controller,
            settings: widget.settings,
            onOpenLive: widget.onOpenLive,
          ),
          GalleryScreen(store: widget.controller.captureStore),
          FacesScreen(
            controller: widget.controller,
            settings: widget.settings,
          ),
        ],
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tab,
        onDestinationSelected: (i) => setState(() => _tab = i),
        destinations: const [
          NavigationDestination(
            icon: Icon(Icons.dashboard_outlined),
            selectedIcon: Icon(Icons.dashboard),
            label: 'Dashboard',
          ),
          NavigationDestination(
            icon: Icon(Icons.photo_library_outlined),
            selectedIcon: Icon(Icons.photo_library),
            label: 'Gallery',
          ),
          NavigationDestination(
            icon: Icon(Icons.face_outlined),
            selectedIcon: Icon(Icons.face),
            label: 'Faces',
          ),
        ],
      ),
    );
  }
}

/// The status dashboard (the app's original home view), now the first tab.
class _DashboardScreen extends StatelessWidget {
  const _DashboardScreen({
    required this.controller,
    required this.settings,
    required this.onOpenLive,
  });

  final AppController controller;
  final Settings settings;
  final VoidCallback onOpenLive;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        final config = controller.config;
        final info = controller.deviceInfo;
        return Scaffold(
          appBar: AppBar(
            title: Text(
              info?.name.isNotEmpty == true ? info!.name : 'reolinkside',
            ),
            actions: [
              IconButton(
                tooltip: 'Settings',
                icon: const Icon(Icons.settings),
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => SettingsScreen(
                      controller: controller,
                      settings: settings,
                    ),
                  ),
                ),
              ),
            ],
          ),
          body: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              _StatusCard(controller: controller),
              const SizedBox(height: 12),
              Row(
                children: [
                  FilledButton.icon(
                    onPressed: config == null ? null : onOpenLive,
                    icon: const Icon(Icons.videocam),
                    label: const Text('Open live view'),
                  ),
                  const SizedBox(width: 12),
                  OutlinedButton.icon(
                    onPressed: config == null
                        ? null
                        : () => controller.simulateRing(),
                    icon: const Icon(Icons.notifications_active),
                    label: const Text('Test ring'),
                  ),
                  const SizedBox(width: 12),
                  OutlinedButton.icon(
                    onPressed: controller.api == null
                        ? null
                        : () => Navigator.of(context).push(
                            MaterialPageRoute<bool>(
                              builder: (_) =>
                                  ZoneEditorScreen(api: controller.api!),
                            ),
                          ),
                    icon: const Icon(Icons.crop_free),
                    label: const Text('Detection zone'),
                  ),
                ],
              ),
              const SizedBox(height: 20),
              _DetectorRow(controller: controller),
              const SizedBox(height: 20),
              Row(
                children: [
                  Text(
                    'Recent captures',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  const Spacer(),
                  TextButton.icon(
                    onPressed: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) =>
                            GalleryScreen(store: controller.captureStore),
                      ),
                    ),
                    icon: const Icon(Icons.photo_library),
                    label: const Text('Gallery'),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              _CaptureStrip(controller: controller),
              const SizedBox(height: 20),
              Text('Activity', style: Theme.of(context).textTheme.titleMedium),
              const SizedBox(height: 8),
              _LogList(controller: controller),
            ],
          ),
        );
      },
    );
  }
}

class _StatusCard extends StatelessWidget {
  const _StatusCard({required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final status = controller.status;
    final (icon, color, label) = switch (status) {
      PollerStatus.connected => (
        Icons.check_circle,
        Colors.green,
        'Watching the doorbell',
      ),
      PollerStatus.searching => (
        Icons.search,
        Colors.orange,
        controller.statusMessage ?? 'Searching the LAN',
      ),
      PollerStatus.error => (
        Icons.error,
        theme.colorScheme.error,
        controller.statusMessage ?? 'Connection problem',
      ),
      PollerStatus.stopped => (Icons.pause_circle, Colors.grey, 'Stopped'),
    };
    final info = controller.deviceInfo;
    final config = controller.config;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(icon, color: color),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(label, style: theme.textTheme.titleMedium),
                ),
              ],
            ),
            if (status == PollerStatus.searching &&
                controller.searchProgress > 0) ...[
              const SizedBox(height: 10),
              LinearProgressIndicator(value: controller.searchProgress),
            ],
            const SizedBox(height: 12),
            if (config != null)
              Text(
                '${config.host}  •  ${info?.model ?? 'unknown model'}'
                '${info != null ? '  •  fw ${info.firmware}' : ''}',
                style: theme.textTheme.bodySmall,
              ),
            if (controller.lastPoll != null)
              Text(
                'Last poll ${_hms(controller.lastPoll!)}',
                style: theme.textTheme.bodySmall,
              ),
          ],
        ),
      ),
    );
  }

  static String _hms(DateTime t) {
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
  }
}

/// Live view of what the camera currently reports, straight from GetEvents.
class _DetectorRow extends StatelessWidget {
  const _DetectorRow({required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final snap = controller.lastSnapshot;
    if (snap == null) return const SizedBox.shrink();
    final chips = <Widget>[];
    for (final t in DoorbellTrigger.values) {
      final state = switch (t) {
        DoorbellTrigger.visitor => snap.visitor,
        DoorbellTrigger.motion => snap.motion,
        _ => snap.aiFor(t.aiKey!),
      };
      if (!state.supported) continue;
      chips.add(
        Chip(
          avatar: Icon(
            state.active ? Icons.circle : Icons.circle_outlined,
            size: 14,
            color: state.active ? Colors.red : Colors.grey,
          ),
          label: Text(t.label),
        ),
      );
    }
    return Wrap(spacing: 8, runSpacing: 8, children: chips);
  }
}

class _CaptureStrip extends StatelessWidget {
  const _CaptureStrip({required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final captures = controller.captures;
    if (captures.isEmpty) {
      return Text('Nothing yet.', style: Theme.of(context).textTheme.bodySmall);
    }
    return SizedBox(
      height: 130,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: captures.length,
        separatorBuilder: (_, _) => const SizedBox(width: 10),
        itemBuilder: (context, i) {
          final c = captures[i];
          final file = File(c.snapshotPath);
          final clip = c.clipPath;
          return InkWell(
            borderRadius: BorderRadius.circular(8),
            // A single tap plays the clip; if there is none, open the still.
            onTap: () {
              if (clip != null && File(clip).existsSync()) {
                Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => ClipPlayerScreen(file: File(clip)),
                  ),
                );
              } else if (file.existsSync()) {
                Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => PhotoScreen(
                      file: file,
                      title: '${c.trigger} ${_hm(c.at)}',
                    ),
                  ),
                );
              }
            },
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Stack(
                  children: [
                    ClipRRect(
                      borderRadius: BorderRadius.circular(8),
                      child: file.existsSync()
                          ? Image.file(file, height: 96, fit: BoxFit.cover)
                          : Container(
                              width: 128,
                              height: 96,
                              color: Colors.black12,
                            ),
                    ),
                    if (clip != null)
                      const Positioned(
                        right: 4,
                        bottom: 4,
                        child: Icon(
                          Icons.play_circle_fill,
                          color: Colors.white,
                          size: 22,
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  '${c.trigger} ${_hm(c.at)}',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  static String _hm(DateTime t) {
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(t.hour)}:${two(t.minute)}';
  }
}

class _LogList extends StatelessWidget {
  const _LogList({required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final lines = controller.log.take(40).toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final line in lines)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 2),
            child: Text(
              '${_hms(line.at)}  ${line.text}',
              style: Theme.of(
                context,
              ).textTheme.bodySmall?.copyWith(fontFamily: 'monospace'),
            ),
          ),
      ],
    );
  }

  static String _hms(DateTime t) {
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
  }
}
