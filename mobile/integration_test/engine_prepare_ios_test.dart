// SPDX-License-Identifier: MPL-2.0

// The iOS engine's off-main prepare at a gapless join (decision 0015) and
// the ALAC files its open-time check must accept (decision 0016).
//
// At a join the engine opens and prepares the entry after the new current
// one on a queue, and schedules it back on the main actor only if nothing
// changed meanwhile (AudioEngine.scheduleNext). Debug hooks
// (`NeupodAudio.debugEngine`): `delayPrepare:<ms>` makes every join take
// that path (short entries too) and holds the result back that long;
// `prepareStats` counts prepares started, scheduled and dropped;
// `liveOggFeeds` counts the Ogg decoders' feeds alive.
//
// - Ogg joins prepared off main are frame-exact: a Vorbis A, B, A queue and
//   an Opus track under repeat one start each entry exactly its length after
//   the one before, and the repeat is the first play again, sample for
//   sample.
// - A prepare overtaken by a command (Next, a seek, repeat one, gapless off,
//   a new queue, a media services reset) is dropped: the command's outcome
//   stands, the start count moves as the command says, and the stale entry
//   never plays. With a WAV and with an Opus file as that entry.
// - A prepare still out when the current entry ends: the follower plays
//   once, by an ordinary load, and the late result is dropped.
// - Every Ogg feed is gone after clear().
// - 32-bit and 5.1 ALAC (three packets each) open and play to their end.
//
// A capture whose output dropped out (an audio overload) is set up again
// (EngineDriver.undisturbed). iOS only (the name holds `_ios_`).

import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:neupod_audio/neupod_audio.dart';

import 'support/engine_driver.dart';
import 'support/fixtures.dart';

