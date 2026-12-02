// SPDX-License-Identifier: MPL-2.0

// Gapless joins on the real engines (docs/app/README.md, "Playback" and "How
// it is tested": the join measured on a generated two-track fixture). Each
// pair in integration_test/assets/audio/manifest.json is one sweep cut in
// two at a rising zero crossing; played as a two-entry queue with gapless on
// and captured, the capture must be that sweep again, whole.
//
// The join is located by the capture's marks: track A starts at the mark of
// entry A, track B at the mark of entry B. Required, from the fixtures'
// README:
//  - frame offset 0: B's mark is exactly `join_frame` frames after A's mark
//    (A rendered at its exact length, delay and padding trimmed), and the
//    best correlation lag over the join window is the expected 0;
//  - lossless (FLAC): the window equals the source samples exactly
//    (`max_abs_error` 0), at lag 0, and so there is no dropped or added
//    frame at the join (the step there is `join_step_ch0`);
//  - lossy (MP3, AAC, Vorbis): the window's correlation at lag 0 is at
//    least `min_correlation`, and lag 0 is the best of -16 .. +16.
// The mismatched pair (44.1 kHz then 48 kHz, `gapless: false`) may have a
// gap, but both tracks must play, in order, to their ends.
//
// A play during which the output dropped out (an audio overload, see
// EngineDriver.undisturbed) is not measured: the pair is played again, up
// to three times. A play without a dropout is checked as above.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:neupod_audio/neupod_audio.dart';

import 'support/engine_driver.dart';
import 'support/fixtures.dart';
import 'support/lag_correlation.dart';

