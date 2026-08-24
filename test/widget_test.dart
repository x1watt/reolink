import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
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
}
