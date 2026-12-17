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
//
// Queue edits while A plays (spec owner decision 22: Play Next, Add to
// Queue, Move, Remove, Clear Queue), made through the app's queue controller
// on the real engine: the engine's queue and the controller's agree after
// the edits (the same next song in both), A plays straight through from its
// first mark and B joins it with no gap (B's mark is A's length after A's,
// and the source's join window is in the capture exactly once, where A's
// mark puts it), within [_editSlack] frames. An edit that changes the song
// after A makes the engine schedule A again from where it is (iOS) or
// re-seek it (Media3): the capture marks that start as A's, and on Android
// cuts back what the AudioTrack had not played, so a restart of A, a stretch
// of A played twice or skipped, or a silence, moves A's end off its mark
// and fails. Clear Queue must leave A untouched and stop after it.

import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:neupod/audio/neupod_player.dart';
import 'package:neupod/domain/playback/playback_modes.dart';
import 'package:neupod/domain/playback/queue_controller.dart';
import 'package:neupod/domain/playback/queue_item.dart';
import 'package:neupod/domain/playback/resume.dart';
import 'package:neupod_audio/neupod_audio.dart';

import 'support/edit_check.dart';
import 'support/engine_driver.dart';
import 'support/fixtures.dart';
import 'support/lag_correlation.dart';
import 'support/wav.dart';

const _pairs = [
  'gapless_flac',
  'gapless_mp3',
  'gapless_aac',
  'gapless_vorbis',
  'gapless_flac_long',
];

/// How far A's end may be from where its mark puts it after a queue edit,
/// in frames: a millisecond's rounding at most.
const _editSlack = 44;

/// The owner's interim limit (2026-12-17): a queue edit inside the iOS
/// engine's line-up window (the current song's last 10 s) reschedules the
/// song playing, and may leave up to two render cycles of silence, every
/// frame of it silent, until the two-player-node engine lands (HANDOFF,
/// "Open follow-ups", iOS queue edits). Never repeated or skipped audio, and
/// only on iOS, only in the window.
const _interimSilence = 2048;

