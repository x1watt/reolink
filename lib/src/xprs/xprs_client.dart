import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Broadcasts XPRS wire packets over the LAN so every station on the subnet
/// hears them.
///
/// Transport is XPRS's LAN bearer: a UDP datagram to port 4242
/// (`geogram_xprslan`, `XPRSLAN_PORT`), payload = the wire bytes verbatim, one
/// packet per datagram, no framing. Fire-and-forget: the bearer has no ack.
///
/// Delivery was confirmed against live hardware — a station's own beacon
/// reported `hears:<callsign>` after a broadcast, which the firmware only emits
/// once it has received and parsed the packet.
class XprsClient {
  XprsClient({this.port = 4242});

  /// `XPRSLAN_PORT` in the firmware.
  final int port;

  /// Broadcasts one wire packet.
  ///
  /// Sends to the global broadcast address and to every local interface's
  /// directed broadcast (e.g. 192.168.178.255), because some stacks and access
  /// points drop the all-ones form but forward the directed one. Returns true
  /// if at least one datagram left the host.
  Future<bool> broadcast(String wire) async {
    final payload = utf8.encode(wire);
    RawDatagramSocket? socket;
    try {
      socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      socket.broadcastEnabled = true;
      var sent = 0;
      final targets = <InternetAddress>{
        InternetAddress('255.255.255.255'),
        ...await _directedBroadcasts(),
      };
      for (final addr in targets) {
        try {
          final n = socket.send(payload, addr, port);
          if (n > 0) sent++;
        } catch (_) {
          // One unreachable target must not stop the others.
        }
      }
      return sent > 0;
    } catch (_) {
      return false;
    } finally {
      socket?.close();
    }
  }

  /// Optional single-station fallback: POST the wire to `/api/xprs/send`.
  /// Kept for a station that cannot be reached by broadcast; not used by
  /// default. Returns true on an `ok:true` response.
  Future<bool> sendHttp(String host, String wire) async {
    HttpClient? client;
    try {
      client = HttpClient()..connectionTimeout = const Duration(seconds: 4);
      final req = await client
          .postUrl(Uri.parse('http://$host/api/xprs/send'))
          .timeout(const Duration(seconds: 4));
      req.headers.contentType = ContentType('text', 'plain', charset: 'utf-8');
      req.add(utf8.encode(wire));
      final res = await req.close().timeout(const Duration(seconds: 5));
      final body = await res.transform(utf8.decoder).join();
      return body.contains('"ok":true');
    } catch (_) {
      return false;
    } finally {
      client?.close(force: true);
    }
  }

  /// The `x.y.z.255`-style directed broadcast for each private IPv4 interface,
  /// derived from the interface address assuming a /24 (the common home-LAN
  /// case, and the doorbell's own subnet).
  Future<List<InternetAddress>> _directedBroadcasts() async {
    final out = <InternetAddress>[];
    try {
      final interfaces = await NetworkInterface.list(
        includeLoopback: false,
        type: InternetAddressType.IPv4,
      );
      for (final iface in interfaces) {
        if (iface.name.startsWith('docker') ||
            iface.name.startsWith('br-') ||
            iface.name.startsWith('veth') ||
            iface.name.startsWith('virbr')) {
          continue;
        }
        for (final addr in iface.addresses) {
          final parts = addr.address.split('.');
          if (parts.length != 4) continue;
          out.add(InternetAddress('${parts[0]}.${parts[1]}.${parts[2]}.255'));
        }
      }
    } catch (_) {
      // Fall back to the global broadcast alone.
    }
    return out;
  }
}
