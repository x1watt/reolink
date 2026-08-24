import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:reolink_doorbell/src/reolink/detection_zone.dart';
import 'package:reolink_doorbell/src/xprs/xprs_wire.dart';
import 'package:reolink_doorbell/src/reolink/reolink_api.dart';
import 'package:reolink_doorbell/src/reolink/ulaw.dart';

void main() {
  group('Ulaw', () {
    test('silence encodes to the µ-law zero code', () {
      expect(Ulaw.encodeSample(0), 0xFF);
    });

    test('sign is preserved', () {
      expect(Ulaw.encodeSample(8000) & 0x80, isNot(0));
      expect(Ulaw.encodeSample(-8000) & 0x80, 0);
    });

    test('round trip stays within one µ-law quantisation step', () {
      for (final sample in [0, 100, -100, 5000, -5000, 32000, -32000]) {
        final decoded = Ulaw.decode(
          Uint8List.fromList([Ulaw.encodeSample(sample)]),
        ).first;
        // µ-law is logarithmic: error grows with amplitude, up to ~8%.
        final tolerance = (sample.abs() * 0.08).clamp(64, 4096);
        expect(
          (decoded - sample).abs(),
          lessThanOrEqualTo(tolerance),
          reason: 'sample $sample decoded to $decoded',
        );
      }
    });

    test('encodePcm16 produces one byte per sample', () {
      final pcm = Uint8List(320); // 160 samples of silence
      expect(Ulaw.encodePcm16(pcm).length, 160);
    });
  });

  group('EventSnapshot', () {
    test('reads the visitor flag that signals a button press', () {
      final snap = EventSnapshot.fromJson({
        'visitor': {'alarm_state': 1, 'support': 1},
        'md': {'alarm_state': 0, 'support': 1},
        'ai': {
          'people': {'alarm_state': 1, 'support': 1},
          'face': {'alarm_state': 0, 'support': 0},
        },
      });
      expect(snap.visitor.active, isTrue);
      expect(snap.visitor.supported, isTrue);
      expect(snap.motion.active, isFalse);
      expect(snap.aiFor('people').active, isTrue);
      expect(snap.aiFor('face').supported, isFalse);
      expect(snap.aiFor('nonexistent').supported, isFalse);
    });
  });

  group('DetectionZone', () {
    test('round trips the camera table format', () {
      final table = List.generate(
        80 * 60,
        (i) => i % 3 == 0 ? '1' : '0',
      ).join();
      final zone = DetectionZone.fromTable(table, 80, 60);
      expect(zone.toTable(), table);
      expect(zone.watchedCount, table.split('').where((c) => c == '1').length);
    });

    test('indexes row-major, matching the camera', () {
      final zone = DetectionZone.filled(4, 3, value: false);
      zone.set(2, 1, true); // row 1, column 2 -> index 6
      expect(zone.toTable(), '000000100000');
      expect(zone.at(2, 1), isTrue);
      expect(zone.at(1, 2), isFalse);
    });

    test('brush stays inside the grid', () {
      final zone = DetectionZone.filled(10, 10, value: false);
      zone.brush(0, 0, 3, true);
      expect(zone.at(0, 0), isTrue);
      expect(zone.watchedCount, greaterThan(1));
      expect(zone.toTable().length, 100);
    });

    test('normalized rect maps to the right cells', () {
      final zone = DetectionZone.filled(80, 60, value: false);
      zone.setNormalizedRect(0.5, 0, 1.0, 0.5, true);
      expect(zone.at(79, 0), isTrue);
      expect(zone.at(0, 0), isFalse);
      expect(zone.at(79, 59), isFalse);
    });

    test('resample keeps the shape on a different grid', () {
      final zone = DetectionZone.filled(80, 60, value: false);
      zone.setNormalizedRect(0, 0, 0.5, 1.0, true);
      final small = zone.resampleTo(40, 30);
      expect(small.at(0, 0), isTrue);
      expect(small.at(39, 0), isFalse);
      expect(small.length, 40 * 30);
    });

    test('MdAlarmConfig drops newSens, which SetMdAlarm rejects', () {
      final config = MdAlarmConfig.fromJson({
        'channel': 0,
        'useNewSens': 1,
        'sens': [
          {'id': 0, 'sensitivity': 10},
        ],
        'newSens': {
          'sens': [
            {'id': 0, 'sensitivity': 10},
          ],
          'sensDef': 10,
        },
        'scope': {'cols': 4, 'rows': 2, 'table': '11110000'},
      });
      expect(config.zone.at(0, 0), isTrue);
      expect(config.zone.at(0, 1), isFalse);
      expect(config.sensitivity, 10);

      config.zone.fill(false);
      final json = config.toJson();
      expect(
        json.containsKey('newSens'),
        isFalse,
        reason: 'the camera answers param error (-4) when newSens is echoed',
      );
      expect(json['scope']['table'], '00000000');
      expect(json['scope']['cols'], 4);
      expect(json['sens'], isNotNull);
    });

    test('AiAlarmConfig carries the dwell filter', () {
      final config = AiAlarmConfig.fromJson({
        'ai_type': 'people',
        'channel': 0,
        'sensitivity': 60,
        'stay_time': 0,
        'scope': {'cols': 2, 'rows': 2, 'area': '1100'},
      });
      expect(config.stayTime, 0);
      config.stayTime = 5;
      config.zone.fill(true);
      final json = config.toJson();
      expect(json['stay_time'], 5);
      expect(json['scope']['area'], '1111');
    });
  });

  group('XprsWire', () {
    test('t: is first and m: is last', () {
      final wire = XprsWire.build(from: 'X4DOOR', message: 'hi there');
      expect(wire.startsWith('t:message '), isTrue);
      final mIndex = wire.indexOf(' m:');
      expect(mIndex, greaterThan(0));
      // Nothing structural after m:.
      expect(wire.substring(mIndex + 3), 'hi there');
    });

    test('includes f:, ts: and scope:local by default', () {
      final wire = XprsWire.build(
        from: 'X4DOOR',
        message: 'x',
        at: DateTime.utc(2026, 8, 24, 15, 40, 12),
      );
      expect(wire.contains(' f:X4DOOR '), isTrue);
      expect(wire.contains(' ts:2026-08-24_15:40:12 '), isTrue);
      expect(wire.contains(' scope:local '), isTrue);
    });

    test('scope:local can be omitted', () {
      final wire = XprsWire.build(
        from: 'X4DOOR',
        message: 'x',
        scopeLocal: false,
      );
      expect(wire.contains('scope:local'), isFalse);
    });

    test('timestamp is UTC in the exact station format', () {
      final ts = XprsWire.timestamp(DateTime.utc(2026, 1, 2, 3, 4, 5));
      expect(ts, '2026-01-02_03:04:05');
    });

    test('local time is converted to UTC', () {
      final local = DateTime.utc(2026, 8, 24, 12, 0, 0).toLocal();
      final wire = XprsWire.build(from: 'X4DOOR', message: 'x', at: local);
      expect(wire.contains(' ts:2026-08-24_12:00:00 '), isTrue);
    });

    test('control characters in the body become spaces', () {
      final wire = XprsWire.build(from: 'X4DOOR', message: 'a\nb\tc\u0000d');
      expect(wire.endsWith('m:a b c d'), isTrue);
      expect(wire.contains('\n'), isFalse);
    });

    test('spaces are stripped from the callsign so it stays one token', () {
      final wire = XprsWire.build(from: 'X4 DOOR', message: 'x');
      expect(wire.contains(' f:X4DOOR '), isTrue);
    });

    test('a d: recipient is placed before ts:', () {
      final wire = XprsWire.build(from: 'X4DOOR', message: 'hi', to: 'X3R8XX');
      expect(wire.contains(' d:X3R8XX '), isTrue);
      expect(wire.indexOf(' d:'), lessThan(wire.indexOf(' ts:')));
    });

    test('an over-long body is truncated so the wire fits 250 bytes', () {
      final wire = XprsWire.build(from: 'X4DOOR', message: 'A' * 500);
      expect(wire.length, lessThanOrEqualTo(XprsWire.maxBytes));
      // Structure survives: m: is still the last field.
      final mIndex = wire.indexOf(' m:');
      expect(mIndex, greaterThan(0));
      expect(wire.substring(mIndex + 3), matches(RegExp(r'^A+$')));
    });

    test('multi-byte characters are not split by truncation', () {
      // 'é' is two UTF-8 bytes; a run of them must never be cut mid-rune.
      final wire = XprsWire.build(from: 'X4DOOR', message: 'é' * 300);
      final bytes = wire.runes.fold<int>(0, (n, r) {
        return n +
            (r <= 0x7f
                ? 1
                : r <= 0x7ff
                ? 2
                : r <= 0xffff
                ? 3
                : 4);
      });
      expect(bytes, lessThanOrEqualTo(XprsWire.maxBytes));
      // Decoding back is lossless — no half-rune at the end.
      expect(() => wire.runes.toList(), returnsNormally);
    });
  });
}
