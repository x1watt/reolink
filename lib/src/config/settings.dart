import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../reolink/event_poller.dart';

/// What the app does the instant a trigger fires.
enum RingAction {
  /// Raise the live view immediately and fire a notification alongside it.
  popup,

  /// Fire the notification only; the stream opens when it is clicked.
  notifyOnly,
}

extension RingActionLabel on RingAction {
  String get label => switch (this) {
    RingAction.popup => 'Open live view immediately',
    RingAction.notifyOnly => 'Notify only, open on click',
  };
}

/// User preferences. Kept separate from [DeviceConfig] so nothing secret ever
/// reaches shared_preferences on desktop.
class Settings extends ChangeNotifier {
  Settings._(this._prefs, this._values);

  final SharedPreferences _prefs;
  Map<String, dynamic> _values;

  static const _key = 'reolink.settings';

  static Future<Settings> load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key);
    final values = raw == null
        ? <String, dynamic>{}
        : (jsonDecode(raw) as Map<String, dynamic>);
    return Settings._(prefs, values);
  }

  Future<void> _persist() async {
    await _prefs.setString(_key, jsonEncode(_values));
    notifyListeners();
  }

  T _get<T>(String key, T fallback) {
    final v = _values[key];
    return v is T ? v : fallback;
  }

  Future<void> _set(String key, Object? value) async {
    _values = {..._values, key: value};
    await _persist();
  }

  // ---- ring behaviour ----------------------------------------------------

  RingAction get ringAction => RingAction.values.firstWhere(
    (a) => a.name == _get<String>('ringAction', RingAction.popup.name),
    orElse: () => RingAction.popup,
  );
  Future<void> setRingAction(RingAction v) => _set('ringAction', v.name);

  /// Play a chime through the local speakers, so the ring is audible from
  /// another room.
  bool get playChime => _get<bool>('playChime', true);
  Future<void> setPlayChime(bool v) => _set('playChime', v);

  bool get saveSnapshot => _get<bool>('saveSnapshot', true);
  Future<void> setSaveSnapshot(bool v) => _set('saveSnapshot', v);

  bool get saveClip => _get<bool>('saveClip', true);
  Future<void> setSaveClip(bool v) => _set('saveClip', v);

  /// Seconds of video recorded after a trigger when [saveClip] is on.
  int get clipSeconds => _get<int>('clipSeconds', 20);
  Future<void> setClipSeconds(int v) => _set('clipSeconds', v);

  /// Seconds of footage kept before the event (from the rolling buffer) and
  /// after it, so a ring clip shows the approach as well as the moment. The
  /// two default to 5 + 5 = a 10-second clip centred on the press.
  int get clipPreSeconds => _get<int>('clipPreSeconds', 5);
  Future<void> setClipPreSeconds(int v) => _set('clipPreSeconds', v);

  int get clipPostSeconds => _get<int>('clipPostSeconds', 5);
  Future<void> setClipPostSeconds(int v) => _set('clipPostSeconds', v);

  /// Keep a continuous rolling recording of the substream so a ring clip can
  /// include the seconds *before* the press. Off by default: it holds an RTSP
  /// connection to the doorbell 24/7, which is extra load and contends with the
  /// live view. With it off, a ring still saves a clip — just from the press
  /// onward.
  bool get preBufferEnabled => _get<bool>('preBufferEnabled', false);
  Future<void> setPreBufferEnabled(bool v) => _set('preBufferEnabled', v);

  /// Empty means the default under the user's videos/pictures directory.
  String get captureDir => _get<String>('captureDir', '');
  Future<void> setCaptureDir(String v) => _set('captureDir', v);

  /// Main stream is 2560x1920; the substream opens faster and is enough for a
  /// door popup.
  bool get useMainStream => _get<bool>('useMainStream', true);
  Future<void> setUseMainStream(bool v) => _set('useMainStream', v);

  /// Whether the microphone starts live when the live view opens. Off by
  /// default so nobody at the door hears the room by accident.
  bool get talkOnOpen => _get<bool>('talkOnOpen', false);
  Future<void> setTalkOnOpen(bool v) => _set('talkOnOpen', v);

  // ---- face recognition -------------------------------------------------

  /// Detect and remember visitor faces on rings and person-detections, so
  /// repeat callers can be named. Everything runs on-device/offline.
  bool get faceRecognitionEnabled => _get<bool>('faceRecognitionEnabled', true);
  Future<void> setFaceRecognitionEnabled(bool v) =>
      _set('faceRecognitionEnabled', v);

  /// Cosine similarity (-1..1) at or above which a face counts as the same
  /// person. 0.6 = "very likely the same" (MobileFaceNet); raise it to be
  /// stricter (fewer false matches), lower it to be more forgiving. Enrolling
  /// several photos per person tightens matching more than any threshold tweak.
  double get faceMatchThreshold {
    final v = _values['faceMatchThreshold'];
    if (v is num) return v.toDouble();
    return 0.6;
  }

  Future<void> setFaceMatchThreshold(double v) =>
      _set('faceMatchThreshold', v);

  /// Where labeled face folders live. Empty means a `faces/` folder under the
  /// app documents directory (next to the captures).
  String get facesDir => _get<String>('facesDir', '');
  Future<void> setFacesDir(String v) => _set('facesDir', v);

  /// Which triggers capture a face for recognition: the button press, a
  /// detected person, and motion. Motion is included because the camera's own
  /// person-AI misses many real people that only trip motion — our on-device
  /// face detector is the real filter, so a motion frame with no face saves
  /// nothing. Vehicle/animal are left out (no human face expected).
  bool faceCaptureFor(DoorbellTrigger t) =>
      faceRecognitionEnabled &&
      (t == DoorbellTrigger.visitor ||
          t == DoorbellTrigger.person ||
          t == DoorbellTrigger.motion);

  // ---- which triggers notify --------------------------------------------

  // Motion defaults on because the camera-side detection zone keeps it to the
  // entrance; without a zone it would fire on every passer-by.
  static const _defaultTriggers = {
    DoorbellTrigger.visitor: true,
    DoorbellTrigger.person: true,
    DoorbellTrigger.motion: true,
    DoorbellTrigger.vehicle: false,
    DoorbellTrigger.animal: false,
  };

  bool triggerEnabled(DoorbellTrigger t) {
    final raw = _values['trigger.${t.name}'];
    if (raw is bool) return raw;
    return _defaultTriggers[t] ?? false;
  }

  Future<void> setTriggerEnabled(DoorbellTrigger t, bool v) =>
      _set('trigger.${t.name}', v);

  /// Suppress repeats of the same trigger inside this window. The camera holds
  /// `visitor` high for about fifteen seconds per press, and motion can retrigger
  /// immediately, so a short cooldown keeps one visit to one notification.
  Duration get cooldown => Duration(seconds: _get<int>('cooldownSeconds', 15));
  Future<void> setCooldownSeconds(int v) => _set('cooldownSeconds', v);

  // ---- mute -------------------------------------------------------------

  /// Default mute span when the user picks "mute" without a duration.
  static const Duration defaultMute = Duration(hours: 6);

  /// When set and in the future, alerts do not disturb: no OS notification, no
  /// chime, no window popup, no XPRS broadcast. Everything is still recorded
  /// (snapshot, clip, log, unread badge) so nothing is missed.
  DateTime? get muteUntil {
    final v = _values['muteUntil'];
    if (v is! String) return null;
    return DateTime.tryParse(v);
  }

  bool get isMuted {
    final until = muteUntil;
    return until != null && until.isAfter(DateTime.now());
  }

  /// Time left on the current mute, or null if not muted.
  Duration? get muteRemaining {
    final until = muteUntil;
    if (until == null) return null;
    final left = until.difference(DateTime.now());
    return left.isNegative ? null : left;
  }

  Future<void> muteFor(Duration d) =>
      _set('muteUntil', DateTime.now().add(d).toIso8601String());

  Future<void> unmute() => _set('muteUntil', null);

  // ---- XPRS LAN bridge --------------------------------------------------

  /// When on, a doorbell press is broadcast as an XPRS message on the LAN so
  /// every XPRS station on the subnet hears it. Off by default.
  bool get xprsEnabled => _get<bool>('xprsEnabled', false);
  Future<void> setXprsEnabled(bool v) => _set('xprsEnabled', v);

  /// The sender callsign. X4 is the XPRS prefix for "automated device operated
  /// by a controller", which is exactly what a doorbell bridge is.
  String get xprsCallsign => _get<String>('xprsCallsign', 'X4DOOR');
  Future<void> setXprsCallsign(String v) =>
      _set('xprsCallsign', v.trim().isEmpty ? 'X4DOOR' : v.trim());

  /// Include `scope:local`, keeping the message on the LAN (off LoRa/Reticulum)
  /// and in the chat page's Local room.
  bool get xprsScopeLocal => _get<bool>('xprsScopeLocal', true);
  Future<void> setXprsScopeLocal(bool v) => _set('xprsScopeLocal', v);

  /// Which triggers forward to XPRS. Only the button press for now, so motion
  /// and AI do not flood the chat; widening this is a one-line change.
  bool xprsForwards(DoorbellTrigger t) =>
      xprsEnabled && t == DoorbellTrigger.visitor;

  /// How often to ask the camera for events.
  Duration get pollInterval =>
      Duration(milliseconds: _get<int>('pollMillis', 400));
  Future<void> setPollMillis(int v) => _set('pollMillis', v);
}