/// How far behind Media3's position at an edit its re-seek may go on, in ms
/// (its playback position is updated about every 10 ms).
const _reseekSlackMs = 10;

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

  // iOS lines up what follows a long song only in its last 10 s (owner,
  // 2026-12-17): the join must stay exact when the window comes after a
  // seek, and under repeat one (the same song lined up again).
  group('the iOS line-up window keeps long songs gapless', () {
    bool sameAt(WavPcm wav, Map<String, dynamic> window, int at, int span) {
      final ch = [
        (window['ch0'] as List).cast<int>(),
        (window['ch1'] as List).cast<int>(),
      ];
      for (var i = 0; i < span; i++) {
        for (var c = 0; c < 2; c++) {
          if (wav.scaled(at + i, c, 16) != ch[c][i]) return false;
        }
      }
      return true;
    }

    testWidgets('after a seek into A, B still joins exactly', (tester) async {
      final p = pair('gapless_flac_long');
      final window = p['join_window'] as Map<String, dynamic>;
      final joinFrame = p['join_frame'] as int;
      final first = window['first_frame'] as int;
      const q = 'window-seek';
      const seekMs = 1000;
      final seekFrame = (p['rate_a'] as int) * seekMs ~/ 1000;
      final cap = await driver.undisturbed('window_seek', () async {
        return driver.capture('window_seek', () async {
          await audio.setRepeatMode(EngineRepeatMode.off);
          await audio.setQueue(q, [
            EngineItem(id: '$q:a', uri: await fixtures.uri(p['a'] as String)),
            EngineItem(id: '$q:b', uri: await fixtures.uri(p['b'] as String)),
          ]);
          await audio.play();
          await driver.reaches(q, (e) => e.isPlaying, reason: 'A playing');
          await audio.seekTo(seekMs);
          await driver.reaches(
            q,
            (e) => e.index == 1 && e.status == EngineStatus.ended,
            reason: 'B played out',
          );
        }, max: const Duration(seconds: 30));
      });
      final wav = cap.wav;
      final marks = cap.info.marks.map((m) => '${m.itemId}@${m.frame}');
      final seekMark = cap.info.marks.lastWhere((m) => m.itemId == '$q:a');
      final markB = cap.markOf('$q:b');
      // ignore: avoid_print
      print('WINDOW seek: marks $marks');
      expect(markB, isNotNull, reason: 'no mark for B: $marks');
      expect(
        markB! - seekMark.frame,
        joinFrame - seekFrame,
        reason: 'B must start where A ends after the seek. Marks: $marks',
      );
      expect(
        sameAt(wav, window, markB - (joinFrame - first), 256),
        isTrue,
        reason: 'the join window must be the source, at B\'s mark',
      );
    });

    testWidgets('repeat one: A is lined up again and restarts exactly', (
      tester,
    ) async {
      final p = pair('gapless_flac_long');
      final window = p['join_window'] as Map<String, dynamic>;
      final joinFrame = p['join_frame'] as int;
      final first = window['first_frame'] as int;
      const q = 'window-repeat';
      final cap = await driver.undisturbed('window_repeat', () async {
        return driver.capture('window_repeat', () async {
          await audio.setRepeatMode(EngineRepeatMode.one);
          await audio.setQueue(q, [
            EngineItem(id: '$q:a', uri: await fixtures.uri(p['a'] as String)),
          ]);
          await audio.play();
          final started = await driver.reaches(
            q,
            (e) => e.isPlaying,
            reason: 'A playing',
          );
          await driver.reaches(
            q,
            (e) => e.startCount > started.startCount,
            reason: 'A restarted by repeat one',
          );
          // A second into the second play, then stop.
          await Future<void>.delayed(const Duration(seconds: 1));
          await audio.setRepeatMode(EngineRepeatMode.off);
          await audio.clear();
        }, max: const Duration(seconds: 30));
      });
      final wav = cap.wav;
      final marks = cap.info.marks.map((m) => '${m.itemId}@${m.frame}');
      final aMarks = [
        for (final m in cap.info.marks)
          if (m.itemId == '$q:a') m.frame,
      ];
      // ignore: avoid_print
      print('WINDOW repeat one: marks $marks');
      expect(aMarks.length, greaterThanOrEqualTo(2), reason: '$marks');
      final again = aMarks[1];
      expect(
        again - aMarks[0],
        joinFrame,
        reason: 'A must start again where its length ends. Marks: $marks',
      );
      // A's last frames just before the restart, then A's first frames
      // again, sample for sample: no gap, nothing dropped or added.
      expect(
        sameAt(wav, window, again - (joinFrame - first), joinFrame - first),
        isTrue,
        reason: 'A\'s tail must end right at the restart',
      );
      for (var i = 0; i < 4096; i++) {
        for (var c = 0; c < 2; c++) {
          expect(
            wav.scaled(again + i, c, 16),
            wav.scaled(aMarks[0] + i, c, 16),
            reason: 'frame $i of the second A differs from the first',
          );
        }
      }
    });
  }, skip: !Platform.isIOS);

  group('queue edits while A plays keep the join', () {
    // On the file's one plugin instance (a new one would take the engine's
    // events from the driver); never disposed, which would unregister it.
    late final player = NeupodPlayer(audio);

    QueueItem item(String file, String id) =>
        QueueItem(id: id, uri: file, duration: const Duration(seconds: 1));

    int idOf(QueueController c, String trackId) =>
        c.upNext.entries.firstWhere((e) => e.track.id == trackId).id;

    /// Plays [start] from its first song (pair A) through a queue
    /// controller, makes [edits] while A plays (given B, to add), checks
    /// that the engine and the controller then both hold [left] (A first,
    /// playing, and what follows it next in both), lets the queue play out,
    /// and checks the capture: A played straight through from its first
    /// mark, with nothing repeated, skipped or silent, and, when B follows,
    /// B joined to it with no gap.
    Future<void> editedJoin(
      String name,
      List<String> start,
      Future<void> Function(QueueController c, QueueItem b) edits, {
      List<String> left = const ['A', 'B'],
      String pairName = 'gapless_flac',
    }) async {
      // The short pair's A (0.75 s) is all inside the iOS engine's line-up
      // window (its last 10 s), so an edit there reschedules A: the owner's
      // interim limit applies (_interimSilence). The long pair's edits come
      // before the window and must leave A untouched, as must Android's.
      final inWindow = Platform.isIOS && pairName == 'gapless_flac';
      final p = pair(pairName);
      final window = p['join_window'] as Map<String, dynamic>;
      final joinFrame = p['join_frame'] as int;
      final total = p['total_frames'] as int;
      final a = await fixtures.uri(p['a'] as String);
      final b = await fixtures.uri(p['b'] as String);
      final x = await fixtures.uri(pair('mismatch_flac')['a'] as String);
      final files = {'A': a, 'B': b, 'X': x};
      final (cap, idA, idB) = await untilUndisturbed(name, () async {
        final c = QueueController(
          player: player,
          settings: _Modes(),
          resume: _NoResume(),
          entropy: () => 1,
          nowMs: () => 0,
        );
        try {
          String? idA, idB;
          final cap = await driver.capture(name, () async {
            await c.play([for (final f in start) item(files[f]!, f)], 0);
            final q = player.queueId!;
            await driver.reaches(
              q,
              (e) => e.index == 0 && e.isPlaying,
              reason: 'A playing',
            );
            // A audibly under way (150 ms in), so the edit reschedules a song
            // that has sounded, from the middle (#215's re-review): an edit
            // made before the node renders anything only moves its start.
            final heard = Stopwatch()..start();
            while ((await audio.getState()).positionMs < 150) {
              if (heard.elapsed > const Duration(seconds: 5)) {
                fail('$name: A never got 150 ms in');
              }
              await Future<void>.delayed(const Duration(milliseconds: 10));
            }
            final took = Stopwatch()..start();
            await edits(c, item(b, 'B'));
            took.stop();
            final engine = await audio.getQueue();
            final want = [for (final f in left) files[f]];
            expect(
              [for (final i in engine.items) i.uri],
              want,
              reason: '$name: the engine\'s queue after the edits',
            );
            expect(
              engine.index,
              0,
              reason:
                  '$name: A still playing after the edits '
                  '(${took.elapsedMilliseconds} ms)',
            );
            expect(
              [for (final e in c.upNext.entries) e.track.uri],
              want,
              reason: '$name: the controller\'s queue after the edits',
            );
            final pq = c.session.queue;
            expect(pq.position, 0);
            expect(
              pq.peekAuto(),
              left.length > 1 ? pq.entryAt(1) : null,
              reason: '$name: the look-ahead is the engine\'s next',
            );
            idA = engine.items[0].id;
            if (left.length > 1) idB = engine.items[1].id;
            await driver.reaches(
              q,
              (e) =>
                  e.index == left.length - 1 && e.status == EngineStatus.ended,
              reason: '$name: the queue played out',
            );
          });
          return ((cap, idA!, idB), cap.info);
        } finally {
          await c.dispose();
        }
      }, reset: driver.reset);

      final wav = cap.wav;
      final markA = cap.markOf(idA);
      final markB = idB == null ? null : cap.markOf(idB);
      final marks = cap.info.marks.map((m) => '${m.itemId}@${m.frame}');
      expect(markA, isNotNull, reason: '$name: no capture mark for A');
      final first = window['first_frame'] as int;
      final len = window['length'] as int;
      final maxError = (window['max_abs_error'] ?? 0) as num;
      final ch = [
        (window['ch0'] as List).cast<int>(),
        (window['ch1'] as List).cast<int>(),
      ];
      // B's half of the window is only there when B follows.
      final span = idB == null ? joinFrame - first : len;
      bool matchesAt(int at) {
        for (var i = 0; i < span; i++) {
          for (var c = 0; c < 2; c++) {
            if ((wav.scaled(at + i, c, 16) - ch[c][i]).abs() > maxError) {
              return false;
            }
          }
        }
        return true;
      }

      // The join window (or A's tail), by its samples.
      final at = [
        for (var f = 0; f + span <= wav.frames; f++)
          if (matchesAt(f)) f,
      ];
      // Where A's first frame is, had it played straight through: A's first
      // mark, when nothing of it was repeated, skipped or held up by the
      // edit (an engine that restarted A, or replayed or dropped a stretch
      // of it, or left a silence, moves it).
      final base = at.length == 1 ? at.single - first : null;
      // ignore: avoid_print
      print(
        'EDIT $name: A at $markA, B at $markB, A-tail window at $at, '
        'base ${base ?? '-'} (base - A: '
        '${base == null ? '-' : base - markA!} frames), capture '
        '${wav.frames} frames; marks: $marks',
      );
      expect(
        at,
        hasLength(1),
        reason:
            '$name: A\'s last ${joinFrame - first} frames'
            '${idB == null ? '' : ', then B\'s first ${len - joinFrame + first}'}'
            ' must be in the capture exactly once (marks: $marks)',
      );
      // A sounded before the edit, so it starts at its first mark and plays
      // straight through from there: a restart of A, a stretch of it played
      // twice or skipped, or a silence, moves its end off that mark.
      final aStart = markA!;
      final aMarks = [
        for (final m in cap.info.marks)
          if (m.itemId == idA) m.frame,
      ];
      // ignore: avoid_print
      print(
        'EDIT $name: A marks $aMarks, cut backs ${cap.info.cutBacks}, '
        're-seek leads ${cap.info.reseekLeads} ms',
      );
      // A's end against its mark, and its silent frames against A's own
      // (support/edit_check.dart): within 44 frames, nothing of A skipped or
      // played twice, and no silence; so a skip next to as much silence
      // fails too. Only an in-window edit on iOS may leave a silence (the
      // owner's interim limit), every frame of it accounted for.
      final late = base! - aStart;
      final silent = silentFrames(
        (f, c) => wav.scaled(f, c, 16).round(),
        aStart,
        math.min(base + joinFrame, wav.frames),
      );
      final sweep = p['sweep'] as Map<String, dynamic>;
      final baselineSilent = sweepSilentFrames(
        f0: (sweep['f0'] as num).toDouble(),
        f1: (sweep['f1'] as num).toDouble(),
        total: sweep['total'] as int,
        rate: p['rate_a'] as int,
        frames: joinFrame,
      );
      // ignore: avoid_print
      print(
        'EDIT $name: A ends $late frames late, $silent silent frames in A '
        '(A itself has $baselineSilent)'
        '${inWindow ? ', in the line-up window' : ''}',
      );
      final verdict = editVerdict(
        late: late,
        silent: silent,
        baselineSilent: baselineSilent,
        slack: _editSlack,
        silenceAllowed: inWindow ? _interimSilence : 0,
      );
      expect(verdict, isNull, reason: '$name: $verdict. Marks: $marks');
      // A's tail is in the capture once: nothing of A played again later
      // (after B, or after it ended).
      final tail = joinFrame - first;
      var tails = 0;
      for (var f = 0; f + tail <= wav.frames; f++) {
        var same = true;
        for (var i = 0; i < tail && same; i++) {
          for (var c = 0; c < 2 && same; c++) {
            same = (wav.scaled(f + i, c, 16) - ch[c][i]).abs() <= maxError;
          }
        }
        if (same) tails++;
      }
      expect(tails, 1, reason: '$name: A\'s last $tail frames, $tails times');
      // Android: the capture was cut back at a re-seek by what the sink had
      // taken but the AudioTrack had not played: never more than its buffer
      // (Media3's PCM buffer is at most 750 ms) and one input buffer.
      final bound = (wav.sampleRate * 0.75).round() + 4096;
      for (final cut in cap.info.cutBacks ?? const <int>[]) {
        expect(
          cut,
          inInclusiveRange(0, bound),
          reason: '$name: a cut back of $cut frames (bound $bound)',
        );
      }
      // Android: each re-seek went on from where Media3 was at the edit or
      // later, never back to the start of A (a restart would be about minus
      // the edit's position, 150 ms or more). A few ms of its clock's update
      // are allowed.
      // One lead per re-seek, as many as the cut backs: a re-seek whose
      // position was not worked out is a failure, never an empty list.
      expect(
        (cap.info.reseekLeads ?? const <int>[]).length,
        (cap.info.cutBacks ?? const <int>[]).length,
        reason:
            '$name: re-seek leads ${cap.info.reseekLeads}, cut backs '
            '${cap.info.cutBacks}',
      );
      for (final lead in cap.info.reseekLeads ?? const <int>[]) {
        expect(
          lead,
          greaterThanOrEqualTo(-_reseekSlackMs),
          reason:
              '$name: a re-seek went on $lead ms from where it was at the '
              'edit',
        );
      }
      if (idB != null) {
        expect(markB, isNotNull, reason: '$name: no capture mark for B');
        if (inWindow && late > _editSlack) {
          // B is heard where A ends. After an interim silence in A (checked
          // above to be silence only) the iOS capture places a song
          // scheduled again at the node time asked for, so a start a cycle
          // late puts the marks after it early by up to that silence.
          expect(
            markB! - base - joinFrame,
            inInclusiveRange(-_editSlack - late, _editSlack),
            reason:
                '$name: B must start where A ends, ${markB - base} frames '
                'after where A\'s first frame is, not $joinFrame. '
                'Marks: $marks',
          );
        } else {
          expect(
            (markB! - aStart - joinFrame).abs(),
            lessThanOrEqualTo(_editSlack),
            reason:
                '$name: B must start where A\'s length ends, '
                '${markB - aStart} frames after A\'s start, not $joinFrame. '
                'Marks: $marks',
          );
        }
        expect(
          wav.frames - base,
          greaterThanOrEqualTo(total - _editSlack),
          reason:
              '$name: the capture holds ${wav.frames - base} frames of the '
              'pair after A\'s start, the whole signal is $total',
        );
        final step =
            wav.scaled(base + joinFrame, 0, 16) -
            wav.scaled(base + joinFrame - 1, 0, 16);
        expect(step.round(), p['join_step_ch0'], reason: '$name: join step');
      } else {
        expect(
          wav.frames - base,
          greaterThanOrEqualTo(joinFrame - _editSlack),
          reason: '$name: A must play to its end',
        );
      }
    }

    testWidgets('Play Next B, then remove the song after it', (tester) async {
      await editedJoin('edit_play_next', ['A', 'X'], (c, b) async {
        await c.playNext([b]);
        await c.remove(idOf(c, 'X'));
      });
    });

    testWidgets('move B up to play next, remove the song between', (
      tester,
    ) async {
      await editedJoin('edit_move', ['A', 'X', 'B'], (c, b) async {
        await c.move(idOf(c, 'B'));
        await c.remove(idOf(c, 'X'));
      });
    });

    testWidgets('Add to Queue on the last song', (tester) async {
      await editedJoin('edit_add', ['A'], (c, b) async {
        await c.addToQueue([b]);
      });
    });

    testWidgets('Clear Queue: A plays on untouched to its end, then stops', (
      tester,
    ) async {
      await editedJoin(
        'edit_clear',
        ['A', 'X', 'B', 'X'],
        (c, b) => c.clearAfterCurrent(),
        left: const ['A'],
      );
    });

    // The same edits 150 ms into a 12.5 s A: before the iOS engine lines up
    // what follows (A's last 10 s), so nothing touches A on either
    // platform. Zero silence, 44 frames.
    testWidgets('long A: Play Next B, then remove the song after it', (
      tester,
    ) async {
      await editedJoin('long_play_next', ['A', 'X'], (c, b) async {
        await c.playNext([b]);
        await c.remove(idOf(c, 'X'));
      }, pairName: 'gapless_flac_long');
    });

    testWidgets('long A: move B up to play next, remove the song between', (
      tester,
    ) async {
      await editedJoin('long_move', ['A', 'X', 'B'], (c, b) async {
        await c.move(idOf(c, 'B'));
        await c.remove(idOf(c, 'X'));
      }, pairName: 'gapless_flac_long');
    });

    testWidgets('long A: Add to Queue on the last song', (tester) async {
      await editedJoin('long_add', ['A'], (c, b) async {
        await c.addToQueue([b]);
      }, pairName: 'gapless_flac_long');
    });

    testWidgets('long A: Clear Queue, A plays on untouched, then stops', (
      tester,
    ) async {
      await editedJoin(
        'long_clear',
        ['A', 'X', 'B', 'X'],
        (c, b) => c.clearAfterCurrent(),
        left: const ['A'],
        pairName: 'gapless_flac_long',
      );
    });
  });
}

/// The saved modes, in memory: shuffle off, repeat off, gapless on.
final class _Modes implements PlaybackSettingsStore {
  PlaybackModes _modes = PlaybackModes.defaults;

  @override
  Future<PlaybackModes> load() async => _modes;

  @override
  Future<void> save(PlaybackModes modes) async => _modes = modes;
}

/// No resume record (not under test here).
final class _NoResume implements ResumeStore {
  @override
  Future<(ResumeQueue?, ResumePlace?)> load() async => (null, null);

  @override
  Future<void> saveQueue(ResumeQueue queue) async {}

  @override
  Future<void> savePlace(ResumePlace place) async {}

  @override
  Future<void> clear() async {}
}