const _pairs = ['gapless_flac', 'gapless_mp3', 'gapless_aac', 'gapless_vorbis'];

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

  setUpAll(() async {
    fixtures = await AudioFixtures.load();
    // XCTest's own start inside the app stands the main thread still for
    // up to about 2 s (as alac_flac_test.dart waits it out).
    // ignore: avoid_print
    if (Platform.isIOS) print(await afterXcTestStarted(audio));
  });
  setUp(driver.reset);
  tearDownAll(driver.reset);

  Map<String, dynamic> pair(String name) =>
      fixtures.pairs.firstWhere((p) => p['name'] == name);

  test('the pair list covers the manifest', () {
    final gapless = [
      for (final p in fixtures.pairs)
        if (p['gapless'] == true) p['name'] as String,
    ];
    expect(_pairs, unorderedEquals(gapless));
  });

  for (final name in _pairs) {
    testWidgets('$name joins with frame offset 0 and no gap', (tester) async {
      final p = pair(name);
      final window = p['join_window'] as Map<String, dynamic>;
      final joinFrame = p['join_frame'] as int;
      final total = p['total_frames'] as int;
      final lossless = p['format'] == 'FLAC';
      final q = 'join-$name';
      final a = await fixtures.uri(p['a'] as String);
      final b = await fixtures.uri(p['b'] as String);
      final cap = await driver.undisturbed(
        name,
        () => driver.playToEnd(q, [
          EngineItem(id: '$q:a', uri: a),
          EngineItem(id: '$q:b', uri: b),
        ]),
      );
      final wav = cap.wav;
      final markA = cap.markOf('$q:a');
      final markB = cap.markOf('$q:b');
      expect(
        markA,
        isNotNull,
        reason:
            '$name: no capture mark for track A '
            '(marks: ${cap.info.marks.map((m) => '${m.itemId}@${m.frame}')})',
      );
      expect(markB, isNotNull, reason: '$name: no capture mark for track B');
      // ignore: avoid_print
      print(
        'JOIN $name: capture ${wav.sampleRate} Hz ${wav.channels} ch, '
        '${wav.frames} frames; A at $markA, B at $markB '
        '(join_frame $joinFrame)',
      );
      expect(
        wav.sampleRate,
        p['rate_a'],
        reason:
            '$name: capture rate (the join window counts frames of the '
            'file\'s own rate)',
      );

      // Frame offset 0: B starts exactly where A's exact length ends.
      expect(
        markB! - markA!,
        joinFrame,
        reason:
            '$name: B starts ${markB - markA - joinFrame} frame(s) '
            'away from the join frame (positive: a gap or A padded; '
            'negative: A cut short or overlap)',
      );
      // Nothing dropped at the end either.
      expect(
        wav.frames - markA,
        greaterThanOrEqualTo(total),
        reason:
            '$name: the capture holds ${wav.frames - markA} frames from '
            'A, the whole signal is $total',
      );

      // Lossy pairs: alignment by correlation. The lossless pair's window
      // has no lag fields; its exact-sample check below covers it.
      if (!lossless) {
        final lag = lagCorrelation(wav, window, base: markA);
        // ignore: avoid_print
        print('JOIN $name: window $lag');
        expect(
          lag.bestLag,
          window['expected_lag'],
          reason:
              '$name: the join window is ${lag.bestLag} frame(s) off; '
              '$lag',
        );
        expect(
          lag.bestCorrelation,
          greaterThanOrEqualTo(window['min_correlation'] as num),
          reason: '$name: correlation at the join; $lag',
        );
      }

      if (lossless) {
        // Every sample of the window equals the source: max_abs_error 0.
        final first = window['first_frame'] as int;
        final len = window['length'] as int;
        final ch = [
          (window['ch0'] as List).cast<int>(),
          (window['ch1'] as List).cast<int>(),
        ];
        var worst = 0.0;
        var firstBad = -1;
        for (var i = 0; i < len; i++) {
          for (var c = 0; c < 2; c++) {
            final e = (wav.scaled(markA + first + i, c, 16) - ch[c][i]).abs();
            if (e > worst) worst = e;
            if (e > ((window['max_abs_error'] ?? 0) as num) && firstBad < 0) {
              firstBad = first + i;
            }
          }
        }
        expect(
          worst,
          window['max_abs_error'] ?? 0,
          reason:
              '$name: lossless join window must equal the source; '
              'worst sample error $worst, first bad frame $firstBad',
        );
        // The step across the join is the source's own (no dropped or added
        // frame): A's last frame to B's first.
        final step =
            wav.scaled(markA + joinFrame, 0, 16) -
            wav.scaled(markA + joinFrame - 1, 0, 16);
        expect(step.round(), p['join_step_ch0'], reason: '$name: join step');
      }
    });
  }

  testWidgets('mismatch_flac plays both tracks in order to their ends', (
    tester,
  ) async {
    final p = pair('mismatch_flac');
    expect(p['gapless'], false);
    const q = 'join-mismatch';
    await audio.setQueue(q, [
      EngineItem(id: '$q:a', uri: await fixtures.uri(p['a'] as String)),
      EngineItem(id: '$q:b', uri: await fixtures.uri(p['b'] as String)),
    ]);
    final log = EventLog(audio, q);
    try {
      await audio.play();
      final ended = await driver.reaches(
        q,
        (e) => e.status == EngineStatus.ended,
        reason: 'both tracks played to the end',
      );
      expect(ended.index, 1, reason: 'ended on the second track');
      expect(ended.errorMessage, isNull);
      expect(log.indexes, [0, 1], reason: 'A played, then B');
      final starts = log.events.map((e) => e.startCount).toSet();
      expect(
        starts.length,
        greaterThanOrEqualTo(2),
        reason: 'B started (a start counted after A started)',
      );
      // What the engine said it decoded, for the record.
      final rates = {
        for (final e in log.events)
          if (e.format?.sampleRate != null) e.index: e.format!.sampleRate,
      };
      // ignore: avoid_print
      print('MISMATCH decoded rates by index: $rates');
      if (rates.containsKey(0) && rates.containsKey(1)) {
        expect(rates[0], p['rate_a']);
        expect(rates[1], p['rate_b']);
      }
    } finally {
      await log.close();
    }
  });
}
