import 'dart:typed_data';

/// G.711 µ-law, the codec the doorbell's ONVIF backchannel advertises
/// (`a=rtpmap:0 PCMU/8000`).
class Ulaw {
  static const _bias = 0x84;
  static const _clip = 32635;

  /// Upper bound of each µ-law segment, used to derive the exponent.
  static const _segmentEnd = <int>[
    0x3F,
    0x7F,
    0xFF,
    0x1FF,
    0x3FF,
    0x7FF,
    0xFFF,
    0x1FFF,
  ];

  /// Encodes one signed 16-bit sample.
  static int encodeSample(int pcm) {
    var sample = pcm;
    // µ-law keeps 14 bits of magnitude.
    sample = sample >> 2;
    var sign = 0;
    if (sample < 0) {
      sample = -sample;
      sign = 0x80;
    }
    if (sample > _clip >> 2) sample = _clip >> 2;
    sample += _bias >> 2;

    var segment = 0;
    while (segment < 8 && sample > _segmentEnd[segment]) {
      segment++;
    }
    if (segment >= 8) return (0x7F ^ sign) & 0xFF;

    final mantissa = (sample >> (segment + 1)) & 0x0F;
    return (~(sign | (segment << 4) | mantissa)) & 0xFF;
  }

  /// Encodes little-endian signed 16-bit PCM into µ-law, one byte per sample.
  static Uint8List encodePcm16(Uint8List pcm) {
    final samples = pcm.lengthInBytes ~/ 2;
    final view = ByteData.sublistView(pcm, 0, samples * 2);
    final out = Uint8List(samples);
    for (var i = 0; i < samples; i++) {
      out[i] = encodeSample(view.getInt16(i * 2, Endian.little));
    }
    return out;
  }

  /// Decodes µ-law back to signed 16-bit PCM. Kept for tests and for playing
  /// back what we sent while debugging.
  static Int16List decode(Uint8List ulaw) {
    final out = Int16List(ulaw.length);
    for (var i = 0; i < ulaw.length; i++) {
      final u = (~ulaw[i]) & 0xFF;
      final sign = u & 0x80;
      final exponent = (u >> 4) & 0x07;
      final mantissa = u & 0x0F;
      var value = ((mantissa << 3) + _bias) << exponent;
      value -= _bias;
      out[i] = sign != 0 ? -value : value;
    }
    return out;
  }
}
