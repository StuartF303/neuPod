// SPDX-License-Identifier: MPL-2.0

// Format decode on the real engines (docs/app/README.md, "Formats" and "How
// it is tested", Audio row): each fixture of integration_test/assets/audio is
// played through the engine with PCM capture on, and the capture is compared
// with the manifest, by the procedure in that folder's README.md.
//
// How a fixture is measured: the file is queued twice in a row and played to
// the end. The capture's marks give where each copy starts, so the decoded
// length is the distance between the two marks (the length the engine
// really rendered, with no silence the capture may hold before the first
// start or after the last end), and the second copy is checked against the
// first.
//
//  - Lossless (FLAC, ALAC, WAV): the capture is the engine's own decoded
//    output, before the system mixer, so it must be the file's samples
//    exactly: MD5 of the interleaved little-endian PCM of the file's depth
//    equals the manifest's `pcm_md5`. A float capture (iOS) carries 16 and
//    24 bit integers exactly. Only where the capture's rate is not the
//    file's (the engine resampled before the capture, as a simulator's
//    mixer can) is a tolerance used: the capture is compared with the
//    signal the manifest describes, resampled by the platform, and the
//    measurement is printed. That path does not pass silently: it reports
//    the rate, the frame count, the level and the correlation it measured.
//  - Lossy (MP3, AAC, Vorbis, Opus): exactly the manifest's frame count (the
//    codec's delay and padding trimmed), the RMS within `rms_tolerance_db`,
//    and the alignment window: best lag 0 and a correlation of at least
//    `min_correlation`.
//
// A play during which the output dropped out (an audio overload, see
// EngineDriver.undisturbed) is not measured: the fixture is played again,
// up to three times. A play without a dropout is checked as above.

import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:neupod_audio/neupod_audio.dart';

import 'support/engine_driver.dart';
import 'support/fixtures.dart';
import 'support/lag_correlation.dart';
import 'support/wav.dart';

const _lossless = [
  'flac16_44k_st.flac',
  'flac24_96k_st.flac',
  'flac24_192k_st.flac',
  'alac16_44k_st.m4a',
  'alac24_48k_st.m4a',
  'wav16_44k_st.wav',
  'wav24_48k_st.wav',
];

