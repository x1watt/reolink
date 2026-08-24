import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../reolink/detection_zone.dart';
import '../reolink/reolink_api.dart';

/// Paint the part of the frame the camera should watch — the entrance — over a
/// live snapshot, and push it to the camera.
///
/// The zone is enforced on the camera itself, so filtered-out movement never
/// reaches the app at all.
class ZoneEditorScreen extends StatefulWidget {
  const ZoneEditorScreen({super.key, required this.api});

  final ReolinkApi api;

  @override
  State<ZoneEditorScreen> createState() => _ZoneEditorScreenState();
}

class _ZoneEditorScreenState extends State<ZoneEditorScreen> {
  Uint8List? _background;
  MdAlarmConfig? _md;
  AiAlarmConfig? _ai;
  DetectionZone? _zone;

  bool _loading = true;
  bool _saving = false;
  String? _error;

  /// Painting adds to the zone; the eraser removes from it.
  bool _erasing = false;
  double _brush = 3;

  /// Applying the same shape to person detection is almost always what you
  /// want, and the AI zone is what the dwell filter runs on.
  bool _applyToAi = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final md = await widget.api.getMotionZone();
      AiAlarmConfig? ai;
      try {
        ai = await widget.api.getAiZone('people');
      } on ReolinkApiException {
        ai = null; // Not every model exposes a person zone.
      }
      Uint8List? snap;
      try {
        snap = await widget.api.snapshot();
      } catch (_) {
        snap = null; // The grid is still editable without a backdrop.
      }
      if (!mounted) return;
      setState(() {
        _md = md;
        _ai = ai;
        _zone = md.zone.copy();
        _background = snap;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '$e';
        _loading = false;
      });
    }
  }

  Future<void> _save() async {
    final md = _md, zone = _zone;
    if (md == null || zone == null) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      md.zone = zone;
      await widget.api.setMotionZone(md);
      final ai = _ai;
      if (_applyToAi && ai != null) {
        ai.zone = zone.resampleTo(ai.zone.cols, ai.zone.rows);
        await widget.api.setAiZone(ai);
      }
      if (!mounted) return;
      setState(() => _saving = false);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Detection zone saved to the camera')),
      );
      Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = '$e';
      });
    }
  }

  void _paintAt(Offset local, Size canvas) {
    final zone = _zone;
    if (zone == null || canvas.width <= 0 || canvas.height <= 0) return;
    final col = (local.dx / canvas.width * zone.cols).floor();
    final row = (local.dy / canvas.height * zone.rows).floor();
    setState(() => zone.brush(col, row, _brush.round(), !_erasing));
  }

  @override
  Widget build(BuildContext context) {
    final zone = _zone;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Detection zone'),
        actions: [
          IconButton(
            tooltip: 'Reload from camera',
            onPressed: _loading ? null : _load,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : zone == null
          ? Center(child: Text(_error ?? 'Could not read the zone'))
          : Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                  child: Text(
                    'Paint the entrance. Only movement inside the '
                    'highlighted area raises an alert.',
                    style: Theme.of(context).textTheme.bodyMedium,
                  ),
                ),
                Expanded(child: _canvas(zone)),
                _toolbar(zone),
              ],
            ),
    );
  }

  Widget _canvas(DetectionZone zone) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: AspectRatio(
          // The zone grid is 80x60, so the frame it maps onto is 4:3.
          aspectRatio: zone.cols / zone.rows,
          child: LayoutBuilder(
            builder: (context, constraints) {
              final size = Size(constraints.maxWidth, constraints.maxHeight);
              return GestureDetector(
                behavior: HitTestBehavior.opaque,
                onPanStart: (d) => _paintAt(d.localPosition, size),
                onPanUpdate: (d) => _paintAt(d.localPosition, size),
                onTapDown: (d) => _paintAt(d.localPosition, size),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      if (_background != null)
                        Image.memory(_background!, fit: BoxFit.fill)
                      else
                        const ColoredBox(color: Color(0xFF101010)),
                      CustomPaint(painter: _ZonePainter(zone)),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _toolbar(DetectionZone zone) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 16),
      color: Colors.black,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              SegmentedButton<bool>(
                segments: const [
                  ButtonSegment(
                    value: false,
                    icon: Icon(Icons.brush),
                    label: Text('Paint'),
                  ),
                  ButtonSegment(
                    value: true,
                    icon: Icon(Icons.cleaning_services),
                    label: Text('Erase'),
                  ),
                ],
                selected: {_erasing},
                onSelectionChanged: (s) => setState(() => _erasing = s.first),
              ),
              OutlinedButton(
                onPressed: () => setState(() => zone.fill(true)),
                child: const Text('All'),
              ),
              OutlinedButton(
                onPressed: () => setState(() => zone.fill(false)),
                child: const Text('None'),
              ),
              OutlinedButton(
                onPressed: () => setState(zone.invert),
                child: const Text('Invert'),
              ),
              Text(
                '${(zone.watchedFraction * 100).round()}% watched',
                style: theme.textTheme.bodySmall,
              ),
            ],
          ),
          Row(
            children: [
              const Icon(Icons.circle, size: 14),
              Expanded(
                child: Slider(
                  value: _brush,
                  min: 1,
                  max: 10,
                  divisions: 9,
                  label: 'Brush ${_brush.round()}',
                  onChanged: (v) => setState(() => _brush = v),
                ),
              ),
            ],
          ),
          if (_ai != null)
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              value: _applyToAi,
              onChanged: (v) => setState(() => _applyToAi = v ?? true),
              title: const Text('Use the same area for person detection'),
              subtitle: Text(
                'Person sensitivity ${_ai!.sensitivity}, '
                'dwell filter ${_ai!.stayTime}s',
              ),
            ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(
                _error!,
                style: TextStyle(color: theme.colorScheme.error),
              ),
            ),
          Row(
            children: [
              FilledButton.icon(
                onPressed: _saving ? null : _save,
                icon: const Icon(Icons.save),
                label: Text(_saving ? 'Saving…' : 'Save to camera'),
              ),
              const SizedBox(width: 12),
              TextButton(
                onPressed: () => Navigator.of(context).pop(false),
                child: const Text('Cancel'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _ZonePainter extends CustomPainter {
  _ZonePainter(this.zone);

  final DetectionZone zone;

  @override
  void paint(Canvas canvas, Size size) {
    final cellW = size.width / zone.cols;
    final cellH = size.height / zone.rows;
    final watched = Paint()..color = const Color(0x5533B5E5);
    final ignored = Paint()..color = const Color(0x99000000);

    // Merge horizontal runs so a 4800-cell grid is a few hundred draw calls.
    for (var row = 0; row < zone.rows; row++) {
      var col = 0;
      while (col < zone.cols) {
        final value = zone.at(col, row);
        var end = col + 1;
        while (end < zone.cols && zone.at(end, row) == value) {
          end++;
        }
        canvas.drawRect(
          Rect.fromLTWH(col * cellW, row * cellH, (end - col) * cellW, cellH),
          value ? watched : ignored,
        );
        col = end;
      }
    }

    // Outline the watched area so its shape stays readable over the picture.
    final edge = Paint()
      ..color = const Color(0xFF4FC3F7)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5;
    for (var row = 0; row < zone.rows; row++) {
      for (var col = 0; col < zone.cols; col++) {
        if (!zone.at(col, row)) continue;
        final x = col * cellW, y = row * cellH;
        if (row == 0 || !zone.at(col, row - 1)) {
          canvas.drawLine(Offset(x, y), Offset(x + cellW, y), edge);
        }
        if (row == zone.rows - 1 || !zone.at(col, row + 1)) {
          canvas.drawLine(
            Offset(x, y + cellH),
            Offset(x + cellW, y + cellH),
            edge,
          );
        }
        if (col == 0 || !zone.at(col - 1, row)) {
          canvas.drawLine(Offset(x, y), Offset(x, y + cellH), edge);
        }
        if (col == zone.cols - 1 || !zone.at(col + 1, row)) {
          canvas.drawLine(
            Offset(x + cellW, y),
            Offset(x + cellW, y + cellH),
            edge,
          );
        }
      }
    }
  }

  @override
  bool shouldRepaint(_ZonePainter oldDelegate) => true;
}