/// The engine's off-main prepare counts (debugEngine `prepareStats`).
typedef Stats = ({
  int started,
  int scheduled,
  int dropped,
  List<String> reasons,
  String line,
});

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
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
    // An untimed warm-up: the first Ogg open of a run (the Xiph decoders,
    // unoptimised in a debug build, on a simulator just booted) is the
    // slowest, and the first case's join has 0.75 s to prepare in.
    const q = 'prep-warm-up';
    await driver.reset();
    await driver.playToEnd(q, [
      EngineItem(id: '$q:a', uri: await fixtures.uri('gapless_vorbis_a.ogg')),
      EngineItem(id: '$q:o', uri: await fixtures.uri('opus_48k_st.opus')),
    ]);
    await audio.debugEngine('prepareStats');
    // And XCTest's own start inside the app, which stands the main thread
    // still for up to about 2 s, before any timed step (the holds and
    // waits below are set against the track's own length), as
    // alac_flac_test.dart does.
    // ignore: avoid_print
    print(await afterXcTestStarted(audio));
  });
  setUp(driver.reset);
  tearDownAll(driver.reset);

  /// The off-main prepare counts since the last call (then zeroed), with
  /// each drop's reason and the engine's line as it gave it.
  Future<Stats> stats() async {
    final line = await audio.debugEngine('prepareStats');
    final v = RegExp(
      r'offMain (\d+) scheduled (\d+) dropped (\d+) reasons \[([a-z,]*)\]',
    ).firstMatch(line)!;
    // ignore: avoid_print
    print('PREPARE $line');
    return (
      started: int.parse(v[1]!),
      scheduled: int.parse(v[2]!),
      dropped: int.parse(v[3]!),
      reasons: v[4]!.isEmpty ? const <String>[] : v[4]!.split(','),
      line: line,
    );
  }

  /// Runs [attempt] (a captured play whose joins must be prepared off main;
  /// it returns the capture and the prepare counts) until no prepare was
  /// dropped late or stale, and returns that capture and those counts; at most
  /// [maxAttempts] times. A prepare dropped as `late` (it came back within
  /// 100 ms of the current entry's end: a loaded simulator, the 0.75 s
  /// fixtures) or `stale` (the system stopped the engine, which reloads)
  /// means the off-main join was not what played, so the case is set up
  /// again, as for an output dropout ([EngineDriver.undisturbed], which
  /// each attempt also runs under). Any other outcome is returned for the
  /// caller's checks, so a prepare dropped as `changed` (nothing changed in
  /// these cases: an engine bug) fails them.
  Future<(CapturedPcm, Stats)> preparedOffMain(
    String what,
    Future<(CapturedPcm, Stats)> Function() attempt,
  ) async {
    final seen = <String>[];
    for (var i = 1; i <= maxAttempts; i++) {
      late Stats s;
      final cap = await driver.undisturbed(what, () async {
        final (c, st) = await attempt();
        s = st;
        return c;
      });
      final environmental =
          s.reasons.isNotEmpty &&
          s.reasons.every((r) => r == 'late' || r == 'stale');
      if (!environmental) return (cap, s);
      final line = 'attempt $i of $maxAttempts: ${s.line}';
      // ignore: avoid_print
      print('PREPARE DROPPED $what: $line; setting the case up again');
      seen.add(line);
      await driver.reset();
    }
    throw StateError(
      '$what: the off-main prepare was dropped in every attempt: '
      '${seen.join('; ')}',
    );
  }

  List<int> marksOf(CapturedPcm cap, String id) => [
    for (final m in cap.info.marks)
      if (m.itemId == id) m.frame,
  ];

  /// The first of [frames] frames of [cap] from [b] that differs from the
  /// same frame from [a] (by over 1e-6), or -1.
  int firstOff(CapturedPcm cap, int a, int b, int frames) {
    final s = cap.wav.samples;
    final ch = cap.wav.channels;
    for (var i = 0; i < frames * ch; i++) {
      if ((s[a * ch + i] - s[b * ch + i]).abs() > 1e-6) return i ~/ ch;
    }
    return -1;
  }

  /// Largest sample difference between [frames] frames of [cap] from [a]
  /// and from [b].
  double maxDiff(CapturedPcm cap, int a, int b, int frames) {
    final s = cap.wav.samples;
    final ch = cap.wav.channels;
    var worst = 0.0;
    for (var i = 0; i < frames * ch; i++) {
      final d = (s[a * ch + i] - s[b * ch + i]).abs();
      if (d > worst) worst = d;
    }
    return worst;
  }

  /// That no Ogg feed is left, within 3 s of a clear().
  Future<void> noOggFeedsLeft(String what) async {
    await audio.clear();
    var live = '';
    final deadline = DateTime.now().add(const Duration(seconds: 3));
    while (DateTime.now().isBefore(deadline)) {
      live = await audio.debugEngine('liveOggFeeds');
      if (live == '0') return;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    fail('$what: $live Ogg feed(s) still alive 3 s after clear()');
  }

  group('Ogg joins prepared off the main thread', () {
    testWidgets('Vorbis A, B, A: each starts exactly its length after the '
        'last, and the second A is the first again', (tester) async {
      const q = 'prep-vorbis';
      final a = await fixtures.uri('gapless_vorbis_a.ogg');
      final b = await fixtures.uri('gapless_vorbis_b.ogg');
      final lengthA = fixtures.file('gapless_vorbis_a.ogg')['frames'] as int;
      final lengthB = fixtures.file('gapless_vorbis_b.ogg')['frames'] as int;
      final (cap, seen) = await preparedOffMain(q, () async {
        await stats();
        // The fixtures are under the 1 s below which a join prepares on the
        // main thread: force the off-main path (no delay).
        await audio.debugEngine('delayPrepare:0');
        final c = await driver.playToEnd(q, [
          EngineItem(id: '$q:a1', uri: a),
          EngineItem(id: '$q:b', uri: b),
          EngineItem(id: '$q:a2', uri: a),
        ]);
        return (c, await stats());
      });
      expect(seen.started, 1, reason: 'the join into B prepares the second A');
      expect(seen.scheduled, 1, reason: '$seen');
      expect(seen.dropped, 0, reason: '$seen');
      final a1 = marksOf(cap, '$q:a1');
      final mb = marksOf(cap, '$q:b');
      final a2 = marksOf(cap, '$q:a2');
      expect([a1.length, mb.length, a2.length], [1, 1, 1]);
      expect(mb.single - a1.single, lengthA, reason: 'A to B');
      expect(a2.single - mb.single, lengthB, reason: 'B to the second A');
      expect(cap.wav.frames - a2.single, greaterThanOrEqualTo(lengthA));
      final diff = maxDiff(cap, a1.single, a2.single, lengthA);
      expect(
        diff,
        lessThanOrEqualTo(1e-6),
        reason: 'the second A is the first, sample for sample',
      );
    });

    testWidgets('Opus under repeat one: each round starts 48000 frames after '
        'the last, the same samples', (tester) async {
      const q = 'prep-opus-one';
      const name = 'opus_48k_st.opus';
      final uri = await fixtures.uri(name);
      final length = fixtures.file(name)['frames'] as int;
      final (cap, seen) = await preparedOffMain(q, () async {
        await stats();
        late Stats s;
        // No hook: 48000 frames at 48 kHz is the 1 s from which a join
        // prepares off the main thread.
        final c = await driver.capture(q, () async {
          await audio.setRepeatMode(EngineRepeatMode.one);
          await audio.setQueue(q, [EngineItem(id: '$q:o', uri: uri)]);
          await audio.play();
          final first = await driver.reaches(q, (e) => e.isPlaying);
          await driver.reaches(
            q,
            (e) => e.startCount >= first.startCount + 2,
            reason: 'the third round started',
          );
          await Future<void>.delayed(const Duration(milliseconds: 500));
          s = await stats();
        });
        // Cleared once the capture has stopped, with round 3 still
        // playing: clear() stops the node, then the engine, and a render
        // cycle between the two would put silence at the end of round 3
        // in the file: the likely cause of one CI failure (0.4996 off round
        // 1, no dropout). If it comes back, the reason names the frame.
        await audio.clear();
        return (c, s);
      });
      expect(seen.scheduled, greaterThanOrEqualTo(1), reason: '$seen');
      expect(seen.dropped, 0, reason: '$seen');
      final m = marksOf(cap, '$q:o');
      expect(m.length, greaterThanOrEqualTo(3), reason: 'marks $m');
      expect(m[1] - m[0], length, reason: 'round 1 to 2');
      expect(m[2] - m[1], length, reason: 'round 2 to 3 (prepared off main)');
      expect(maxDiff(cap, m[0], m[1], length), lessThanOrEqualTo(1e-6));
      final third = min(length, cap.wav.frames - m[2]);
      expect(third, greaterThanOrEqualTo(12000), reason: 'captured of round 3');
      expect(
        maxDiff(cap, m[0], m[2], third),
        lessThanOrEqualTo(1e-6),
        reason:
            'round 3 is round 1; first frame off: '
            '${firstOff(cap, m[0], m[2], third)} of $third captured',
      );
      await noOggFeedsLeft(q);
    });
  });

  group('a prepare overtaken by a command is dropped', () {
    // a (0.4 s), b (3 s; 2 s for gapless off), c (0.4 s, or the 1 s Opus
    // fixture); the join into b prepares c off main and holds it back
    // 800 ms. Right after the join, one command; then the outcome is checked
    // and c must play only as the command says.
    for (final opus in [false, true]) {
      final kind = opus ? 'Opus' : 'WAV';
      Future<List<EngineItem>> queue(String q, {double b = 3.0}) async => [
        EngineItem(
          id: '$q:a',
          uri: await _wav('prep_a', 0.4, rate: opus ? 48000 : 44100),
        ),
        EngineItem(
          id: '$q:b',
          uri: await _wav(
            b == 3.0 ? 'prep_b' : 'prep_b_$b',
            b,
            rate: opus ? 48000 : 44100,
          ),
        ),
        EngineItem(
          id: '$q:c',
          uri: opus
              ? await fixtures.uri('opus_48k_st.opus')
              : await _wav('prep_c', 0.4, rate: 44100),
        ),
      ];

      /// Plays [q] from a to the join into b, with the prepare of c held
      /// back, then runs [command]; returns the start count at the join.
      Future<int> toTheJoin(
        String q, {
        int delayMs = 800,
        double b = 3.0,
      }) async {
        await stats();
        await audio.debugEngine('delayPrepare:$delayMs');
        await audio.setQueue(q, await queue(q, b: b));
        await audio.play();
        final atB = await driver.reaches(
          q,
          (e) => e.index == 1 && e.isPlaying,
          reason: 'joined into b',
        );
        return atB.startCount;
      }

      Future<void> droppedOnce(String what, {String? reason}) async {
        final s = await stats();
        if (reason != null) expect(s.reasons, [reason], reason: '$what: $s');
        expect(s.started, 1, reason: '$what: $s');
        expect(
          s.scheduled,
          0,
          reason:
              '$what: the held-back c is never '
              'scheduled; $s',
        );
        expect(s.dropped, 1, reason: '$what: $s');
      }

      testWidgets('$kind c: Next', (tester) async {
        const q = 'prep-next';
        late int atJoin;
        late EngineEvent end;
        final cap = await driver.undisturbed(q, () async {
          final cap = await driver.capture(q, () async {
            atJoin = await toTheJoin(q);
            await audio.skipToNext();
            end = await driver.reaches(
              q,
              (e) => e.status == EngineStatus.ended,
              reason: 'ended',
            );
          });
          // The prepare held 800 ms comes back within this attempt
          // (not the next attempt or test), with the capture stopped:
          // the engine held at the end renders no more under it.
          await Future<void>.delayed(const Duration(milliseconds: 900));
          return cap;
        });
        await droppedOnce('Next');
        expect(end.index, 2);
        expect(end.startCount, atJoin + 1, reason: 'Next started c');
        expect(marksOf(cap, '$q:c').length, 1, reason: '${cap.info.marks}');
        if (opus) await noOggFeedsLeft('$kind Next');
      });

      testWidgets('$kind c: a seek', (tester) async {
        const q = 'prep-seek';
        late int atJoin;
        late EngineEvent end;
        final cap = await driver.undisturbed(q, () async {
          final cap = await driver.capture(q, () async {
            atJoin = await toTheJoin(q);
            await audio.seekTo(2400);
            end = await driver.reaches(
              q,
              (e) => e.status == EngineStatus.ended,
              reason: 'ended',
            );
          });
          // The prepare held 800 ms comes back within this attempt
          // (not the next attempt or test), with the capture stopped:
          // the engine held at the end renders no more under it.
          await Future<void>.delayed(const Duration(milliseconds: 900));
          return cap;
        });
        await droppedOnce('seek');
        expect(end.index, 2);
        expect(
          end.startCount,
          atJoin + 1,
          reason:
              'the seek starts nothing; '
              'the join into c does',
        );
        expect(marksOf(cap, '$q:c').length, 1, reason: '${cap.info.marks}');
        if (opus) await noOggFeedsLeft('$kind seek');
      });

      testWidgets('$kind c: repeat one', (tester) async {
        const q = 'prep-one';
        late int atJoin;
        late EngineEvent held;
        late EngineEvent restarted;
        late Stats s;
        late Stats afterRestart;
        final cap = await driver.undisturbed(
          q,
          () => driver.capture(q, () async {
            atJoin = await toTheJoin(q);
            await audio.setRepeatMode(EngineRepeatMode.one);
            // Past the 800 ms hold, before b's 3 s end.
            await Future<void>.delayed(const Duration(milliseconds: 1300));
            held = await audio.getState();
            s = await stats();
            restarted = await driver.reaches(
              q,
              (e) => e.startCount > atJoin,
              reason: 'b restarted',
            );
            // The restart is a join too: it prepares the next round of b
            // off main, held back 800 ms. Wait for it to come back, so it
            // is counted here and not by the next test, then clear.
            await Future<void>.delayed(const Duration(milliseconds: 1100));
            afterRestart = await stats();
            await audio.clear();
          }),
        );
        expect(s.started, 1, reason: '$s');
        expect(s.scheduled, 0, reason: '$s');
        expect(s.dropped, 1, reason: '$s');
        expect(afterRestart.started, 1, reason: 'the restart\'s prepare');
        expect(
          afterRestart.scheduled,
          1,
          reason: 'the next round of b, scheduled while b plays; $afterRestart',
        );
        expect(afterRestart.dropped, 0, reason: '$afterRestart');
        expect(held.index, 1);
        expect(held.repeatMode, EngineRepeatMode.one);
        expect(held.startCount, atJoin);
        expect(restarted.index, 1);
        expect(restarted.startCount, atJoin + 1);
        expect(marksOf(cap, '$q:c'), isEmpty, reason: '${cap.info.marks}');
        expect(marksOf(cap, '$q:b').length, 2, reason: '${cap.info.marks}');
        if (opus) await noOggFeedsLeft('$kind repeat one');
      });

      testWidgets('$kind c: gapless off', (tester) async {
        const q = 'prep-gapless-off';
        late int atJoin;
        late EngineEvent end;
        final cap = await driver.undisturbed(q, () async {
          final cap = await driver.capture(q, () async {
            // A 2 s b: the held prepare is back 0.8 s in (and dropped as
            // "changed": no follower is wanted), and the play an overload
            // can disturb is 1 s shorter (4.4 s with the Opus c).
            atJoin = await toTheJoin(q, b: 2.0);
            await audio.setGapless(false);
            end = await driver.reaches(
              q,
              (e) => e.status == EngineStatus.ended,
              reason: 'ended',
            );
          });
          // The prepare held 800 ms comes back within this attempt
          // (not the next attempt or test), with the capture stopped:
          // the engine held at the end renders no more under it.
          await Future<void>.delayed(const Duration(milliseconds: 900));
          return cap;
        });
        await droppedOnce('gapless off', reason: 'changed');
        expect(end.index, 2);
        expect(end.startCount, atJoin + 1, reason: 'c loaded once at b\'s end');
        expect(marksOf(cap, '$q:c').length, 1, reason: '${cap.info.marks}');
        if (opus) await noOggFeedsLeft('$kind gapless off');
      });

      testWidgets('$kind c: a new queue', (tester) async {
        const q = 'prep-setqueue';
        const q2 = 'prep-setqueue-2';
        late int atJoin;
        late EngineEvent end;
        final cap = await driver.undisturbed(q, () async {
          final cap = await driver.capture(q, () async {
            atJoin = await toTheJoin(q);
            await audio.setQueue(q2, [
              EngineItem(id: '$q2:d', uri: await _wav('prep_d', 0.4)),
            ]);
            await audio.play();
            end = await driver.reaches(
              q2,
              (e) => e.status == EngineStatus.ended,
              reason: 'the new queue ended',
            );
          });
          // The prepare held 800 ms comes back within this attempt
          // (not the next attempt or test), with the capture stopped:
          // the engine held at the end renders no more under it.
          await Future<void>.delayed(const Duration(milliseconds: 900));
          return cap;
        });
        await droppedOnce('a new queue');
        expect(end.queueId, q2);
        expect(end.startCount, atJoin + 1, reason: 'the new queue\'s start');
        expect(marksOf(cap, '$q:c'), isEmpty, reason: '${cap.info.marks}');
        expect(marksOf(cap, '$q2:d').length, 1, reason: '${cap.info.marks}');
        if (opus) await noOggFeedsLeft('$kind new queue');
      });

      testWidgets('$kind c: a media services reset', (tester) async {
        // The reset stops a capture (every engine object is rebuilt), so
        // this case is checked by its events.
        const q = 'prep-reset';
        final starts = <int>[];
        final indexes = <int>[];
        final sub = audio.events.listen((e) {
          if (e.queueId != q) return;
          if (starts.isEmpty || starts.last != e.startCount) {
            starts.add(e.startCount);
          }
          if (e.index != null && (indexes.isEmpty || indexes.last != e.index)) {
            indexes.add(e.index!);
          }
        });
        try {
          final atJoin = await toTheJoin(q);
          await audio.debugEngine('mediaServicesReset');
          final end = await driver.reaches(
            q,
            (e) => e.status == EngineStatus.ended,
            reason: 'ended',
          );
          await Future<void>.delayed(const Duration(milliseconds: 900));
          await droppedOnce('media services reset');
          expect(end.index, 2);
          expect(end.startCount, atJoin + 1, reason: 'starts seen $starts');
          expect(indexes, [0, 1, 2], reason: 'c reached once');
          if (opus) await noOggFeedsLeft('$kind reset');
        } finally {
          await sub.cancel();
        }
      });

      testWidgets('$kind c: b ends before the prepare is back: c plays once, '
          'by an ordinary load', (tester) async {
        const q = 'prep-late';
        late EngineEvent atA;
        late EngineEvent end;
        final cap = await driver.undisturbed(
          q,
          () => driver.capture(q, () async {
            await stats();
            await audio.debugEngine('delayPrepare:1000');
            final rate = opus ? 48000 : 44100;
            await audio.setQueue(q, [
              EngineItem(
                id: '$q:a',
                uri: await _wav('late_a', 0.4, rate: rate),
              ),
              EngineItem(
                id: '$q:b',
                uri: await _wav('late_b', 0.3, rate: rate),
              ),
              EngineItem(
                id: '$q:c',
                uri: opus
                    ? await fixtures.uri('opus_48k_st.opus')
                    : await _wav('late_c', 0.4, rate: rate),
              ),
            ]);
            await audio.play();
            atA = await driver.reaches(q, (e) => e.index == 0 && e.isPlaying);
            end = await driver.reaches(
              q,
              (e) => e.status == EngineStatus.ended,
              reason: 'ended',
            );
            // Past the 1 s hold: the late result has come back.
            await Future<void>.delayed(const Duration(milliseconds: 1200));
          }),
        );
        await droppedOnce('late');
        expect(end.index, 2);
        expect(
          end.startCount,
          atA.startCount + 2,
          reason:
              'b by the join, '
              'c by the load',
        );
        expect(marksOf(cap, '$q:c').length, 1, reason: '${cap.info.marks}');
        if (opus) await noOggFeedsLeft('$kind late');
      });
    }
  });

  group('ALAC the open-time check accepts', () {
    for (final (name, channels, bits) in [
      ('alac32_48k_st.m4a', 2, 32),
      ('alac24_48k_51.m4a', 6, 24),
    ]) {
      testWidgets('$name opens and plays to its end', (tester) async {
        final data = await rootBundle.load(
          'integration_test/assets/alac_ios/$name',
        );
        final file = File('${Directory.systemTemp.path}/neupod_alac_ios/$name');
        await file.parent.create(recursive: true);
        await file.writeAsBytes(
          data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
          flush: true,
        );
        final q = 'alac-ios-$name';
        await audio.setQueue(q, [EngineItem(id: q, uri: file.uri.toString())]);
        await audio.play();
        final playing = await driver.reaches(
          q,
          (e) => e.isPlaying || e.errorMessage != null,
          reason: 'playing',
        );
        expect(playing.errorMessage, isNull);
        expect(playing.format?.codec, 'alac');
        expect(playing.format?.sampleRate, 48000);
        expect(playing.format?.channelCount, channels);
        expect(playing.format?.bitsPerSample, bits);
        // 12000 frames at 48 kHz.
        expect(playing.durationMs, 250);
        final end = await driver.reaches(
          q,
          (e) => e.status == EngineStatus.ended || e.errorMessage != null,
          reason: 'ended',
        );
        expect(end.errorMessage, isNull);
        expect(end.status, EngineStatus.ended);
      });
    }
  });
}

