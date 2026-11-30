// SPDX-License-Identifier: MPL-2.0

// Checks integration_test/assets/audio/manifest.json against the files beside
// it, from their headers alone (no decoder): the platform decode and join
// tests that use the fixtures come later, in another package. The files are
// made by scripts/app/gen_app_audio_fixtures.py.

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

const _dir = 'integration_test/assets/audio';

Map<String, dynamic> _manifest() =>
    jsonDecode(File('$_dir/manifest.json').readAsStringSync())
        as Map<String, dynamic>;

Uint8List _bytes(String name) => File('$_dir/$name').readAsBytesSync();

int _be(Uint8List b, int at, int n) {
  var v = 0;
  for (var i = 0; i < n; i++) {
    v = (v << 8) | b[at + i];
  }
  return v;
}

int _le(Uint8List b, int at, int n) {
  var v = 0;
  for (var i = n - 1; i >= 0; i--) {
    v = (v << 8) | b[at + i];
  }
  return v;
}

int _find(Uint8List b, List<int> pat, [int from = 0]) {
  for (var i = from; i + pat.length <= b.length; i++) {
    var ok = true;
    for (var j = 0; j < pat.length; j++) {
      if (b[i + j] != pat[j]) {
        ok = false;
        break;
      }
    }
    if (ok) return i;
  }
  return -1;
}

List<int> _tag(String s) => s.codeUnits;

