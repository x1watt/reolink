import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../config/device_config.dart';
import 'reolink_api.dart';

/// One candidate found during a sweep.
class DiscoveredDevice {
  const DiscoveredDevice({required this.host, this.mac, this.info});

  final String host;
  final String? mac;
  final DeviceInfo? info;

  @override
  String toString() =>
      'DiscoveredDevice($host, mac=$mac, model=${info?.model}, name=${info?.name})';
}

/// Finds the doorbell again after DHCP moves it.
///
/// WS-Discovery is deliberately not used: the D340W never answers a UDP 3702
/// multicast probe, even with ONVIF enabled. The reliable signal is that an
/// unauthenticated `GetDevInfo` on a Reolink device answers with
/// `rspCode -6 / "please login first"`, so the sweep looks for that and then
/// confirms identity by logging in and matching serial or MAC.
class DoorbellDiscovery {
  DoorbellDiscovery({
    this.probePorts = const [9000, 80],
    this.sweepConcurrency = 48,
    this.connectTimeout = const Duration(milliseconds: 700),
  });

  /// Ports that a Reolink device keeps open. 9000 stays open even when the
  /// user has disabled HTTP, RTSP and ONVIF, so it is the better first probe.
  final List<int> probePorts;
  final int sweepConcurrency;
  final Duration connectTimeout;

  /// Confirms [config] still points at the right doorbell.
  ///
  /// Returns the config with a refreshed identity, or null if nothing
  /// Reolink-shaped answered on that address.
  Future<DeviceConfig?> verify(DeviceConfig config) async {
    final api = ReolinkApi(config);
    try {
      final info = await api.getDeviceInfo();
      if (!_identityMatches(config, info, null)) return null;
      final mac = await api.getMac();
      if (config.mac != null && mac != null && !_sameMac(config.mac!, mac)) {
        return null;
      }
      return config.copyWith(
        serial: info.serial,
        name: info.name.isEmpty ? config.name : info.name,
        mac: mac ?? config.mac,
      );
    } catch (_) {
      return null;
    } finally {
      api.dispose();
    }
  }

  /// Full search: try the last known address, then sweep every local /24.
  ///
  /// [onProgress] receives a 0..1 fraction while the sweep runs.
  Future<DeviceConfig?> locate(
    DeviceConfig config, {
    void Function(double progress)? onProgress,
    void Function(String message)? onLog,
  }) async {
    onLog?.call('Trying last known address ${config.host}');
    final direct = await verify(config);
    if (direct != null) {
      onLog?.call('Doorbell still at ${direct.host}');
      return direct;
    }

    final subnets = await localSubnets();
    if (subnets.isEmpty) {
      onLog?.call('No usable IPv4 interface found');
      return null;
    }
    for (final prefix in subnets) {
      onLog?.call('Sweeping $prefix.0/24');
      final found = await _sweep(
        prefix,
        config,
        onProgress: onProgress,
        onLog: onLog,
      );
      if (found != null) return found;
    }
    onLog?.call('Doorbell not found on any local subnet');
    return null;
  }

  Future<DeviceConfig?> _sweep(
    String prefix,
    DeviceConfig config, {
    void Function(double progress)? onProgress,
    void Function(String message)? onLog,
  }) async {
    final addresses = [for (var i = 1; i <= 254; i++) '$prefix.$i'];
    final hits = <String>[];
    var done = 0;

    Future<void> worker(Iterable<String> slice) async {
      for (final host in slice) {
        if (await _looksLikeReolink(host)) hits.add(host);
        done++;
        onProgress?.call(done / addresses.length);
      }
    }

    final slices = List.generate(sweepConcurrency, (i) => <String>[]);
    for (var i = 0; i < addresses.length; i++) {
      slices[i % sweepConcurrency].add(addresses[i]);
    }
    await Future.wait(slices.map(worker));

    for (final host in hits) {
      onLog?.call('Reolink-shaped device at $host, checking identity');
      final candidate = await verify(config.copyWith(host: host));
      if (candidate != null) {
        onLog?.call('Doorbell found at $host');
        return candidate;
      }
    }
    return null;
  }

  /// Port probe, then the unauthenticated `GetDevInfo` fingerprint.
  Future<bool> _looksLikeReolink(String host) async {
    var portOpen = false;
    for (final port in probePorts) {
      try {
        final socket = await Socket.connect(
          host,
          port,
          timeout: connectTimeout,
        );
        socket.destroy();
        portOpen = true;
        break;
      } catch (_) {
        // Closed or filtered; try the next port.
      }
    }
    if (!portOpen) return false;
    return _hasReolinkApi(host);
  }

  Future<bool> _hasReolinkApi(String host) async {
    final client = HttpClient()..connectionTimeout = connectTimeout;
    try {
      final req = await client.postUrl(
        Uri.parse('http://$host/cgi-bin/api.cgi?cmd=GetDevInfo'),
      );
      req.headers.contentType = ContentType.json;
      req.write(
        jsonEncode([
          {'cmd': 'GetDevInfo', 'action': 0, 'param': {}},
        ]),
      );
      final res = await req.close().timeout(const Duration(seconds: 4));
      final body = await res.transform(utf8.decoder).join();
      final decoded = jsonDecode(body);
      if (decoded is! List || decoded.isEmpty) return false;
      final entry = decoded.first as Map<String, dynamic>;
      if (entry['cmd'] != 'GetDevInfo') return false;
      // Either it answers "please login first" (-6) or, if some firmware ever
      // allows it unauthenticated, a real DevInfo payload.
      final err = entry['error'] as Map<String, dynamic>?;
      if (err != null && err['rspCode'] == -6) return true;
      return entry['value']?['DevInfo'] != null;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  bool _identityMatches(DeviceConfig config, DeviceInfo info, String? mac) {
    if (config.serial != null && config.serial!.isNotEmpty) {
      return config.serial == info.serial;
    }
    // First run: no stored serial yet, so accept any Reolink doorbell.
    return info.isDoorbell || info.model.toLowerCase().contains('reolink');
  }

  bool _sameMac(String a, String b) =>
      a.toLowerCase().replaceAll('-', ':') ==
      b.toLowerCase().replaceAll('-', ':');

  /// The `a.b.c` prefix of every private IPv4 /24 this host sits on.
  Future<List<String>> localSubnets() async {
    final interfaces = await NetworkInterface.list(
      includeLoopback: false,
      type: InternetAddressType.IPv4,
    );
    final prefixes = <String>{};
    for (final iface in interfaces) {
      // Docker and other virtual bridges would waste a full sweep.
      if (iface.name.startsWith('docker') ||
          iface.name.startsWith('br-') ||
          iface.name.startsWith('veth') ||
          iface.name.startsWith('virbr')) {
        continue;
      }
      for (final addr in iface.addresses) {
        final parts = addr.address.split('.');
        if (parts.length != 4) continue;
        prefixes.add(parts.take(3).join('.'));
      }
    }
    return prefixes.toList();
  }
}
