import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../config/device_config.dart';
import 'detection_zone.dart';

/// The camera rejected the call. [rspCode] -6 means "please login first",
/// which is also the fingerprint used to recognise a Reolink device.
class ReolinkApiException implements Exception {
  ReolinkApiException(this.command, this.rspCode, this.detail);

  final String command;
  final int rspCode;
  final String detail;

  bool get needsLogin => rspCode == -6;

  /// The camera's concurrent-login pool is full (`max session`). The device is
  /// there and answering — we simply could not get a token right now. This is
  /// emphatically not "wrong device".
  bool get maxSession => rspCode == -5;

  @override
  String toString() => 'ReolinkApiException($command, $rspCode: $detail)';
}

/// State of one detector as reported by `GetEvents`.
class DetectorState {
  const DetectorState({required this.supported, required this.active});

  final bool supported;
  final bool active;

  static const none = DetectorState(supported: false, active: false);

  static DetectorState fromJson(Map<String, dynamic>? j) {
    if (j == null) return none;
    return DetectorState(
      supported: (j['support'] ?? 0) == 1,
      active: (j['alarm_state'] ?? 0) == 1,
    );
  }
}

/// A full `GetEvents` reading: one request covers ring, motion and AI.
class EventSnapshot {
  const EventSnapshot({
    required this.visitor,
    required this.motion,
    required this.ai,
  });

  /// The doorbell button. This is the ring.
  final DetectorState visitor;
  final DetectorState motion;
  final Map<String, DetectorState> ai;

  DetectorState aiFor(String kind) => ai[kind] ?? DetectorState.none;

  static EventSnapshot fromJson(Map<String, dynamic> v) {
    final aiRaw = (v['ai'] as Map<String, dynamic>?) ?? const {};
    return EventSnapshot(
      visitor: DetectorState.fromJson(v['visitor'] as Map<String, dynamic>?),
      motion: DetectorState.fromJson(v['md'] as Map<String, dynamic>?),
      ai: {
        for (final e in aiRaw.entries)
          e.key: DetectorState.fromJson(e.value as Map<String, dynamic>?),
      },
    );
  }
}

class DeviceInfo {
  const DeviceInfo({
    required this.name,
    required this.model,
    required this.itemNo,
    required this.firmware,
    required this.serial,
    required this.type,
    required this.channels,
  });

  final String name;
  final String model;
  final String itemNo;
  final String firmware;
  final String serial;
  final String type;
  final int channels;

  bool get isDoorbell => type.toUpperCase() == 'BELL';

  static DeviceInfo fromJson(Map<String, dynamic> j) => DeviceInfo(
    name: (j['name'] ?? '') as String,
    model: (j['model'] ?? '') as String,
    itemNo: (j['itemNo'] ?? '') as String,
    firmware: (j['firmVer'] ?? '') as String,
    serial: (j['serial'] ?? '') as String,
    type: (j['type'] ?? '') as String,
    channels: (j['channelNum'] ?? 1) as int,
  );
}

/// Thin client over the Reolink `api.cgi` JSON interface.
///
/// Handles the login token and re-authenticates transparently when the camera
/// answers `rspCode -6`.
class ReolinkApi {
  ReolinkApi(this.config, {http.Client? client, this.channel = 0})
    : _client = client ?? http.Client();

  DeviceConfig config;
  final int channel;
  final http.Client _client;

  String? _token;
  DateTime? _tokenExpiry;
  Future<String>? _pendingLogin;

  static const _timeout = Duration(seconds: 8);

  void dispose() => _client.close();

  bool get isAuthenticated =>
      _token != null &&
      (_tokenExpiry == null || _tokenExpiry!.isAfter(DateTime.now()));

  /// Forces the next call to log in again. Used after the host changes.
  void invalidateToken() {
    _token = null;
    _tokenExpiry = null;
  }

  /// Releases the session on the camera.
  ///
  /// The doorbell allows only a handful of concurrent logins and answers
  /// `max session` (-5) once they are used up, locking out the Reolink app
  /// too until the leases expire. Every token we take must be given back.
  Future<void> logout() async {
    final token = _token;
    _token = null;
    _tokenExpiry = null;
    if (token == null) return;
    try {
      await _postRaw('cmd=Logout&token=$token', [
        {'cmd': 'Logout', 'action': 0, 'param': <String, dynamic>{}},
      ], timeout: const Duration(seconds: 4));
    } catch (_) {
      // Best effort. The lease expires on its own if this does not land.
    }
  }

  Future<String> _ensureToken() {
    if (isAuthenticated) return Future.value(_token!);
    return _pendingLogin ??= _login().whenComplete(() => _pendingLogin = null);
  }

  Future<String> _login() async {
    final body = [
      {
        'cmd': 'Login',
        'action': 0,
        'param': {
          'User': {
            'Version': '0',
            'userName': config.username,
            'password': config.password,
          },
        },
      },
    ];
    final res = await _postRaw('cmd=Login', body);
    final entry = res.first;
    final code = entry['code'] as int? ?? -1;
    if (code != 0) {
      final err = (entry['error'] as Map<String, dynamic>?) ?? const {};
      throw ReolinkApiException(
        'Login',
        (err['rspCode'] as int?) ?? code,
        (err['detail'] as String?) ?? 'login rejected',
      );
    }
    final token = entry['value']['Token'] as Map<String, dynamic>;
    _token = token['name'] as String;
    final lease = (token['leaseTime'] as int?) ?? 3600;
    // Renew a minute early so a poll never lands on an expired token.
    _tokenExpiry = DateTime.now().add(Duration(seconds: lease - 60));
    return _token!;
  }