const _lossy = [
  'mp3_44k_st.mp3',
  'aac_44k_st.m4a',
  'vorbis_44k_st.ogg',
  'opus_48k_st.opus',
];

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    if (!Platform.isIOS) return;
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (!binding.platformDispatcher.semanticsEnabled &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  });

  final audio = NeupodAudio();
  final driver = EngineDriver(audio);
  late AudioFixtures fixtures;

  setUpAll(() async => fixtures = await AudioFixtures.load());
  setUp(driver.reset);
  tearDownAll(driver.reset);

  /// Plays fixture [name] twice in a row with capture on, and returns the
  /// capture with where the two copies start.
  Future<_Decoded> decode(String name) async {
    final uri = await fixtures.uri(name);
    final q = 'dec-${name.replaceAll('.', '-')}';
    final cap = await driver.undisturbed(
      name,
      () => driver.playToEnd(q, [
        EngineItem(id: '$q:0', uri: uri),
        EngineItem(id: '$q:1', uri: uri),
      ]),
    );
    final m0 = cap.markOf('$q:0');
    final m1 = cap.markOf('$q:1');
    expect(
      m0,
      isNotNull,
      reason:
          '$name: the capture has no mark for the first copy '
          '(marks: ${cap.info.marks.map((m) => '${m.itemId}@${m.frame}')})',
    );
    expect(
      m1,
      isNotNull,
      reason: '$name: the capture has no mark for the second copy',
    );
    expect(
      cap.info.frameCount,
      cap.wav.frames,
      reason:
          '$name: the engine says it wrote ${cap.info.frameCount} frames, '
          'the WAV holds ${cap.wav.frames}',
    );
    expect(cap.info.sampleRate, cap.wav.sampleRate);
    return _Decoded(cap, m0!, m1!);
  }

  test('the fixture lists cover the manifest', () async {
    final listed = {..._lossless, ..._lossy};
    final standalone = {
      for (final f in fixtures.files)
        if (f['gapless_pair'] == null &&
            !(f['path'] as String).startsWith('mismatch_'))
          f['path'] as String,
    };
    expect(listed, standalone, reason: 'a fixture the decode tests miss');
  });

  group('lossless: PCM checksum', () {
    for (final name in _lossless) {
      testWidgets(name, (tester) async {
        final spec = fixtures.file(name);
        final bits = spec['bits'] as int;
        final rate = spec['rate'] as int;
        final frames = spec['frames'] as int;
        final d = await decode(name);
        final wav = d.cap.wav;
        // ignore: avoid_print
        print(
          'DECODE $name: capture ${wav.sampleRate} Hz, ${wav.channels} ch, '
          '${wav.bits}-bit ${wav.isFloat ? 'float' : 'int'}; leading '
          '${d.start} frames, decoded ${d.length} frames (manifest $frames), '
          '${d.cap.wav.frames} in all',
        );
        expect(wav.channels, spec['channels'], reason: '$name channels');

        if (wav.sampleRate == rate) {
          expect(d.length, frames, reason: '$name: decoded frame count');
          final md5 = wav.pcmMd5(bits, from: d.start, frames: frames);
          expect(
            md5,
            spec['pcm_md5'],
            reason:
                '$name: MD5 of the first copy\'s PCM ($bits-bit '
                'little-endian, manifest convention); the capture is the '
                'engine\'s output before the mixer, so bit-exact is '
                'required (max distance from a $bits-bit integer: '
                '${wav.maxRoundingError(bits)})',
          );
          // The second copy is the same decode.
          final second = wav.pcmMd5(bits, from: d.next, frames: frames);
          expect(second, md5, reason: '$name: second copy differs from first');
          return;
        }

        // The engine delivered the capture at another rate than the file's:
        // not bit-exact by construction. Measure against the signal the
        // manifest describes, within a stated tolerance, and report it.
        final r = _resampledAgainstTone(spec, wav, d.start, d.length);
        // ignore: avoid_print
        print(
          'DECODE $name RESAMPLED: file $rate Hz, capture '
          '${wav.sampleRate} Hz (not bit-exact: the engine converts the '
          'rate before the capture); $r',
        );
        final expectedFrames = frames * wav.sampleRate / rate;
        expect(
          (d.length - expectedFrames).abs(),
          lessThanOrEqualTo(2),
          reason: '$name: frame count scaled by the rate ratio, +-2',
        );
        expect(
          r.correlation,
          greaterThanOrEqualTo(0.999),
          reason:
              '$name: tone correlation after the platform resampled it '
              '(tolerance 0.999); $r',
        );
        expect(
          r.levelErrorDb.abs(),
          lessThan(0.5),
          reason: '$name: level within 0.5 dB after resampling; $r',
        );
      });
    }
  });

  group('lossy: frame count, level and alignment', () {
    for (final name in _lossy) {
      testWidgets(name, (tester) async {
        final spec = fixtures.file(name);
        final rate = spec['rate'] as int;
        final align = spec['align'] as Map<String, dynamic>;
        final d = await decode(name);
        final wav = d.cap.wav;
        // ignore: avoid_print
        print(
          'DECODE $name: capture ${wav.sampleRate} Hz; decoded ${d.length} '
          'frames (manifest ${spec['frames']}); leading ${d.start}',
        );
        expect(
          wav.sampleRate,
          rate,
          reason:
              '$name: the capture is at ${wav.sampleRate} Hz, the file '
              'at $rate Hz; the window procedure counts frames of the '
              'file\'s own rate',
        );
        expect(wav.channels, spec['channels']);
        // Delay and padding trimmed: exactly the source's length.
        expect(d.length, spec['frames'], reason: '$name: exact frame count');
        expect(d.length, spec['frames_min'] ?? spec['frames']);

        final rms = wav.rmsDb(from: d.start, frames: d.length);
        expect(
          (rms - (spec['rms_db'] as num)).abs(),
          lessThanOrEqualTo(spec['rms_tolerance_db'] as num),
          reason: '$name: RMS $rms dB vs the source\'s ${spec['rms_db']}',
        );

        final lag = lagCorrelation(wav, align, base: d.start);
        // ignore: avoid_print
        print('DECODE $name: alignment $lag');
        expect(
          lag.bestLag,
          align['expected_lag'],
          reason:
              '$name: decoded ${lag.bestLag > 0 ? 'late' : 'early'} '
              'by ${lag.bestLag.abs()} frame(s); $lag',
        );
        expect(
          lag.bestCorrelation,
          greaterThanOrEqualTo(align['min_correlation'] as num),
          reason: '$name: correlation at the best lag; $lag',
        );
        // The second copy decodes the same as the first, at the same lag.
        final second = lagCorrelation(wav, align, base: d.next);
        expect(second.bestLag, align['expected_lag'], reason: 'second copy');
      });
    }
  });
}

class _Decoded {
  _Decoded(this.cap, this.start, this.next);
  final CapturedPcm cap;

  /// Capture frame where the first copy starts / the second copy starts.
  final int start;
  final int next;

  /// Frames the engine rendered for the first copy.
  int get length => next - start;
}

class _ToneFit {
  _ToneFit(this.correlation, this.levelErrorDb, this.lag);
  final double correlation;
  final double levelErrorDb;
  final int lag;
  @override
  String toString() =>
      'tone correlation ${correlation.toStringAsFixed(5)} at lag $lag, '
      'level error ${levelErrorDb.toStringAsFixed(3)} dB';
}

/// Fits the first channel of a resampled capture against the manifest's tone
/// (channel 0: 0.5 * sin(2 pi f i / rate)), searching +-64 frames of
/// resampler delay, over the middle of the file.
_ToneFit _resampledAgainstTone(
  Map<String, dynamic> spec,
  WavPcm wav,
  int start,
  int length,
) {
  final f = (spec['tone_hz'] as num).toDouble();
  final lo = length ~/ 10;
  final hi = length - length ~/ 10;
  var bestCorr = -2.0;
  var bestLag = 0;
  var bestLevel = 0.0;
  for (var lag = -64; lag <= 64; lag++) {
    var xy = 0.0, xx = 0.0, yy = 0.0;
    for (var i = lo; i < hi; i++) {
      final x = wav.samples[(start + i + lag) * wav.channels];
      final y = 0.5 * sin(2 * pi * f * i / wav.sampleRate);
      xy += x * y;
      xx += x * x;
      yy += y * y;
    }
    final c = xy / sqrt(xx * yy);
    if (c > bestCorr) {
      bestCorr = c;
      bestLag = lag;
      bestLevel = 10 * log(xx / yy) / ln10;
    }
  }
  return _ToneFit(bestCorr, bestLevel, bestLag);
}