String _hex(List<int> b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

/// What a header gives cheaply: rate and channels always, the rest when the
/// container holds it.
class _Info {
  _Info(this.rate, this.channels, {this.bits, this.frames, this.md5});
  final int rate;
  final int channels;
  final int? bits;
  final int? frames;
  final String? md5;
}

_Info _wav(Uint8List b) {
  expect(String.fromCharCodes(b.sublist(0, 4)), 'RIFF');
  expect(String.fromCharCodes(b.sublist(8, 12)), 'WAVE');
  int? rate;
  int? ch;
  int? bits;
  var pos = 12;
  while (pos + 8 <= b.length) {
    final tag = String.fromCharCodes(b.sublist(pos, pos + 4));
    final size = _le(b, pos + 4, 4);
    if (tag == 'fmt ') {
      expect(_le(b, pos + 8, 2), 1, reason: 'plain PCM');
      ch = _le(b, pos + 10, 2);
      rate = _le(b, pos + 12, 4);
      bits = _le(b, pos + 22, 2);
    } else if (tag == 'data') {
      final data = b.sublist(pos + 8, pos + 8 + size);
      return _Info(
        rate!,
        ch!,
        bits: bits,
        frames: size ~/ (ch * bits! ~/ 8),
        md5: md5.convert(data).toString(),
      );
    }
    pos += 8 + size + (size & 1);
  }
  fail('no data chunk');
}

_Info _flac(Uint8List b) {
  expect(String.fromCharCodes(b.sublist(0, 4)), 'fLaC');
  expect(b[4] & 0x7f, 0, reason: 'STREAMINFO first');
  const s = 8; // STREAMINFO body
  final rate = _be(b, s + 10, 3) >> 4;
  final channels = ((b[s + 12] >> 1) & 7) + 1;
  final bits = (((b[s + 12] & 1) << 4) | (b[s + 13] >> 4)) + 1;
  final frames = ((b[s + 13] & 0xf) << 32) | _be(b, s + 14, 4);
  return _Info(
    rate,
    channels,
    bits: bits,
    frames: frames,
    md5: _hex(b.sublist(s + 18, s + 34)),
  );
}

/// Offset of the box at [path] (names from the top), or null.
int? _box(Uint8List b, List<String> path, [int start = 0, int? end]) {
  var p = start;
  final e = end ?? b.length;
  while (p + 8 <= e) {
    final size = _be(b, p, 4);
    final tag = String.fromCharCodes(b.sublist(p + 4, p + 8));
    if (tag == path.first) {
      if (path.length == 1) return p;
      final r = _box(b, path.sublist(1), p + 8, p + size);
      if (r != null) return r;
    }
    if (size < 8) break;
    p += size;
  }
  return null;
}

_Info _m4a(Uint8List b, {required bool alac}) {
  final mdhd = _box(b, ['moov', 'trak', 'mdia', 'mdhd'])!;
  final timescale = _be(b, mdhd + 20, 4);
  final duration = _be(b, mdhd + 24, 4);
  if (alac) {
    // The sample entry holds an 'alac' box wrapping the 'alac' magic cookie.
    final entry = _find(b, _tag('alac'), _find(b, _tag('stsd')));
    final cookie = _find(b, _tag('alac'), entry + 4);
    final c = cookie + 8; // past the tag and version/flags: frameLength...
    expect(timescale, _be(b, c + 20, 4), reason: 'timescale is the rate');
    return _Info(_be(b, c + 20, 4), b[c + 9], bits: b[c + 5], frames: duration);
  }
  final stsd = _box(b, ['moov', 'trak', 'mdia', 'minf', 'stbl', 'stsd'])!;
  // stsd header (16) then the mp4a entry: size, tag, 6 reserved, index,
  // 8 reserved, channels, bits, 4, rate (16.16).
  final e = stsd + 16;
  expect(String.fromCharCodes(b.sublist(e + 4, e + 8)), 'mp4a');
  return _Info(_be(b, e + 32, 2), _be(b, e + 24, 2));
}

/// The iTunSMPB text of an M4A: delay, padding, valid frames.
({int delay, int padding, int frames}) _smpb(Uint8List b) {
  final at = _find(b, _tag('iTunSMPB'));
  expect(at, greaterThan(0), reason: 'iTunSMPB present');
  final data = _find(b, _tag('data'), at) - 4; // start of the data box
  final size = _be(b, data, 4);
  final text = String.fromCharCodes(b.sublist(data + 16, data + size)).trim();
  final f = text.split(RegExp(r'\s+'));
  // Delay + valid frames + padding fill whole 1024-frame AAC packets.
  final packets = _box(b, ['moov', 'trak', 'mdia', 'minf', 'stbl', 'stsz'])!;
  final count = _be(b, packets + 16, 4);
  expect(
    int.parse(f[1], radix: 16) +
        int.parse(f[3], radix: 16) +
        int.parse(f[2], radix: 16),
    count * 1024,
    reason: 'iTunSMPB adds up to the packet count',
  );
  return (
    delay: int.parse(f[1], radix: 16),
    padding: int.parse(f[2], radix: 16),
    frames: int.parse(f[3], radix: 16),
  );
}

_Info _mp3(Uint8List b) {
  var p = 0;
  if (String.fromCharCodes(b.sublist(0, 3)) == 'ID3') {
    p =
        10 +
        (((b[6] & 0x7f) << 21) |
            ((b[7] & 0x7f) << 14) |
            ((b[8] & 0x7f) << 7) |
            (b[9] & 0x7f));
  }
  expect(b[p], 0xff);
  expect(b[p + 1] & 0xe0, 0xe0, reason: 'frame sync');
  expect((b[p + 1] >> 3) & 3, 3, reason: 'MPEG-1');
  expect((b[p + 1] >> 1) & 3, 1, reason: 'layer III');
  const rates = [44100, 48000, 32000];
  final rate = rates[(b[p + 2] >> 2) & 3];
  final channels = (b[p + 3] >> 6) == 3 ? 1 : 2;
  // The first frame is a Xing/Info frame carrying the LAME gapless fields.
  final head = Uint8List.sublistView(b, p, math.min(b.length, p + 200));
  expect(
    _find(head, _tag('Xing')) > 0 || _find(head, _tag('Info')) > 0,
    isTrue,
    reason: 'Xing/Info header',
  );
  final lame = _find(head, _tag('LAME'));
  expect(lame, greaterThan(0), reason: 'LAME tag');
  // Xing header: flags at +4, audio frame count at +8 (flag bit 0). The LAME
  // tag follows the 100-byte TOC and quality field; its delay and padding are
  // two 12-bit fields 21 bytes in.
  final xing = lame - 120; // "Info" at 36 and the LAME tag at 156
  expect(_be(b, p + xing + 4, 4) & 1, 1, reason: 'frame count present');
  final audioFrames = _be(b, p + xing + 8, 4);
  final t = p + lame + 21;
  final delay = (b[t] << 4) | (b[t + 1] >> 4);
  final padding = ((b[t + 1] & 0xf) << 8) | b[t + 2];
  expect(delay, greaterThan(0), reason: 'encoder delay');
  // MPEG-1 layer III: 1152 samples per frame; the stream minus delay and
  // padding is the exact length.
  return _Info(rate, channels, frames: audioFrames * 1152 - delay - padding);
}

/// Granule position of the last Ogg page.
int _lastGranule(Uint8List b) {
  var last = -1;
  for (var i = 0; i + 14 <= b.length; i++) {
    if (b[i] == 0x4f &&
        b[i + 1] == 0x67 &&
        b[i + 2] == 0x67 &&
        b[i + 3] == 0x53) {
      last = _le(b, i + 6, 4) | (_le(b, i + 10, 4) << 32);
    }
  }
  return last;
}

_Info _vorbis(Uint8List b) {
  final at = _find(b, [0x01, ..._tag('vorbis')]);
  expect(at, greaterThan(0));
  return _Info(_le(b, at + 12, 4), b[at + 11], frames: _lastGranule(b));
}

_Info _opus(Uint8List b) {
  final at = _find(b, _tag('OpusHead'));
  expect(at, greaterThan(0));
  final preSkip = _le(b, at + 10, 2);
  // Opus always decodes at 48 kHz.
  return _Info(48000, b[at + 9], frames: _lastGranule(b) - preSkip);
}

void main() {
  final manifest = _manifest();
  final files = (manifest['files'] as List).cast<Map<String, dynamic>>();
  final pairs = (manifest['gapless_pairs'] as List)
      .cast<Map<String, dynamic>>();
  Map<String, dynamic> entry(String name) =>
      files.firstWhere((f) => f['path'] == name);

  test('manifest and directory list the same files, and stay small', () {
    final all = Directory(_dir).listSync().whereType<File>().toList();
    final onDisk = all
        .map((f) => f.uri.pathSegments.last)
        .where((n) => n != 'manifest.json' && n != 'README.md')
        .toSet();
    expect(files.map((f) => f['path']).toSet(), onDisk);
    final total = all.fold<int>(0, (a, f) => a + f.lengthSync());
    expect(total, lessThan(2 * 1024 * 1024));
  });

  test('every format the spec lists has a fixture', () {
    expect(
      files.map((f) => f['format']).toSet(),
      containsAll(['FLAC', 'ALAC', 'MP3', 'AAC', 'WAV', 'Opus', 'Ogg Vorbis']),
    );
    String kind(Map<String, dynamic> f) => '${f['bits']}/${f['rate']}';
    expect(
      files.where((f) => f['format'] == 'FLAC').map(kind),
      containsAll(['16/44100', '24/96000', '24/192000']),
    );
    expect(
      files.where((f) => f['format'] == 'ALAC').map(kind),
      containsAll(['16/44100', '24/48000']),
    );
    expect(
      files.where((f) => f['format'] == 'WAV').map(kind),
      containsAll(['16/44100', '24/48000']),
    );
  });

  test('every entry carries what its kind needs', () {
    for (final f in files) {
      final name = f['path'] as String;
      expect(f['frames'], isA<int>(), reason: name);
      if (f['lossless'] == true) {
        expect(f['pcm_md5'], matches(RegExp(r'^[0-9a-f]{32}$')), reason: name);
      } else {
        expect(f['frames_min'], lessThanOrEqualTo(f['frames'] as int));
        expect(f['frames_max'], greaterThanOrEqualTo(f['frames'] as int));
        expect(f['rms_db'], isA<num>());
        expect(f['rms_tolerance_db'], greaterThan(0));
      }
    }
  });

  group('headers agree with the manifest', () {
    for (final f in files) {
      final name = f['path'] as String;
      test(name, () {
        final b = _bytes(name);
        final fmt = f['format'] as String;
        final _Info info;
        switch (fmt) {
          case 'WAV':
            info = _wav(b);
          case 'FLAC':
            info = _flac(b);
          case 'ALAC':
            info = _m4a(b, alac: true);
          case 'AAC':
            info = _m4a(b, alac: false);
            final smpb = _smpb(b);
            expect(smpb.frames, f['frames'], reason: 'iTunSMPB valid frames');
            expect(smpb.delay, greaterThan(0));
          case 'MP3':
            info = _mp3(b);
          case 'Ogg Vorbis':
            info = _vorbis(b);
          case 'Opus':
            info = _opus(b);
          default:
            fail('unknown format $fmt');
        }
        expect(info.rate, f['rate']);
        expect(info.channels, f['channels']);
        if (info.bits != null && f['lossless'] == true) {
          expect(info.bits, f['bits']);
        }
        if (info.frames != null) expect(info.frames, f['frames']);
        // FLAC's STREAMINFO holds the MD5 of the PCM in the convention the
        // manifest states; a WAV's data chunk is the PCM itself, so its MD5
        // is recomputed here.
        if (fmt == 'FLAC' || fmt == 'WAV') expect(info.md5, f['pcm_md5']);
      });
    }
  });

  // The sweep of the manifest's "signal" note, recomputed independently of the
  // generator: the samples a window claims must follow it.
  int sweep(Map<String, dynamic> sw, int rate, double amp, int i) {
    final f0 = (sw['f0'] as num).toDouble();
    final f1 = (sw['f1'] as num).toDouble();
    final k = (f1 - f0) / (sw['total'] as int);
    return (amp *
            32767 *
            math.sin(2 * math.pi * (f0 * i + k * i * i / 2) / rate))
        .round();
  }

  void expectWindow(Map<String, dynamic> w, Map<String, dynamic> sw, int rate) {
    final ch0 = (w['ch0'] as List).cast<int>();
    final ch1 = (w['ch1'] as List).cast<int>();
    expect(ch0, hasLength(w['length'] as int));
    expect(ch1, hasLength(w['length'] as int));
    for (var i = 0; i < ch0.length; i++) {
      final g = (w['first_frame'] as int) + i;
      expect(ch0[i] - sweep(sw, rate, 0.5, g), inInclusiveRange(-1, 1));
      expect(ch1[i] - sweep(sw, rate, 0.25, g), inInclusiveRange(-1, 1));
    }
  }

  test('lossy files: exact length, and an alignment window on the sweep', () {
    for (final f in files.where((f) => f['lossless'] == false)) {
      if (f['gapless_pair'] != null) continue; // their window is the pair's
      final name = f['path'] as String;
      expect(f['frames_min'], f['frames'], reason: name);
      expect(f['frames_max'], f['frames'], reason: name);
      final align = f['align'] as Map<String, dynamic>;
      expect(align['expected_lag'], 0);
      expect(
        align['min_correlation'],
        greaterThan(align['best_other_lag_correlation'] as num),
        reason: name,
      );
      expectWindow(align, f['sweep'] as Map<String, dynamic>, f['rate'] as int);
    }
  });

  group('gapless pairs', () {
    for (final p in pairs) {
      test(p['name'] as String, () {
        final a = entry(p['a'] as String);
        final b = entry(p['b'] as String);
        expect(a['format'], p['format']);
        expect(b['format'], p['format']);
        expect(a['rate'], p['rate_a']);
        expect(b['rate'], p['rate_b']);
        expect(p['gapless'], p['rate_a'] == p['rate_b']);
        // The join is where A stops; A and B together are the whole signal.
        // The lengths come from the files themselves: FLAC STREAMINFO, LAME
        // header, iTunSMPB, Ogg granule.
        final fa = _framesOf(a);
        final fb = _framesOf(b);
        expect(fa, p['join_frame']);
        expect(fa + fb, p['total_frames']);
        if (p['gapless'] == true) {
          final sw = p['sweep'] as Map<String, dynamic>;
          expect(sw['total'], p['total_frames']);
          expect((a['sweep'] as Map)['start'], 0);
          expect((b['sweep'] as Map)['start'], p['join_frame']);
          final jw = p['join_window'] as Map<String, dynamic>;
          final join = p['join_frame'] as int;
          // The window straddles the join.
          expect(jw['first_frame'] as int, lessThan(join));
          expect(
            (jw['first_frame'] as int) + (jw['length'] as int),
            greaterThan(join),
          );
          expectWindow(jw, sw, p['rate_a'] as int);
          // The cut is at a rising zero crossing, a steep part of the wave.
          final lastA = (p['last_a'] as List)[0] as int;
          final firstB = (p['first_b'] as List)[0] as int;
          expect(lastA, lessThan(0));
          expect(firstB, greaterThanOrEqualTo(0));
          expect(p['join_step_ch0'], firstB - lastA);
          expect(p['join_step_ch0'], greaterThan(1000));
          if (p['format'] == 'FLAC') {
            expect(jw['max_abs_error'], 0, reason: 'lossless: exact');
          } else {
            expect(jw['expected_lag'], 0);
            expect(jw['min_correlation'], greaterThan(0.9));
          }
        } else {
          // Mismatched rates: time continues across the join. B starts at the
          // sample index of its own rate that falls at the instant after A's
          // last frame, round(join_frame / rate_a * rate_b).
          final start =
              ((p['join_frame'] as int) /
                      (p['rate_a'] as int) *
                      (p['rate_b'] as int))
                  .round();
          expect(p['b_start_index'], start);
          expect(start, 24000);
        }
      });
    }

    test('the set covers FLAC, MP3, AAC, Ogg Vorbis and one mismatch', () {
      expect(
        pairs.where((p) => p['gapless'] == true).map((p) => p['format']),
        containsAll(['FLAC', 'MP3', 'AAC', 'Ogg Vorbis']),
      );
      expect(pairs.where((p) => p['gapless'] == false), hasLength(1));
    });
  });
}

/// Length in frames as the file itself states it (not the manifest).
int _framesOf(Map<String, dynamic> f) {
  final b = _bytes(f['path'] as String);
  switch (f['format'] as String) {
    case 'FLAC':
      return _flac(b).frames!;
    case 'MP3':
      return _mp3(b).frames!;
    case 'AAC':
      return _smpb(b).frames;
    case 'Ogg Vorbis':
      return _vorbis(b).frames!;
    default:
      fail('no length reader for ${f['format']}');
  }
}
