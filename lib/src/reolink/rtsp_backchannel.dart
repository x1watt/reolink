import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../config/device_config.dart';
import 'ulaw.dart';

/// Describes the send-only audio track the camera offers when DESCRIBE carries
/// `Require: www.onvif.org/ver20/backchannel`.
class BackchannelTrack {
  const BackchannelTrack({
    required this.control,
    required this.payloadType,
    required this.clockRate,
    required this.encoding,
  });

  final String control;
  final int payloadType;
  final int clockRate;
  final String encoding;
}

class RtspException implements Exception {
  RtspException(this.message);
  final String message;
  @override
  String toString() => 'RtspException: $message';
}

/// Minimal RTSP client that opens the ONVIF audio backchannel and streams
/// microphone audio to the doorbell speaker.
///
/// Only the backchannel track is set up. Video and incoming audio are left to
/// the media player, which runs its own RTSP session in parallel.
///
/// Everything is interleaved over the one TCP connection
/// (`Transport: RTP/AVP/TCP`), which avoids opening UDP ports and works
/// through any local firewall.
class RtspBackchannel {
  RtspBackchannel(this.config, {this.channel = 0});

  final DeviceConfig config;
  final int channel;

  Socket? _socket;
  StreamSubscription<Uint8List>? _socketSub;
  Timer? _keepAlive;

  int _cseq = 1;
  String? _session;
  String? _authHeader;
  String? _realm;
  String? _nonce;
  BackchannelTrack? _track;

  final _responses = StreamController<_RtspResponse>();
  late final StreamQueue<_RtspResponse> _replies = StreamQueue<_RtspResponse>(
    _responses.stream,
  );

  int _seq = Random().nextInt(0xFFFF);
  int _timestamp = Random().nextInt(0xFFFF);
  late final int _ssrc = Random().nextInt(0x7FFFFFFF);

  /// RTP interleaved channel for the data direction of the backchannel.
  static const _rtpChannel = 0;

  bool get isOpen => _socket != null && _track != null;
  BackchannelTrack? get track => _track;

  String get _baseUrl =>
      'rtsp://${config.host}:${config.rtspPort}/Preview_0${channel + 1}_sub';

  Future<void> open() async {
    if (_socket != null) throw RtspException('already open');
    final socket = await Socket.connect(
      config.host,
      config.rtspPort,
      timeout: const Duration(seconds: 6),
    );
    socket.setOption(SocketOption.tcpNoDelay, true);
    _socket = socket;
    _startReader(socket);

    try {
      await _request('OPTIONS', _baseUrl);

      final describe = await _request(
        'DESCRIBE',
        _baseUrl,
        headers: {
          'Accept': 'application/sdp',
          'Require': 'www.onvif.org/ver20/backchannel',
        },
      );
      final track = _parseBackchannelSdp(describe.body, _baseUrl);
      if (track == null) {
        throw RtspException(
          'camera offered no sendonly audio track; two-way audio unavailable',
        );
      }
      _track = track;

      final setup = await _request(
        'SETUP',
        track.control,
        headers: {
          'Transport':
              'RTP/AVP/TCP;unicast;interleaved=$_rtpChannel-${_rtpChannel + 1}',
          'Require': 'www.onvif.org/ver20/backchannel',
        },
      );
      _session = _sessionId(setup.headers['session']);

      await _request(
        'PLAY',
        _baseUrl,
        headers: {'Require': 'www.onvif.org/ver20/backchannel'},
      );

      _keepAlive = Timer.periodic(const Duration(seconds: 25), (_) async {
        try {
          await _request('OPTIONS', _baseUrl);
        } catch (_) {
          // The close path reports the failure; nothing useful to do here.
        }
      });
    } catch (_) {
      await close();
      rethrow;
    }
  }

  /// Sends one 20 ms frame: 160 samples of signed 16-bit 8 kHz mono PCM.
  void sendPcm16Frame(Uint8List pcm) {
    final socket = _socket;
    final track = _track;
    if (socket == null || track == null) return;
    final payload = Ulaw.encodePcm16(pcm);
    socket.add(_interleave(_rtpPacket(payload, track.payloadType)));
  }

  Uint8List _rtpPacket(Uint8List payload, int payloadType) {
    final packet = Uint8List(12 + payload.length);
    final view = ByteData.sublistView(packet);
    packet[0] = 0x80; // version 2, no padding, no extension, no CSRC
    packet[1] = payloadType & 0x7F;
    view.setUint16(2, _seq & 0xFFFF, Endian.big);
    view.setUint32(4, _timestamp & 0xFFFFFFFF, Endian.big);
    view.setUint32(8, _ssrc, Endian.big);
    packet.setRange(12, 12 + payload.length, payload);
    _seq = (_seq + 1) & 0xFFFF;
    // One µ-law byte is one sample, so the timestamp advances by the payload
    // length at an 8 kHz clock.
    _timestamp = (_timestamp + payload.length) & 0xFFFFFFFF;
    return packet;
  }