  Future<List<Map<String, dynamic>>> _postRaw(
    String query,
    List<Map<String, dynamic>> body, {
    Duration? timeout,
  }) async {
    final uri = Uri.parse('${config.apiBase}?$query');
    final res = await _client
        .post(
          uri,
          headers: const {'Content-Type': 'application/json'},
          body: jsonEncode(body),
        )
        .timeout(timeout ?? _timeout);
    if (res.statusCode != 200) {
      throw ReolinkApiException(
        query,
        res.statusCode,
        'HTTP ${res.statusCode}',
      );
    }
    final decoded = jsonDecode(res.body);
    return (decoded as List).cast<Map<String, dynamic>>();
  }

  /// Runs one command, logging in first, retrying once if the token died and
  /// backing off briefly if the camera's login pool is momentarily full.
  Future<Map<String, dynamic>> call(
    String cmd, {
    Map<String, dynamic>? param,
    int action = 0,
    Duration? timeout,
  }) async {
    Future<Map<String, dynamic>> attempt() async {
      final token = await _ensureToken();
      final res = await _postRaw('cmd=$cmd&token=$token', [
        {
          'cmd': cmd,
          'action': action,
          'param': param ?? {'channel': channel},
        },
      ], timeout: timeout);
      final entry = res.first;
      if ((entry['code'] as int? ?? -1) != 0) {
        final err = (entry['error'] as Map<String, dynamic>?) ?? const {};
        throw ReolinkApiException(
          cmd,
          (err['rspCode'] as int?) ?? -1,
          (err['detail'] as String?) ?? 'command failed',
        );
      }
      return (entry['value'] as Map<String, dynamic>?) ?? const {};
    }

    for (var tries = 0; ; tries++) {
      try {
        return await attempt();
      } on ReolinkApiException catch (e) {
        if (e.needsLogin && tries == 0) {
          invalidateToken();
          continue;
        }
        // `max session`: the device is fine, its concurrent-login pool is
        // simply full for a moment (our own clip, talk-back and live sessions
        // compete for it). Hammering makes it worse, so wait it out briefly
        // instead of reporting the doorbell as lost.
        if (e.maxSession && tries < 2) {
          invalidateToken();
          await Future<void>.delayed(Duration(seconds: tries == 0 ? 1 : 3));
          continue;
        }
        rethrow;
      }
    }
  }

  Future<EventSnapshot> getEvents() async {
    final v = await call('GetEvents', timeout: const Duration(seconds: 5));
    return EventSnapshot.fromJson(v);
  }

  Future<DeviceInfo> getDeviceInfo() async {
    final v = await call('GetDevInfo', param: const {});
    return DeviceInfo.fromJson(v['DevInfo'] as Map<String, dynamic>);
  }

  Future<String?> getMac() async {
    final v = await call('GetLocalLink', param: const {});
    final link = v['LocalLink'] as Map<String, dynamic>?;
    return link?['mac'] as String?;
  }

  // ---- detection zones ---------------------------------------------------

  Future<MdAlarmConfig> getMotionZone() async {
    final v = await call('GetMdAlarm');
    return MdAlarmConfig.fromJson(v['MdAlarm'] as Map<String, dynamic>);
  }

  Future<void> setMotionZone(MdAlarmConfig config) async {
    await call('SetMdAlarm', param: {'MdAlarm': config.toJson()});
  }

  /// [aiType] is one of the keys reported under `ai` by `GetEvents`, e.g.
  /// `people`, `vehicle`, `dog_cat`.
  Future<AiAlarmConfig> getAiZone(String aiType) async {
    final v = await call(
      'GetAiAlarm',
      param: {'channel': channel, 'ai_type': aiType},
    );
    return AiAlarmConfig.fromJson(v['AiAlarm'] as Map<String, dynamic>);
  }

  Future<void> setAiZone(AiAlarmConfig config) async {
    await call('SetAiAlarm', param: {'AiAlarm': config.toJson()});
  }

  /// A JPEG straight from the sensor. Used for the notification thumbnail and
  /// for the saved capture, because it arrives long before RTSP has a keyframe.
  Future<Uint8List> snapshot() async {
    final token = await _ensureToken();
    final rs = DateTime.now().millisecondsSinceEpoch;
    final uri = Uri.parse(
      '${config.apiBase}?cmd=Snap&channel=$channel&rs=$rs&token=$token',
    );
    final res = await _client.get(uri).timeout(const Duration(seconds: 10));
    if (res.statusCode != 200) {
      throw ReolinkApiException(
        'Snap',
        res.statusCode,
        'HTTP ${res.statusCode}',
      );
    }
    final bytes = res.bodyBytes;
    if (bytes.length < 4 || bytes[0] != 0xFF || bytes[1] != 0xD8) {
      // The camera answers with JSON when the token has expired.
      invalidateToken();
      throw ReolinkApiException('Snap', -6, 'not a JPEG, token likely expired');
    }
    return bytes;
  }
}
