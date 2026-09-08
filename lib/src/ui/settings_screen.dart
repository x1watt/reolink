import 'package:flutter/material.dart';

import '../app_controller.dart';
import '../config/device_config.dart';
import '../config/settings.dart';
import '../reolink/event_poller.dart';
import 'zone_editor.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({
    super.key,
    required this.controller,
    required this.settings,
  });

  final AppController controller;
  final Settings settings;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  late final TextEditingController _host;
  late final TextEditingController _user;
  late final TextEditingController _pass;
  late final TextEditingController _xprsCall;
  var _saving = false;

  @override
  void initState() {
    super.initState();
    final c = widget.controller.config;
    _host = TextEditingController(text: c?.host ?? '');
    _user = TextEditingController(text: c?.username ?? 'admin');
    _pass = TextEditingController(text: c?.password ?? '');
    _xprsCall = TextEditingController(text: widget.settings.xprsCallsign);
  }

  @override
  void dispose() {
    _host.dispose();
    _user.dispose();
    _pass.dispose();
    _xprsCall.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    setState(() => _saving = true);
    final existing = widget.controller.config;
    final config =
        (existing ??
                const DeviceConfig(host: '', username: 'admin', password: ''))
            .copyWith(
              host: _host.text.trim(),
              username: _user.text.trim(),
              password: _pass.text,
            );
    await widget.controller.connect(config);
    if (mounted) setState(() => _saving = false);
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.settings;
    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: AnimatedBuilder(
        animation: s,
        builder: (context, _) => ListView(
          padding: const EdgeInsets.all(16),
          children: [
            _section('Doorbell'),
            TextField(
              controller: _host,
              decoration: const InputDecoration(
                labelText: 'IP address',
                helperText:
                    'The app re-finds the doorbell automatically if DHCP moves it.',
              ),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _user,
              decoration: const InputDecoration(labelText: 'Username'),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _pass,
              obscureText: true,
              decoration: const InputDecoration(labelText: 'Password'),
            ),
            const SizedBox(height: 6),
            Text(
              'Stored in ${widget.controller.credentials.sourceDescription}',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: _saving ? null : _save,
              icon: const Icon(Icons.link),
              label: Text(_saving ? 'Connecting…' : 'Save and connect'),
            ),

            _section('Do not disturb'),
            AnimatedBuilder(
              animation: widget.controller,
              builder: (context, _) {
                final muted = widget.controller.isMuted;
                final left = widget.controller.muteRemaining;
                return SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  value: muted,
                  onChanged: (on) => on
                      ? widget.controller.muteFor(Settings.defaultMute)
                      : widget.controller.unmute(),
                  title: const Text('Mute the doorbell'),
                  subtitle: Text(
                    muted && left != null
                        ? 'Muted — ${AppController.fmtShort(left)} left, then it '
                              'unmutes automatically'
                        : 'Silences notifications, chime and popups for 6 hours. '
                              'Events are still recorded.',
                  ),
                );
              },
            ),

            _section('When something is detected'),
            RadioGroup<RingAction>(
              groupValue: s.ringAction,
              onChanged: (v) => v == null ? null : s.setRingAction(v),
              child: Column(
                children: [
                  for (final action in RingAction.values)
                    RadioListTile<RingAction>(
                      value: action,
                      title: Text(action.label),
                    ),
                ],
              ),
            ),
            SwitchListTile(
              value: s.playChime,
              onChanged: s.setPlayChime,
              title: const Text('Play a chime on this machine'),
              subtitle: const Text('So you hear the bell from another room'),
            ),
            SwitchListTile(
              value: s.saveSnapshot,
              onChanged: s.setSaveSnapshot,
              title: const Text('Save a snapshot'),
            ),
            SwitchListTile(
              value: s.saveClip,
              onChanged: s.setSaveClip,
              title: const Text('Record a short clip'),
              subtitle: Text(
                '${s.clipSeconds} seconds, needs ffmpeg installed',
              ),
            ),
            SwitchListTile(
              value: s.preBufferEnabled,
              onChanged: s.setPreBufferEnabled,
              title: const Text('Keep footage from before the ring'),
              subtitle: const Text(
                'Rolling pre-recording so a clip includes the approach. Off by '
                'default: it holds a constant connection to the doorbell.',
              ),
            ),
            Slider(
              value: s.clipSeconds.toDouble(),
              min: 5,
              max: 60,
              divisions: 11,
              label: '${s.clipSeconds}s',
              onChanged: (v) => s.setClipSeconds(v.round()),
            ),

            _section('Detection zone'),
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.crop_free),
              title: const Text('Edit the watched area'),
              subtitle: const Text(
                'Paint the entrance over a live snapshot. Enforced on the '
                'camera, so movement elsewhere never reaches the app.',
              ),
              trailing: const Icon(Icons.chevron_right),
              onTap: widget.controller.api == null
                  ? null
                  : () => Navigator.of(context).push(
                      MaterialPageRoute<bool>(
                        builder: (_) =>
                            ZoneEditorScreen(api: widget.controller.api!),
                      ),
                    ),
            ),

            _section('XPRS LAN bridge'),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              value: s.xprsEnabled,
              onChanged: s.setXprsEnabled,
              title: const Text('Announce a doorbell press on the LAN'),
              subtitle: const Text(
                'Broadcasts an XPRS message that every station on the network '
                'receives. Button press only.',
              ),
            ),
            if (s.xprsEnabled) ...[
              TextField(
                controller: _xprsCall,
                decoration: const InputDecoration(
                  labelText: 'Sender callsign',
                  helperText: 'X4… marks an automated device',
                ),
                onSubmitted: s.setXprsCallsign,
                onChanged: s.setXprsCallsign,
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                value: s.xprsScopeLocal,
                onChanged: s.setXprsScopeLocal,
                title: const Text('LAN only (scope:local)'),
                subtitle: const Text(
                  'Keeps it off LoRa/Reticulum and in the Local room',
                ),
              ),
              Align(
                alignment: Alignment.centerLeft,
                child: OutlinedButton.icon(
                  onPressed: () async {
                    final ok = await widget.controller.sendXprsTest();
                    if (!context.mounted) return;
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        content: Text(
                          ok
                              ? 'Test broadcast sent on the LAN'
                              : 'Test broadcast failed',
                        ),
                      ),
                    );
                  },
                  icon: const Icon(Icons.wifi_tethering),
                  label: const Text('Send test broadcast'),
                ),
              ),
            ],

            _section('Face recognition'),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              value: s.faceRecognitionEnabled,
              onChanged: s.setFaceRecognitionEnabled,
              title: const Text('Recognize visitors'),
              subtitle: const Text(
                'Detects a face on rings, person-detections and motion, names '
                'repeat callers in the notification, and files each face in the '
                'Faces tab. Frames with no face are ignored. Runs on-device.',
              ),
            ),
            if (s.faceRecognitionEnabled) ...[
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Match strictness'),
                subtitle: Text(
                  'Similarity ≥ ${s.faceMatchThreshold.toStringAsFixed(2)} '
                  'counts as the same person. Higher = fewer false matches. '
                  'Enrolling several photos per person helps most.',
                ),
              ),
              Slider(
                value: s.faceMatchThreshold.clamp(0.3, 0.8),
                min: 0.3,
                max: 0.8,
                divisions: 10,
                label: s.faceMatchThreshold.toStringAsFixed(2),
                onChanged: (v) => s.setFaceMatchThreshold(
                  double.parse(v.toStringAsFixed(2)),
                ),
              ),
              Align(
                alignment: Alignment.centerLeft,
                child: OutlinedButton.icon(
                  onPressed: () async {
                    final n = await widget.controller.faceStore.reindex();
                    if (!context.mounted) return;
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        content: Text('Re-learned $n labeled face(s)'),
                      ),
                    );
                  },
                  icon: const Icon(Icons.model_training),
                  label: const Text('Re-learn from folders'),
                ),
              ),
            ],

            _section('Triggers'),
            for (final t in DoorbellTrigger.values)
              SwitchListTile(
                value: s.triggerEnabled(t),
                onChanged: t == DoorbellTrigger.visitor
                    ? null
                    : (v) => s.setTriggerEnabled(t, v),
                title: Text(t.label),
                subtitle: t == DoorbellTrigger.visitor
                    ? const Text('The button press. Always on.')
                    : null,
              ),

            _section('Stream and polling'),
            SwitchListTile(
              value: s.useMainStream,
              onChanged: s.setUseMainStream,
              title: const Text('Open in high definition'),
              subtitle: const Text(
                'Main stream 2560x1920 (default). Turn off for the faster, '
                'lighter 640x480 substream.',
              ),
            ),
            SwitchListTile(
              value: s.talkOnOpen,
              onChanged: s.setTalkOnOpen,
              title: const Text('Start talking as soon as the view opens'),
              subtitle: const Text(
                'Off by default so the door cannot hear the '
                'room unexpectedly',
              ),
            ),
            ListTile(
              title: const Text('Poll interval'),
              subtitle: Text(
                '${s.pollInterval.inMilliseconds} ms — how quickly '
                'a press is noticed',
              ),
            ),
            Slider(
              value: s.pollInterval.inMilliseconds.toDouble(),
              min: 200,
              max: 2000,
              divisions: 9,
              label: '${s.pollInterval.inMilliseconds} ms',
              onChanged: (v) => s.setPollMillis(v.round()),
            ),
            ListTile(
              title: const Text('Repeat suppression'),
              subtitle: Text(
                '${s.cooldown.inSeconds} s between notifications '
                'for the same trigger',
              ),
            ),
            Slider(
              value: s.cooldown.inSeconds.toDouble(),
              min: 0,
              max: 60,
              divisions: 12,
              label: '${s.cooldown.inSeconds} s',
              onChanged: (v) => s.setCooldownSeconds(v.round()),
            ),
          ],
        ),
      ),
    );
  }

  Widget _section(String title) => Padding(
    padding: const EdgeInsets.only(top: 24, bottom: 8),
    child: Text(
      title,
      style: Theme.of(
        context,
      ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold),
    ),
  );
}
