import 'dart:math';

/// A rectangular grid mask telling the camera which part of the frame to watch.
///
/// The D340W uses an 80x60 grid for both motion (`MdAlarm.scope.table`) and AI
/// detection (`AiAlarm.scope.area`), serialised as one character per cell,
/// row-major, '1' for watched and '0' for ignored.
class DetectionZone {
  DetectionZone({
    required this.cols,
    required this.rows,
    required List<bool> cells,
  }) : assert(cells.length == cols * rows),
       _cells = List<bool>.of(cells);

  DetectionZone.filled(this.cols, this.rows, {bool value = true})
    : _cells = List<bool>.filled(cols * rows, value);

  final int cols;
  final int rows;
  final List<bool> _cells;

  int get length => _cells.length;
  List<bool> get cells => List<bool>.unmodifiable(_cells);

  bool at(int col, int row) => _cells[row * cols + col];

  void set(int col, int row, bool value) {
    if (col < 0 || col >= cols || row < 0 || row >= rows) return;
    _cells[row * cols + col] = value;
  }

  bool get isAllOn => _cells.every((c) => c);
  bool get isAllOff => _cells.every((c) => !c);
  int get watchedCount => _cells.where((c) => c).length;
  double get watchedFraction =>
      _cells.isEmpty ? 0 : watchedCount / _cells.length;

  void fill(bool value) {
    for (var i = 0; i < _cells.length; i++) {
      _cells[i] = value;
    }
  }

  void invert() {
    for (var i = 0; i < _cells.length; i++) {
      _cells[i] = !_cells[i];
    }
  }

  /// Paints a disc of [radiusCells] around a grid position, for finger and
  /// mouse painting.
  void brush(int col, int row, int radiusCells, bool value) {
    final r2 = radiusCells * radiusCells;
    for (var dy = -radiusCells; dy <= radiusCells; dy++) {
      for (var dx = -radiusCells; dx <= radiusCells; dx++) {
        if (dx * dx + dy * dy > r2) continue;
        set(col + dx, row + dy, value);
      }
    }
  }

  /// Fills the rectangle given in 0..1 frame coordinates.
  void setNormalizedRect(
    double left,
    double top,
    double right,
    double bottom,
    bool value,
  ) {
    final c0 = (left * cols).floor().clamp(0, cols - 1);
    final c1 = (right * cols).ceil().clamp(0, cols);
    final r0 = (top * rows).floor().clamp(0, rows - 1);
    final r1 = (bottom * rows).ceil().clamp(0, rows);
    for (var r = r0; r < r1; r++) {
      for (var c = c0; c < c1; c++) {
        set(c, r, value);
      }
    }
  }

  DetectionZone copy() => DetectionZone(cols: cols, rows: rows, cells: _cells);

  /// Resamples onto a different grid, so a zone drawn for motion can seed the
  /// AI zone even if a future firmware changes the resolution.
  DetectionZone resampleTo(int newCols, int newRows) {
    if (newCols == cols && newRows == rows) return copy();
    final out = DetectionZone.filled(newCols, newRows, value: false);
    for (var r = 0; r < newRows; r++) {
      for (var c = 0; c < newCols; c++) {
        final sc = min(cols - 1, (c * cols / newCols).floor());
        final sr = min(rows - 1, (r * rows / newRows).floor());
        out.set(c, r, at(sc, sr));
      }
    }
    return out;
  }

  String toTable() => String.fromCharCodes(_cells.map((c) => c ? 0x31 : 0x30));

  static DetectionZone fromTable(String table, int cols, int rows) {
    final expected = cols * rows;
    final cells = List<bool>.filled(expected, true);
    for (var i = 0; i < expected && i < table.length; i++) {
      cells[i] = table.codeUnitAt(i) != 0x30;
    }
    return DetectionZone(cols: cols, rows: rows, cells: cells);
  }

  @override
  bool operator ==(Object other) {
    if (other is! DetectionZone) return false;
    if (other.cols != cols || other.rows != rows) return false;
    for (var i = 0; i < _cells.length; i++) {
      if (_cells[i] != other._cells[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(cols, rows, toTable());
}

/// `GetMdAlarm` / `SetMdAlarm`. The whole object is round-tripped: the camera
/// expects every field back, not just the ones being changed.
class MdAlarmConfig {
  MdAlarmConfig(this.raw, this.zone);

  final Map<String, dynamic> raw;
  DetectionZone zone;

  static MdAlarmConfig fromJson(Map<String, dynamic> j) {
    final scope = j['scope'] as Map<String, dynamic>;
    return MdAlarmConfig(
      j,
      DetectionZone.fromTable(
        scope['table'] as String,
        scope['cols'] as int,
        scope['rows'] as int,
      ),
    );
  }

  /// Sensitivity is scheduled in four time slots; the UI edits them together.
  int get sensitivity {
    final slots = (raw['sens'] as List?)?.cast<Map<String, dynamic>>();
    if (slots == null || slots.isEmpty) return 0;
    return (slots.first['sensitivity'] as int?) ?? 0;
  }

  void setSensitivity(int value) {
    for (final key in ['sens', 'newSens']) {
      final section = raw[key];
      final slots = section is Map<String, dynamic>
          ? (section['sens'] as List?)
          : (section as List?);
      if (slots == null) continue;
      for (final slot in slots.cast<Map<String, dynamic>>()) {
        slot['sensitivity'] = value;
      }
    }
  }

  Map<String, dynamic> toJson() {
    final out = Map<String, dynamic>.of(raw);
    final scope = Map<String, dynamic>.of(out['scope'] as Map<String, dynamic>);
    scope['table'] = zone.toTable();
    // The camera rejects a scope without its dimensions.
    scope['cols'] = zone.cols;
    scope['rows'] = zone.rows;
    out['scope'] = scope;
    // SetMdAlarm answers "param error" (-4) if newSens is echoed back, even
    // though GetMdAlarm returns it. Sending `sens` alone is accepted.
    out.remove('newSens');
    return out;
  }
}

/// `GetAiAlarm` / `SetAiAlarm` for one AI type, e.g. `people`.
class AiAlarmConfig {
  AiAlarmConfig(this.raw, this.zone);

  final Map<String, dynamic> raw;
  DetectionZone zone;

  String get aiType => (raw['ai_type'] as String?) ?? 'people';

  int get sensitivity => (raw['sensitivity'] as int?) ?? 0;
  set sensitivity(int v) => raw['sensitivity'] = v;

  /// Seconds a target must remain in the zone before the camera raises the
  /// alarm. This is the camera's own dwell filter: it separates someone
  /// waiting at the door from someone walking past it.
  int get stayTime => (raw['stay_time'] as int?) ?? 0;
  set stayTime(int v) => raw['stay_time'] = v;

  static AiAlarmConfig fromJson(Map<String, dynamic> j) {
    final scope = j['scope'] as Map<String, dynamic>;
    return AiAlarmConfig(
      j,
      DetectionZone.fromTable(
        scope['area'] as String,
        scope['cols'] as int,
        scope['rows'] as int,
      ),
    );
  }

  Map<String, dynamic> toJson() {
    final out = Map<String, dynamic>.of(raw);
    final scope = Map<String, dynamic>.of(out['scope'] as Map<String, dynamic>);
    scope['area'] = zone.toTable();
    scope['cols'] = zone.cols;
    scope['rows'] = zone.rows;
    out['scope'] = scope;
    return out;
  }
}
