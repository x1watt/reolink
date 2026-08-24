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

  /// Why the most recent verify() failed, for diagnostics.
  String? lastError;

  /// Confirms [config] still points at the right doorbell.
  ///
  /// Returns the config with a refreshed identity, or null if nothing
  /// Reolink-shaped answered on that address.
  Future<DeviceConfig?> verify(DeviceConfig config) async {
    final api = ReolinkApi(config);
    try {
      final info = await api.getDeviceInfo();
      final mac = await api.getMac();
      if (!_identityMatches(config, info, mac)) return null;
      return config.copyWith(
        // Serial is stored for display only; it is NOT stable on this
        // doorbell (GetDevInfo reported two different serials for the same
        // MAC), so identity is anchored on the MAC instead.
        serial: info.serial,
        name: info.name.isEmpty ? config.name : info.name,
        mac: mac ?? config.mac,
      );
    } on ReolinkApiException catch (e) {
      // The doorbell caps concurrent logins. If the pool is momentarily full
      // the device is still there, so let the caller retry the same address
      // rather than conclude it is gone and sweep the whole subnet.
      if (e.maxSession) throw const _SessionBusy();
      lastError = 'api ${e.rspCode}: ${e.detail}';
      return null;
    } catch (e) {
      lastError = '$e';
      return null;
    } finally {
      // Always hand the session back. Leaking it here was exhausting the
      // camera's small login pool within a couple of discovery cycles, after
      // which every probe failed and the doorbell looked "not found".
      await api.logout();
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
    // The camera's login pool can be momentarily full. Retry the known address
    // a few times before deciding it has moved and sweeping the whole subnet —
    // a sweep would only take more sessions and make the exhaustion worse.
    for (var attempt = 0; attempt < 4; attempt++) {
      try {
        final direct = await verify(config);
        if (direct != null) {
          onLog?.call('Doorbell still at ${direct.host}');
          return direct;
        }
        break; // Reachable but not the doorbell: fall through to the sweep.
      } on _SessionBusy {
        onLog?.call('Doorbell busy (login pool full), retrying ${config.host}');
        await Future<void>.delayed(const Duration(seconds: 3));
      }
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
      try {
        final candidate = await verify(config.copyWith(host: host));
        if (candidate != null) {
          onLog?.call('Doorbell found at $host');
          return candidate;
        }
      } on _SessionBusy {
        // Answered the Reolink fingerprint but its login pool is full. It is
        // almost certainly the doorbell; adopt it and let the poller retry.
        onLog?.call('Doorbell at $host, login pool full — adopting it');
        return config.copyWith(host: host);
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

  /// Decides whether the device at this address is the doorbell we know.
  ///
  /// The MAC is the identity anchor: it is stable, whereas GetDevInfo's serial
  /// is not (the same physical doorbell has reported different serials across
  /// reboots on this firmware). If we have a stored MAC, it must match. With no
  /// stored MAC — first run — any Reolink doorbell is adopted.
  bool _identityMatches(DeviceConfig config, DeviceInfo info, String? mac) {
    final known = config.mac;
    if (known != null && known.isNotEmpty) {
      // Trust the MAC when we can read it; if the device would not give us one,
      // fall back to it still looking like our kind of device.
      if (mac != null && mac.isNotEmpty) return _sameMac(known, mac);
      return info.isDoorbell || info.model.toLowerCase().contains('reolink');
    }
    // First run: no stored MAC yet, so accept any Reolink doorbell.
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

/// Thrown by [DoorbellDiscovery.verify] when the camera answered but its
/// concurrent-login pool was full. Distinguishes "busy, try again" from
/// "reachable but not our doorbell".
class _SessionBusy implements Exception {
  const _SessionBusy();
}
