import 'package:flutter_test/flutter_test.dart';
import 'package:reolinkside/src/ui/live_recovery_policy.dart';
import 'package:reolinkside/src/ui/live_view_link.dart';

void main() {
  group('LiveRecoveryPolicy.backoff', () {
    test('rises and then holds at the cap', () {
      expect(LiveRecoveryPolicy.backoff(1), const Duration(seconds: 1));
      expect(LiveRecoveryPolicy.backoff(2), const Duration(seconds: 2));
      expect(LiveRecoveryPolicy.backoff(3), const Duration(seconds: 4));
      expect(LiveRecoveryPolicy.backoff(4), const Duration(seconds: 8));
      expect(LiveRecoveryPolicy.backoff(5), LiveRecoveryPolicy.maxBackoff);
    });

    test('never gives up, however long the camera has been gone', () {
      for (final attempt in [6, 20, 500, 100000]) {
        expect(
          LiveRecoveryPolicy.backoff(attempt),
          LiveRecoveryPolicy.maxBackoff,
          reason: 'attempt $attempt must still retry, not surrender',
        );
      }
    });

    test('is monotonic', () {
      var previous = Duration.zero;
      for (var attempt = 1; attempt <= 12; attempt++) {
        final delay = LiveRecoveryPolicy.backoff(attempt);
        expect(delay, greaterThanOrEqualTo(previous));
        previous = delay;
      }
    });
  });

  group('LiveRecoveryPolicy.stallDeadline', () {
    test('opening gets a longer rope than a running stream', () {
      final opening = LiveRecoveryPolicy.stallDeadline(
        phase: LivePhase.connecting,
        buffering: false,
      );
      final running = LiveRecoveryPolicy.stallDeadline(
        phase: LivePhase.live,
        buffering: false,
      );
      expect(opening, greaterThan(running));
    });

    test('a stream that buffers without progress is condemned soonest', () {
      expect(
        LiveRecoveryPolicy.stallDeadline(
          phase: LivePhase.live,
          buffering: true,
        ),
        lessThan(
          LiveRecoveryPolicy.stallDeadline(
            phase: LivePhase.live,
            buffering: false,
          ),
        ),
      );
    });
  });

  group('LiveRecoveryPolicy fallback and rebuild', () {
    test('main stream drops to the substream after three failures', () {
      expect(LiveRecoveryPolicy.shouldFallbackToSub(1, true), isFalse);
      expect(LiveRecoveryPolicy.shouldFallbackToSub(2, true), isFalse);
      expect(LiveRecoveryPolicy.shouldFallbackToSub(3, true), isTrue);
    });

    test('a substream session is never downgraded again', () {
      expect(LiveRecoveryPolicy.shouldFallbackToSub(9, false), isFalse);
    });

    test('rebuilding the player is a late last resort', () {
      expect(LiveRecoveryPolicy.shouldRebuildPlayer(3), isFalse);
      expect(LiveRecoveryPolicy.shouldRebuildPlayer(6), isTrue);
    });
  });

  group('LiveRecoveryPolicy.isFailureLog', () {
    test('catches the RTSP failures media_kit does not forward as errors', () {
      const lines = [
        'Could not connect to 192.168.178.142',
        'tcp: connection timed out',
        'Failed to recognize file format.',
        'End of file',
        'rtsp: method DESCRIBE failed: 503 Service Unavailable',
        'Invalid data found when processing input',
      ];
      for (final text in lines) {
        expect(
          LiveRecoveryPolicy.isFailureLog(level: 'error', text: text),
          isTrue,
          reason: text,
        );
      }
    });

    test('ignores the chatter a healthy doorbell session produces', () {
      // Real lines seen from the D340W while the picture was up. Treating
      // these as a dead stream re-opened a stream that was already playing.
      const benign = [
        'rtsp: CSeq 6 expected, 0 received.',
        'Using hardware decoding (vaapi).',
        'Audio/Video desynchronisation detected!',
        'rtsp: UDP timeout, retrying with TCP',
      ];
      for (final text in benign) {
        expect(
          LiveRecoveryPolicy.isFailureLog(level: 'warn', text: text),
          isFalse,
          reason: text,
        );
      }
      expect(
        LiveRecoveryPolicy.isFailureLog(
          level: 'error',
          text: 'rtsp: CSeq 6 expected, 0 received.',
        ),
        isFalse,
        reason: 'mentioning rtsp is not a failure by itself',
      );
    });

    test('ignores lower log levels and empty text', () {
      expect(
        LiveRecoveryPolicy.isFailureLog(
          level: 'info',
          text: 'Could not connect',
        ),
        isFalse,
      );
      expect(
        LiveRecoveryPolicy.isFailureLog(
          level: 'warn',
          text: 'Could not connect',
        ),
        isFalse,
      );
      expect(
        LiveRecoveryPolicy.isFailureLog(level: 'error', text: ''),
        isFalse,
      );
    });
  });

  group('LiveViewLink', () {
    test('reopen requests are monotonic so a listener always fires', () {
      final link = LiveViewLink();
      var seen = 0;
      link.reopenRequests.addListener(() => seen++);
      link.requestReopen();
      link.requestReopen();
      expect(seen, 2);
      expect(link.reopenRequests.value, 2);
      link.dispose();
    });

    test('starts visible, so a view opened in the foreground streams', () {
      final link = LiveViewLink();
      expect(link.windowVisible.value, isTrue);
      link.dispose();
    });

    test('status serialises what a soak test needs to assert on', () {
      final link = LiveViewLink();
      link.status.value = LiveStatus(
        phase: LivePhase.reconnecting,
        attempt: 4,
        reason: 'no picture for 7s',
        host: '192.168.178.142',
        useMain: false,
        lastProgress: DateTime.now().subtract(const Duration(seconds: 7)),
      );
      final json = link.status.value.toJson();
      expect(json['phase'], 'reconnecting');
      expect(json['attempt'], 4);
      expect(json['stream'], 'sub');
      expect(json['host'], '192.168.178.142');
      expect(json['last_progress_age_ms'], greaterThanOrEqualTo(6500));
      link.dispose();
    });
  });
}