/// A 16-bit 440 Hz tone WAV, [seconds] long, at [rate] Hz and [channels]
/// channels, in the temporary folder; its file URI.
Future<String> _wav(
  String name,
  double seconds, {
  int rate = 44100,
  int channels = 2,
}) async {
  final frames = (rate * seconds).round();
  final bytes = ByteData(44 + frames * channels * 2);
  void ascii(int at, String s) {
    for (var i = 0; i < s.length; i++) {
      bytes.setUint8(at + i, s.codeUnitAt(i));
    }
  }

  ascii(0, 'RIFF');
  bytes.setUint32(4, 36 + frames * channels * 2, Endian.little);
  ascii(8, 'WAVE');
  ascii(12, 'fmt ');
  bytes
    ..setUint32(16, 16, Endian.little)
    ..setUint16(20, 1, Endian.little)
    ..setUint16(22, channels, Endian.little)
    ..setUint32(24, rate, Endian.little)
    ..setUint32(28, rate * channels * 2, Endian.little)
    ..setUint16(32, channels * 2, Endian.little)
    ..setUint16(34, 16, Endian.little);
  ascii(36, 'data');
  bytes.setUint32(40, frames * channels * 2, Endian.little);
  for (var i = 0; i < frames; i++) {
    final v = (sin(2 * pi * 440 * i / rate) * 3000).round();
    for (var c = 0; c < channels; c++) {
      bytes.setInt16(44 + (i * channels + c) * 2, v, Endian.little);
    }
  }
  final file = File(
    '${Directory.systemTemp.path}/neupod_prepare/${name}_${rate}_$channels.wav',
  );
  await file.parent.create(recursive: true);
  await file.writeAsBytes(bytes.buffer.asUint8List(), flush: true);
  return file.uri.toString();
}
