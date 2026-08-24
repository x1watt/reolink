/// Everything needed to reach one doorbell on the LAN.
///
/// Pure Dart on purpose: the command line tools under `tool/` reuse it without
/// pulling in Flutter. Loading and saving lives in [CredentialStore].
class DeviceConfig {
  const DeviceConfig({
    required this.host,
    required this.username,
    required this.password,
    this.httpPort = 80,
    this.rtspPort = 554,
    this.onvifPort = 8000,
    this.mediaPort = 9000,
    this.mac,
    this.serial,
    this.name,
  });

  final String host;
  final String username;
  final String password;
  final int httpPort;
  final int rtspPort;
  final int onvifPort;
  final int mediaPort;

  /// Identity used to recognise the same doorbell after a DHCP change.
  final String? mac;
  final String? serial;
  final String? name;

  String get apiBase => 'http://$host:$httpPort/cgi-bin/api.cgi';

  String rtspUrl({bool main = false}) =>
      'rtsp://${Uri.encodeComponent(username)}:${Uri.encodeComponent(password)}'
      '@$host:$rtspPort/Preview_01_${main ? 'main' : 'sub'}';

  DeviceConfig copyWith({
    String? host,
    String? username,
    String? password,
    int? httpPort,
    int? rtspPort,
    int? onvifPort,
    int? mediaPort,
    String? mac,
    String? serial,
    String? name,
  }) {
    return DeviceConfig(
      host: host ?? this.host,
      username: username ?? this.username,
      password: password ?? this.password,
      httpPort: httpPort ?? this.httpPort,
      rtspPort: rtspPort ?? this.rtspPort,
      onvifPort: onvifPort ?? this.onvifPort,
      mediaPort: mediaPort ?? this.mediaPort,
      mac: mac ?? this.mac,
      serial: serial ?? this.serial,
      name: name ?? this.name,
    );
  }

  Map<String, dynamic> toJson() => {
    'host': host,
    'username': username,
    'password': password,
    'port': httpPort,
    'rtsp_port': rtspPort,
    'onvif_port': onvifPort,
    'media_port': mediaPort,
    if (mac != null) 'mac': mac,
    if (serial != null) 'serial': serial,
    if (name != null) 'hostname': name,
  };

  static DeviceConfig fromJson(Map<String, dynamic> j) {
    int intOr(String key, int fallback) {
      final v = j[key];
      if (v is int) return v;
      if (v is String) return int.tryParse(v) ?? fallback;
      return fallback;
    }

    return DeviceConfig(
      host: j['host'] as String,
      username: (j['username'] ?? 'admin') as String,
      password: (j['password'] ?? '') as String,
      httpPort: intOr('port', 80),
      rtspPort: intOr('rtsp_port', 554),
      onvifPort: intOr('onvif_port', 8000),
      mediaPort: intOr('media_port', 9000),
      mac: j['mac'] as String?,
      serial: j['serial'] as String?,
      name: (j['hostname'] ?? j['name']) as String?,
    );
  }
}