  Uint8List _interleave(Uint8List rtp) {
    final framed = Uint8List(4 + rtp.length);
    framed[0] = 0x24; // '$'
    framed[1] = _rtpChannel;
    framed[2] = (rtp.length >> 8) & 0xFF;
    framed[3] = rtp.length & 0xFF;
    framed.setRange(4, 4 + rtp.length, rtp);
    return framed;
  }

  Future<void> close() async {
    _keepAlive?.cancel();
    _keepAlive = null;
    final socket = _socket;
    if (socket != null && _session != null) {
      try {
        await _request(
          'TEARDOWN',
          _baseUrl,
        ).timeout(const Duration(seconds: 2));
      } catch (_) {}
    }
    await _socketSub?.cancel();
    _socketSub = null;
    socket?.destroy();
    _socket = null;
    _track = null;
    _session = null;
  }

  // ---- protocol plumbing -------------------------------------------------

  void _startReader(Socket socket) {
    final buffer = BytesBuilder(copy: false);
    _socketSub = socket.listen(
      (chunk) {
        buffer.add(chunk);
        var bytes = buffer.takeBytes();
        while (true) {
          // The camera may interleave RTCP frames onto the same socket. Drop
          // them; we only ever send.
          if (bytes.isNotEmpty && bytes[0] == 0x24) {
            if (bytes.length < 4) break;
            final len = (bytes[2] << 8) | bytes[3];
            if (bytes.length < 4 + len) break;
            bytes = Uint8List.sublistView(bytes, 4 + len);
            continue;
          }
          final headerEnd = _findHeaderEnd(bytes);
          if (headerEnd < 0) break;
          final headerText = utf8.decode(
            Uint8List.sublistView(bytes, 0, headerEnd),
            allowMalformed: true,
          );
          final headers = _parseHeaders(headerText);
          final contentLength =
              int.tryParse(headers['content-length'] ?? '0') ?? 0;
          if (bytes.length < headerEnd + contentLength) break;
          final body = utf8.decode(
            Uint8List.sublistView(bytes, headerEnd, headerEnd + contentLength),
            allowMalformed: true,
          );
          _responses.add(_RtspResponse(_statusCode(headerText), headers, body));
          bytes = Uint8List.sublistView(bytes, headerEnd + contentLength);
        }
        buffer.add(bytes);
      },
      onDone: () => _responses.close(),
      onError: (Object e) => _responses.addError(e),
      cancelOnError: true,
    );
  }

  static int _findHeaderEnd(Uint8List bytes) {
    for (var i = 0; i + 3 < bytes.length; i++) {
      if (bytes[i] == 13 &&
          bytes[i + 1] == 10 &&
          bytes[i + 2] == 13 &&
          bytes[i + 3] == 10) {
        return i + 4;
      }
    }
    return -1;
  }

  static int _statusCode(String headerText) {
    final first = headerText.split('\r\n').first.split(' ');
    return first.length > 1 ? int.tryParse(first[1]) ?? 0 : 0;
  }

  static Map<String, String> _parseHeaders(String headerText) {
    final out = <String, String>{};
    for (final line in headerText.split('\r\n').skip(1)) {
      final idx = line.indexOf(':');
      if (idx <= 0) continue;
      out[line.substring(0, idx).trim().toLowerCase()] = line
          .substring(idx + 1)
          .trim();
    }
    return out;
  }

  static String? _sessionId(String? header) => header?.split(';').first.trim();

  Future<_RtspResponse> _request(
    String method,
    String url, {
    Map<String, String> headers = const {},
  }) async {
    var res = await _send(method, url, headers);
    if (res.status == 401) {
      _updateAuthChallenge(res.headers['www-authenticate']);
      res = await _send(method, url, headers);
    }
    if (res.status != 200) {
      throw RtspException('$method $url -> ${res.status}');
    }
    return res;
  }

  Future<_RtspResponse> _send(
    String method,
    String url,
    Map<String, String> headers,
  ) async {
    final socket = _socket;
    if (socket == null) throw RtspException('socket closed');
    final buffer = StringBuffer()
      ..write('$method $url RTSP/1.0\r\n')
      ..write('CSeq: ${_cseq++}\r\n')
      ..write('User-Agent: reolink_doorbell\r\n');
    if (_session != null) buffer.write('Session: $_session\r\n');
    final auth = _authorizationFor(method, url);
    if (auth != null) buffer.write('Authorization: $auth\r\n');
    headers.forEach((k, v) => buffer.write('$k: $v\r\n'));
    buffer.write('\r\n');
    socket.add(utf8.encode(buffer.toString()));
    await socket.flush();
    return _replies.next.timeout(const Duration(seconds: 8));
  }

