import 'package:flutter/foundation.dart';

/// What the live view is currently doing, as far as the rest of the app and
/// the debug API are concerned.
enum LivePhase {
  /// Opening the stream for the first time; no frame has arrived yet.
  connecting,

  /// Frames are arriving and the picture on screen is current.
  live,

  /// The stream died or stalled and is being re-opened, with backoff.
  reconnecting,

  /// Deliberately stopped, because the window is hidden in the tray. The
  /// camera's RTSP session is handed back while nobody can see it.
  released,

  /// Cannot stream at all right now, e.g. no camera address is known.
  failed,
}

/// Snapshot of the live view's health, published for the tray and debug API.
@immutable
class LiveStatus {
  const LiveStatus({
    this.phase = LivePhase.connecting,
    this.attempt = 0,
    this.reason,
    this.host,
    this.useMain = false,
    this.lastProgress,
  });

  final LivePhase phase;

  /// Consecutive failed re-open attempts; back to 0 once the picture returns.
  final int attempt;

  /// Why the view last had to re-open, in plain words.
  final String? reason;

  /// Address the current stream was opened against.
  final String? host;

  final bool useMain;

  /// When the stream last made progress (a frame was presented).
  final DateTime? lastProgress;

  Map<String, dynamic> toJson() => {
    'phase': phase.name,
    'attempt': attempt,
    if (reason != null) 'reason': reason,
    if (host != null) 'host': host,
    'stream': useMain ? 'main' : 'sub',
    if (lastProgress != null)
      'last_progress_age_ms': DateTime.now()
          .difference(lastProgress!)
          .inMilliseconds,
  };
}

/// Two-way link between the app shell (window, tray, ring events) and the
/// pushed live view.
///
/// The app has no dependency-injection framework and the live view is a pushed
/// route, so a plain holder of notifiers passed in by constructor is the whole
/// mechanism: the shell writes [windowVisible], [reopenRequests] and
/// [headline], the view writes [status].
class LiveViewLink {
  /// False while the window is hidden to the tray or minimised. The view then
  /// stops the player: the doorbell only allows a few concurrent sessions, and
  /// streaming 4 Mbit to a hidden window spends one of them for nothing.
  final ValueNotifier<bool> windowVisible = ValueNotifier<bool>(true);

  /// Bumped whenever something wants the stream re-opened even though the
  /// route is already on screen (a new ring, the tray, the debug API).
  final ValueNotifier<int> reopenRequests = ValueNotifier<int>(0);

  /// Banner text for why the view is up, e.g. "Doorbell at the door".
  final ValueNotifier<String?> headline = ValueNotifier<String?>(null);

  /// Published by the live view.
  final ValueNotifier<LiveStatus> status = ValueNotifier<LiveStatus>(
    const LiveStatus(),
  );

  void requestReopen() => reopenRequests.value++;

  void dispose() {
    windowVisible.dispose();
    reopenRequests.dispose();
    headline.dispose();
    status.dispose();
  }
}
