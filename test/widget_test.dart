import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:reolink_doorbell/src/reolink/detection_zone.dart';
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
}
