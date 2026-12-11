import 'dart:math' as math;

import 'live_view_link.dart';

/// When to give the live stream a kick, and how hard.
///
/// Pure functions, deliberately free of Flutter and media_kit so the recovery
/// rules can be unit-tested without libmpv, a texture or a navigator.
class LiveRecoveryPolicy {
  LiveRecoveryPolicy._();

  /// Never longer than this between attempts: a doorbell that comes back after
  /// a router reboot should be on screen in seconds, not minutes.
  static const Duration maxBackoff = Duration(seconds: 15);

  /// Delay before re-open number [attempt] (1-based).
  ///
  /// 1s, 2s, 4s, 8s, 15s, 15s, ... It never stops: giving up is what used to
  /// force an app restart. The cap also bounds the load on the camera, whose
  /// session pool is small: one re-open per 15s at worst.
  static Duration backoff(int attempt) {
    if (attempt <= 0) return Duration.zero;
    final ms = 500 << math.min(attempt, 5);
    return Duration(milliseconds: math.min(ms, maxBackoff.inMilliseconds));
  }

  /// How long the picture may stand still before the stream counts as dead.
  ///
  /// A 2560x1920 main stream over WiFi legitimately takes a few seconds to
  /// produce its first frame, so opening gets a longer rope than a stream that
  /// was already running. Buffering with no progress is already a confirmed
  /// underrun, so it gets the shortest.
  static Duration stallDeadline({
    required LivePhase phase,
    required bool buffering,
  }) {
    if (phase == LivePhase.connecting || phase == LivePhase.reconnecting) {
      return const Duration(seconds: 12);
    }
    if (buffering) return const Duration(seconds: 4);
    return const Duration(seconds: 5);
  }

  /// After a few failures on the main stream, drop to the substream: the
  /// device notes recommend the substream for the instant popup, and 640x480
  /// is far likelier to survive a weak WiFi link than 4 Mbit of 2560x1920.
  static bool shouldFallbackToSub(int attempt, bool useMain) =>
      useMain && attempt >= 3;

  /// Last resort: throw the libmpv instance away and build a new one. Reserved
  /// for the case nothing else escapes, a stop/open wedged inside media_kit's
  /// own lock.
  static bool shouldRebuildPlayer(int attempt) =>
      attempt >= 6 && attempt % 6 == 0;

  static final List<RegExp> _failurePatterns = [
    RegExp(r'connection (refused|reset|timed out)', caseSensitive: false),
    RegExp(r'timed out', caseSensitive: false),
    RegExp(r'could not (connect|open)', caseSensitive: false),
    RegExp(r'failed to (open|recognize|connect)', caseSensitive: false),
    RegExp(r'unable to (open|connect)', caseSensitive: false),
    RegExp(
      r'(no route to host|network is unreachable|host is down)',
      caseSensitive: false,
    ),
    RegExp(r'broken pipe', caseSensitive: false),
    RegExp(r'end of file', caseSensitive: false),
    RegExp(r'\bEOF\b'),
    RegExp(
      r'method (DESCRIBE|SETUP|PLAY|OPTIONS) failed',
      caseSensitive: false,
    ),
    RegExp(r'401 unauthorized', caseSensitive: false),
    RegExp(r'invalid data found', caseSensitive: false),
  ];

  /// Whether an mpv log line means the session is gone.
  ///
  /// media_kit's own `stream.error` only forwards log lines whose prefix is one
  /// of a short list and whose text starts with `tcp:`, which real RTSP demuxer
  /// failures (prefix `ffmpeg/demuxer`) never match, so the raw log is the
  /// dependable source and this is its filter.
  ///
  /// Only `error` and `fatal` count. The doorbell's RTSP server is chatty at
  /// warn level during a perfectly good session ("rtsp: CSeq 6 expected, 0
  /// received"), and treating that as a dead stream re-opened a stream that
  /// was already playing. Anything a warning really does break shows up as a
  /// standing picture a second later, which the heartbeat catches.
  static bool isFailureLog({required String level, required String text}) {
    final l = level.toLowerCase();
    if (l != 'error' && l != 'fatal') return false;
    return _failurePatterns.any((p) => p.hasMatch(text));
  }
}
