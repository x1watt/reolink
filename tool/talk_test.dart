// Sends audio to the doorbell speaker over the ONVIF RTSP backchannel,
// without starting the Flutter app. Proves the two-way audio path end to end.
//
//   dart run tool/talk_test.dart tone          # 3 s 880 Hz tone
//   dart run tool/talk_test.dart mic 10        # 10 s of the default microphone
//
// Credentials come from ~/.secrets/reolink/credentials.json.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:reolink_doorbell/src/config/device_config.dart';
import 'package:reolink_doorbell/src/reolink/rtsp_backchannel.dart';

const frameSamples = 160; // 20 ms at 8 kHz
const frameBytes = frameSamples * 2;

Future<DeviceConfig> loadConfig() async {
  final path =
      Platform.environment['REOLINK_SECRETS'] ??
      '${Platform.environment['HOME']}/.secrets/reolink/credentials.json';
  final raw = await File(path).readAsString();
  return DeviceConfig.fromJson(jsonDecode(raw) as Map<String, dynamic>);
}

Uint8List toneFrame(int frameIndex, double hz) {
  final pcm = Uint8List(frameBytes);
  final view = ByteData.sublistView(pcm);
  for (var i = 0; i < frameSamples; i++) {
    final t = (frameIndex * frameSamples + i) / 8000.0;
    view.setInt16(i * 2, (sin(2 * pi * hz * t) * 12000).round(), Endian.little);
  }
  return pcm;
}

Future<void> main(List<String> args) async {
  final mode = args.isNotEmpty ? args.first : 'tone';
  final seconds = args.length > 1 ? int.parse(args[1]) : 3;

  final config = await loadConfig();
  stdout.writeln('Connecting to ${config.host}:${config.rtspPort}');
  final channel = RtspBackchannel(config);
  await channel.open();
  final track = channel.track!;
  stdout.writeln(
    'Backchannel open: ${track.encoding}/${track.clockRate} '
    'payload ${track.payloadType} on ${track.control}',
  );

  if (mode == 'tone') {
    final total = seconds * 50; // 50 frames per second
    for (var i = 0; i < total; i++) {
      channel.sendPcm16Frame(toneFrame(i, 880));
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    stdout.writeln('Sent $total frames (${seconds}s of 880 Hz)');
  } else {
    stdout.writeln('Streaming the microphone for ${seconds}s — speak now');
    final process = await Process.start('arecord', [
      '-q',
      '-t',
      'raw',
      '-f',
      'S16_LE',
      '-r',
      '8000',
      '-c',
      '1',
    ]);
    var sent = 0;
    final pending = BytesBuilder(copy: false);
    final sub = process.stdout.listen((chunk) {
      pending.add(chunk);
      var bytes = pending.takeBytes();
      var offset = 0;
      while (bytes.length - offset >= frameBytes) {
        channel.sendPcm16Frame(
          Uint8List.sublistView(bytes, offset, offset + frameBytes),
        );
        offset += frameBytes;
        sent++;
      }
      if (offset < bytes.length) {
        pending.add(Uint8List.sublistView(bytes, offset));
      }
    });
    await Future<void>.delayed(Duration(seconds: seconds));
    await sub.cancel();
    process.kill();
    stdout.writeln('Sent $sent frames');
  }

  await channel.close();
  stdout.writeln('Closed');
  exit(0);
}