  void _updateAuthChallenge(String? header) {
    if (header == null) throw RtspException('401 without a challenge');
    if (header.toLowerCase().startsWith('basic')) {
      final token = base64Encode(
        utf8.encode('${config.username}:${config.password}'),
      );
      _authHeader = 'Basic $token';
      return;
    }
    _realm = _quoted(header, 'realm');
    _nonce = _quoted(header, 'nonce');
    if (_realm == null || _nonce == null) {
      throw RtspException('unparsable digest challenge: $header');
    }
    _authHeader = null; // Rebuilt per request, since it hashes the URL.
  }

  String? _authorizationFor(String method, String url) {
    if (_authHeader != null) return _authHeader;
    final realm = _realm, nonce = _nonce;
    if (realm == null || nonce == null) return null;
    final ha1 = md5
        .convert(utf8.encode('${config.username}:$realm:${config.password}'))
        .toString();
    final ha2 = md5.convert(utf8.encode('$method:$url')).toString();
    final response = md5.convert(utf8.encode('$ha1:$nonce:$ha2')).toString();
    return 'Digest username="${config.username}", realm="$realm", '
        'nonce="$nonce", uri="$url", response="$response"';
  }

  static String? _quoted(String header, String key) {
    final match = RegExp(
      '$key="([^"]*)"',
      caseSensitive: false,
    ).firstMatch(header);
    return match?.group(1);
  }

  /// Picks the `a=sendonly` audio media section out of the SDP.
  static BackchannelTrack? _parseBackchannelSdp(String sdp, String baseUrl) {
    final lines = sdp.split(RegExp(r'\r?\n'));
    String? control;
    int? payloadType;
    var clockRate = 8000;
    var encoding = 'PCMU';
    var inAudio = false;
    var sendonly = false;
    final rtpmaps = <int, String>{};

    BackchannelTrack? finish() {
      if (!sendonly || control == null || payloadType == null) return null;
      final map = rtpmaps[payloadType];
      if (map != null) {
        final parts = map.split('/');
        encoding = parts.first;
        if (parts.length > 1) clockRate = int.tryParse(parts[1]) ?? clockRate;
      }
      return BackchannelTrack(
        control: _absoluteControl(control, baseUrl),
        payloadType: payloadType,
        clockRate: clockRate,
        encoding: encoding,
      );
    }

    BackchannelTrack? found;
    for (final raw in lines) {
      final line = raw.trim();
      if (line.startsWith('m=')) {
        found ??= finish();
        if (found != null) return found;
        inAudio = line.startsWith('m=audio');
        control = null;
        sendonly = false;
        payloadType = null;
        rtpmaps.clear();
        if (inAudio) {
          final fields = line.split(' ');
          if (fields.length >= 4) payloadType = int.tryParse(fields[3]);
        }
        continue;
      }
      if (!inAudio) continue;
      if (line == 'a=sendonly') sendonly = true;
      if (line.startsWith('a=control:')) {
        control = line.substring('a=control:'.length).trim();
      }
      if (line.startsWith('a=rtpmap:')) {
        final rest = line.substring('a=rtpmap:'.length).split(' ');
        final pt = int.tryParse(rest.first);
        if (pt != null && rest.length > 1) rtpmaps[pt] = rest[1];
      }
    }
    return found ?? finish();
  }

  static String _absoluteControl(String control, String baseUrl) {
    if (control.startsWith('rtsp://')) return control;
    final base = baseUrl.endsWith('/') ? baseUrl : '$baseUrl/';
    return '$base$control';
  }
}

class _RtspResponse {
  _RtspResponse(this.status, this.headers, this.body);
  final int status;
  final Map<String, String> headers;
  final String body;
}

/// Small pull-based queue over a stream, so request/response pairs line up.
class StreamQueue<T> {
  StreamQueue(Stream<T> stream) {
    _sub = stream.listen(
      (event) {
        if (_waiters.isNotEmpty) {
          _waiters.removeAt(0).complete(event);
        } else {
          _buffered.add(event);
        }
      },
      onError: (Object e) {
        if (_waiters.isNotEmpty) _waiters.removeAt(0).completeError(e);
      },
      onDone: () {
        for (final w in _waiters) {
          w.completeError(RtspException('connection closed'));
        }
        _waiters.clear();
      },
    );
  }

  late final StreamSubscription<T> _sub;
  final _buffered = <T>[];
  final _waiters = <Completer<T>>[];

  Future<T> get next {
    if (_buffered.isNotEmpty) return Future.value(_buffered.removeAt(0));
    final completer = Completer<T>();
    _waiters.add(completer);
    return completer.future;
  }

  Future<void> cancel() => _sub.cancel();
}
