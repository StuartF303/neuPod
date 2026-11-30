// SPDX-License-Identifier: MPL-2.0

// Reads the WAV files PcmCapture writes (integer PCM or IEEE float) and turns
// the samples into what the fixtures' manifest describes.

import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

class WavPcm {
  WavPcm({
    required this.sampleRate,
    required this.channels,
    required this.bits,
    required this.isFloat,
    required this.frames,
    required this.samples,
  });

  final int sampleRate;
  final int channels;
  final int bits;
  final bool isFloat;
  final int frames;

  /// Interleaved samples as values in [-1, 1) of full scale.
  final Float64List samples;

  static Future<WavPcm> read(String path) async {
    final raw = await File(path).readAsBytes();
    final data = ByteData.sublistView(raw);
    if (raw.length < 12 ||
        String.fromCharCodes(raw.sublist(0, 4)) != 'RIFF' ||
        String.fromCharCodes(raw.sublist(8, 12)) != 'WAVE') {
      throw FormatException('not a WAV file: $path (${raw.length} bytes)');
    }
    int? format, channels, rate, bits;
    var at = 12;
    while (at + 8 <= raw.length) {
      final id = String.fromCharCodes(raw.sublist(at, at + 4));
      var size = data.getUint32(at + 4, Endian.little);
      final body = at + 8;
      if (id == 'fmt ') {
        format = data.getUint16(body, Endian.little);
        channels = data.getUint16(body + 2, Endian.little);
        rate = data.getUint32(body + 4, Endian.little);
        bits = data.getUint16(body + 14, Endian.little);
        if (format == 0xFFFE && size >= 26) {
          // WAVE_FORMAT_EXTENSIBLE: the sub-format's first two bytes.
          format = data.getUint16(body + 24, Endian.little);
        }
      } else if (id == 'data') {
        if (format == null) throw const FormatException('data before fmt');
        // A capture still being written (or cut short) may state more than
        // the file holds.
        if (body + size > raw.length) size = raw.length - body;
        final isFloat = format == 3;
        final bytesPer = bits! ~/ 8;
        final count = size ~/ bytesPer;
        final out = Float64List(count);
        for (var i = 0; i < count; i++) {
          final p = body + i * bytesPer;
          if (isFloat) {
            out[i] = bits == 32
                ? data.getFloat32(p, Endian.little)
                : data.getFloat64(p, Endian.little);
          } else if (bits == 16) {
            out[i] = data.getInt16(p, Endian.little) / 32768;
          } else if (bits == 24) {
            var v = raw[p] | (raw[p + 1] << 8) | (raw[p + 2] << 16);
            if (v >= 0x800000) v -= 0x1000000;
            out[i] = v / 8388608;
          } else if (bits == 32) {
            out[i] = data.getInt32(p, Endian.little) / 2147483648;
          } else {
            throw FormatException('unsupported WAV depth $bits');
          }
        }
        return WavPcm(
          sampleRate: rate!,
          channels: channels!,
          bits: bits,
          isFloat: isFloat,
          frames: count ~/ channels,
          samples: out,
        );
      }
      at = body + size + (size.isOdd ? 1 : 0);
    }
    throw const FormatException('no data chunk');
  }

  /// Sample [frame] of [channel] on the integer scale of [bits] (what the
  /// manifest's `ch0` and `ch1` use for 16-bit sources).
  double scaled(int frame, int channel, int bits) =>
      samples[frame * channels + channel] * (1 << (bits - 1));

  /// The samples as integers of [bits] (rounded, clipped), interleaved.
  Int32List asInts(int bits, {int from = 0, int? frames}) {
    final n = frames ?? this.frames - from;
    final scale = (1 << (bits - 1)).toDouble();
    final out = Int32List(n * channels);
    for (var i = 0; i < out.length; i++) {
      final v = (samples[from * channels + i] * scale).round();
      out[i] = v.clamp(-scale.toInt(), scale.toInt() - 1);
    }
    return out;
  }

  /// MD5 as the manifest states it: interleaved little-endian signed integers
  /// of [bits] / 8 bytes each (24-bit is 3 bytes), no header. Float samples
  /// are scaled to the integer range and rounded.
  String pcmMd5(int bits, {int from = 0, int? frames}) {
    final ints = asInts(bits, from: from, frames: frames);
    final bytesPer = bits ~/ 8;
    final out = Uint8List(ints.length * bytesPer);
    var p = 0;
    for (final v in ints) {
      for (var b = 0; b < bytesPer; b++) {
        out[p++] = (v >> (8 * b)) & 0xFF;
      }
    }
    return md5.convert(out).toString();
  }

  /// Largest distance of any sample from the nearest integer of [bits]: 0 for
  /// a capture that is the source's integers carried exactly.
  double maxRoundingError(int bits) {
    final scale = (1 << (bits - 1)).toDouble();
    var worst = 0.0;
    for (final s in samples) {
      final v = s * scale;
      final e = (v - v.roundToDouble()).abs();
      if (e > worst) worst = e;
    }
    return worst;
  }

  /// RMS of all channels together, in dB of full scale (the manifest's
  /// `rms_db`).
  double rmsDb({int from = 0, int? frames}) {
    final n = frames ?? this.frames - from;
    var sum = 0.0;
    for (var i = from * channels; i < (from + n) * channels; i++) {
      sum += samples[i] * samples[i];
    }
    return 10 * log(sum / (n * channels) + 1e-30) / ln10;
  }
}
