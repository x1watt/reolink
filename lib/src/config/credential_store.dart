import 'dart:convert';
import 'dart:io';

import 'package:shared_preferences/shared_preferences.dart';

import 'device_config.dart';

/// Loads and persists [DeviceConfig] without ever touching the repo folder.
class CredentialStore {
  CredentialStore._(this._file);

  final File? _file;

  static const _prefsKey = 'reolink.device_config';

  static Future<CredentialStore> open() async {
    return CredentialStore._(_secretsFile());
  }

  static File? _secretsFile() {
    try {
      final override = Platform.environment['REOLINK_SECRETS'];
      if (override != null && override.isNotEmpty) return File(override);
      final home =
          Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'];
      if (home == null || home.isEmpty) return null;
      return File('$home/.secrets/reolink/credentials.json');
    } on UnsupportedError {
      return null; // Web / platforms without dart:io Platform support.
    }
  }

  /// Where credentials are read from, for display in the UI.
  String get sourceDescription =>
      _file != null ? _file.path : 'app preferences (encrypted at rest by OS)';

  Future<DeviceConfig?> load() async {
    final f = _file;
    if (f != null && await f.exists()) {
      final raw = await f.readAsString();
      if (raw.trim().isEmpty) return null;
      return DeviceConfig.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    }
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_prefsKey);
    if (raw == null) return null;
    return DeviceConfig.fromJson(jsonDecode(raw) as Map<String, dynamic>);
  }

  Future<void> save(DeviceConfig config) async {
    final encoded = const JsonEncoder.withIndent('  ').convert(config.toJson());
    final f = _file;
    if (f != null) {
      await f.parent.create(recursive: true);
      await f.writeAsString('$encoded\n');
      // Owner-only. Best effort: chmod is a no-op on platforms without it.
      try {
        await Process.run('chmod', ['700', f.parent.path]);
        await Process.run('chmod', ['600', f.path]);
      } catch (_) {}
      return;
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefsKey, encoded);
  }

  /// Remembers a new IP after discovery, leaving the rest of the file intact.
  Future<void> rememberHost(DeviceConfig config) => save(config);
}
