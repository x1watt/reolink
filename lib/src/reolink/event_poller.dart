import 'dart:async';
import 'dart:math' as math;

import 'reolink_api.dart';

enum DoorbellTrigger { visitor, motion, person, vehicle, animal }

extension DoorbellTriggerLabel on DoorbellTrigger {
  String get label => switch (this) {
    DoorbellTrigger.visitor => 'Doorbell',
    DoorbellTrigger.motion => 'Motion',
    DoorbellTrigger.person => 'Person',
    DoorbellTrigger.vehicle => 'Vehicle',
    DoorbellTrigger.animal => 'Animal',
  };

  /// Key inside the `ai` object of `GetEvents`, or null for non-AI detectors.
  String? get aiKey => switch (this) {
    DoorbellTrigger.person => 'people',
    DoorbellTrigger.vehicle => 'vehicle',
    DoorbellTrigger.animal => 'dog_cat',
    _ => null,
  };
}

class DoorbellEvent {
  DoorbellEvent(this.trigger, this.at);

  final DoorbellTrigger trigger;
  final DateTime at;
}

enum PollerStatus { stopped, searching, connected, error }

class PollerState {
  const PollerState(this.status, {this.message, this.lastPoll});

  final PollerStatus status;
  final String? message;
  final DateTime? lastPoll;
}

/// Polls `GetEvents` and emits an event on every rising edge.
///
/// Rising-edge only: `visitor.alarm_state` stays 1 for roughly fifteen seconds
/// after a press, so level-triggering would fire repeatedly for one ring.
class EventPoller {
  EventPoller({
    required this.api,
    this.interval = const Duration(milliseconds: 400),
    this.reconnectDelay = const Duration(seconds: 5),
  });

  ReolinkApi api;
  final Duration interval;
  final Duration reconnectDelay;

  final _events = StreamController<DoorbellEvent>.broadcast();
  final _states = StreamController<PollerState>.broadcast();
  final _snapshots = StreamController<EventSnapshot>.broadcast();

  Stream<DoorbellEvent> get events => _events.stream;
  Stream<PollerState> get states => _states.stream;

  /// Every reading, for a live status display.
  Stream<EventSnapshot> get snapshots => _snapshots.stream;

  Timer? _timer;
  bool _running = false;
  bool _inFlight = false;
  final Map<DoorbellTrigger, bool> _previous = {};
  int _consecutiveErrors = 0;
  int _skipTicks = 0;
  bool _recovering = false;

  /// Called when polling keeps failing, so the app can re-run discovery.
  Future<void> Function()? onLost;

  bool get isRunning => _running;

  void start() {
    if (_running) return;
    _running = true;
    _previous.clear();
    _consecutiveErrors = 0;
    _skipTicks = 0;
    _states.add(
      const PollerState(
        PollerStatus.searching,
        message: 'Connecting to doorbell',
      ),
    );
    _timer = Timer.periodic(interval, (_) => _tick());
    _tick();
  }

  void stop() {
    _running = false;
    _timer?.cancel();
    _timer = null;
    _states.add(const PollerState(PollerStatus.stopped));
  }

  Future<void> dispose() async {
    stop();
    await _events.close();
    await _states.close();
    await _snapshots.close();
  }

  Future<void> _tick() async {
    if (!_running || _inFlight) return;
    // Back off while the camera is unhappy. At 400 ms a tick, polling a camera
    // whose session pool is full would hit it 2.5 times a second and keep it
    // full, including for the live view.
    if (_skipTicks > 0) {
      _skipTicks--;
      return;
    }
    _inFlight = true;
    try {
      final snap = await api.getEvents();
      _consecutiveErrors = 0;
      _skipTicks = 0;
      _snapshots.add(snap);
      _states.add(
        PollerState(PollerStatus.connected, lastPoll: DateTime.now()),
      );
      _emitEdges(snap);
    } catch (e) {
      _consecutiveErrors++;
      // 0.8s, 1.6s, 3.2s, 6.4s, then every 10s.
      _skipTicks = math.min(1 << _consecutiveErrors, 25);
      _states.add(PollerState(PollerStatus.error, message: '$e'));
      // A handful of misses is normal on WiFi. Once the camera has really gone
      // (DHCP change, Wi-Fi drop, sleep/resume), re-discover — and keep trying
      // every few failures, not just once, so a first failed attempt does not
      // leave the app stuck forever. With the backoff above, five failures is
      // roughly twenty seconds of silence.
      final handler = onLost;
      if (handler != null &&
          !_recovering &&
          _consecutiveErrors >= 5 &&
          _consecutiveErrors % 5 == 0) {
        _recovering = true;
        _states.add(
          const PollerState(
            PollerStatus.searching,
            message: 'Lost the doorbell, searching the LAN',
          ),
        );
        try {
          await handler();
        } finally {
          _recovering = false;
        }
      }
    } finally {
      _inFlight = false;
    }
  }

  void _emitEdges(EventSnapshot snap) {
    final now = DateTime.now();
    for (final trigger in DoorbellTrigger.values) {
      final state = switch (trigger) {
        DoorbellTrigger.visitor => snap.visitor,
        DoorbellTrigger.motion => snap.motion,
        _ => snap.aiFor(trigger.aiKey!),
      };
      if (!state.supported) continue;
      final was = _previous[trigger];
      _previous[trigger] = state.active;
      // Skip the very first reading so a press already in progress at startup
      // does not fire a stale notification.
      if (was == null) continue;
      if (!was && state.active) _events.add(DoorbellEvent(trigger, now));
    }
  }
}
