// SPDX-License-Identifier: MPL-2.0

// The phase 4 playback rules on the real engines (iOS simulator, Android
// emulator), written from the spec (docs/app/README.md, "Playback"), the
// firmware's rules (app/runtime/play_queue.c, player.c: repeat, Next,
// Previous, unplayable entries) and the contract's doc comments
// (neupod_audio/pigeon/messages.dart, decision 0014), not from either
// engine's code. Platform-neutral: the same file runs on both. Driven
// through NeupodAudio with queue ids of its own.
//
// The one allowed skip: the unplayable-entry rule is asserted only when the
// engine reports `skipsUnplayable: true` (until then the Dart player applies
// it, and that has its own unit tests); the skip says which platform.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:neupod_audio/neupod_audio.dart';

import 'support/engine_driver.dart';
import 'support/fixtures.dart';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  // As in playback_test.dart: under `xcodebuild test` iOS turns
  // accessibility on moments after launch; wait for it.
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
  late String shortUri; // flac16_44k_st.flac, 1.0 s
  late String longUri; // a 6 s tone, past the 4 s skip-back boundary

  setUpAll(() async {
    fixtures = await AudioFixtures.load();
    shortUri = await fixtures.uri('flac16_44k_st.flac');
    longUri = await toneWavUri('six_seconds', const Duration(seconds: 6));
  });

  setUp(driver.reset);
  tearDownAll(driver.reset);

  List<EngineItem> items(String q, List<String> uris) => [
    for (var i = 0; i < uris.length; i++)
      EngineItem(id: '$q:$i', uri: uris[i], trackId: 't$i'),
  ];

  Future<void> start(
    String q,
    List<String> uris, {
    int index = 0,
    int positionMs = 0,
  }) => audio.setQueue(
    q,
    items(q, uris),
    startIndex: index,
    startPositionMs: positionMs,
  );

  bool playingAt(EngineEvent e, int index) =>
      e.index == index && e.status == EngineStatus.ready && e.isPlaying;

  group('repeat off', () {
    testWidgets('the last track ending gives ended, queue and index kept', (
      tester,
    ) async {
      const q = 'rules-off-end';
      await start(q, [shortUri, shortUri]);
      await audio.play();
      final ended = await driver.reaches(
        q,
        (e) => e.status == EngineStatus.ended,
        reason: 'ended after the last track',
      );
      expect(ended.index, 1, reason: 'stays on the last entry');
      expect(ended.queueLength, 2, reason: 'the queue is kept');
      expect(ended.errorMessage, isNull);
      expect((await audio.getQueue()).items, hasLength(2));
    });

    testWidgets('Next on the last track stops idle, queue kept, no error', (
      tester,
    ) async {
      const q = 'rules-off-next';
      await start(q, [longUri, longUri], index: 1);
      await audio.play();
      await driver.reaches(q, (e) => playingAt(e, 1), reason: 'playing');

      await audio.skipToNext();
      final idle = await driver.reaches(
        q,
        (e) => e.status == EngineStatus.idle,
        reason: 'idle after Next on the last entry',
      );
      expect(idle.errorMessage, isNull);
      expect(idle.queueLength, 2);
      expect(idle.index, 1, reason: 'the index is kept');
      expect(idle.playWhenReady, isFalse, reason: 'the play intent is dropped');
      // And it stays stopped, with nothing wrapping or restarting.
      final later = await driver.staysFor(
        q,
        (e) => e.isPlaying || e.status == EngineStatus.ready || e.index != 1,
        const Duration(seconds: 1),
        reason: 'Next on the last entry (repeat off) stays stopped',
      );
      expect(later.errorMessage, isNull);
      final queue = await audio.getQueue();
      expect(queue.items, hasLength(2));
      expect(queue.index, 1);
    });
  });

  group('repeat one', () {
    testWidgets('an automatic end restarts the same entry, Next moves on', (
      tester,
    ) async {
      const q = 'rules-one';
      await audio.setRepeatMode(EngineRepeatMode.one);
      await start(q, [shortUri, shortUri, shortUri]);
      await audio.play();
      final first = await driver.reaches(
        q,
        (e) => playingAt(e, 0),
        reason: 'playing entry 0',
      );

      final again = await driver.reaches(
        q,
        (e) => e.startCount > first.startCount,
        reason: 'a start after the end of entry 0 (repeat one)',
      );
      expect(again.index, 0, reason: 'the same entry starts again');
      expect(again.round, 0, reason: 'repeat one is not a wrap');
      expect(again.errorMessage, isNull);

      // Next still moves on.
      await audio.skipToNext();
      final next = await driver.reaches(
        q,
        (e) => e.index == 1,
        reason: 'Next moves to entry 1 under repeat one',
      );
      expect(next.repeatMode, EngineRepeatMode.one);
    });
  });

  group('repeat all', () {
    testWidgets('the end of the last entry wraps to 0 and the round counts', (
      tester,
    ) async {
      const q = 'rules-all-wrap';
      await audio.setRepeatMode(EngineRepeatMode.all);
      await start(q, [shortUri, shortUri], index: 1, positionMs: 500);
      await audio.play();
      final wrapped = await driver.reaches(
        q,
        (e) => e.round >= 1 && e.index == 0,
        reason: 'wrap to index 0 with the round up',
      );
      expect(wrapped.round, 1);
      expect(wrapped.itemId, '$q:0');
      expect(wrapped.errorMessage, isNull);
      expect(wrapped.status, isNot(EngineStatus.ended));
      // The wrapped entry plays.
      await driver.reaches(
        q,
        (e) => playingAt(e, 0) && e.round == 1,
        reason: 'playing after the wrap',
      );
    });

    testWidgets('a next round handed over is the order after the wrap', (
      tester,
    ) async {
      const q = 'rules-all-round';
      await audio.setRepeatMode(EngineRepeatMode.all);
      await start(q, [shortUri, shortUri, shortUri], index: 2, positionMs: 500);
      // Entry 2 is playing; the next round is 2, 0, 1 (it may open with the
      // song that just ended only because there is no other rule here).
      await audio.setNextRound(0, ['$q:2', '$q:0', '$q:1']);
      await audio.play();
      final wrapped = await driver.reaches(
        q,
        (e) => e.round >= 1 && e.index == 0,
        reason: 'wrap into the handed-over round',
      );
      expect(wrapped.round, 1);
      expect(wrapped.itemId, '$q:2', reason: 'the round opens with its first');
      final queue = await audio.getQueue();
      expect(queue.items.map((i) => i.id), ['$q:2', '$q:0', '$q:1']);
      expect(queue.round, 1);
      expect(queue.index, 0);

      // The order is used up: the next wrap keeps this order. Play through
      // to the second wrap.
      await driver.reaches(
        q,
        (e) => e.round >= 2 && e.index == 0,
        reason: 'second wrap',
        timeout: const Duration(seconds: 40),
      );
      expect((await audio.getQueue()).items.map((i) => i.id), [
        '$q:2',
        '$q:0',
        '$q:1',
      ], reason: 'a wrap with no new order keeps the queue as it is');
    });

    testWidgets('Next on the last entry wraps', (tester) async {
      const q = 'rules-all-next';
      await audio.setRepeatMode(EngineRepeatMode.all);
      await start(q, [longUri, longUri], index: 1);
      await audio.play();
      final before = await driver.reaches(
        q,
        (e) => playingAt(e, 1),
        reason: 'playing the last entry',
      );
      await audio.skipToNext();
      final wrapped = await driver.reaches(
        q,
        (e) => e.index == 0 && e.round >= 1,
        reason: 'Next on the last entry wraps to 0',
      );
      expect(wrapped.startCount, greaterThan(before.startCount));
      expect(wrapped.status, isNot(EngineStatus.idle));
    });

    testWidgets('Previous on the first entry restarts and never wraps', (
      tester,
    ) async {
      const q = 'rules-all-prev';
      await audio.setRepeatMode(EngineRepeatMode.all);
      await start(q, [longUri, longUri]);
      await audio.play();
      await driver.reaches(q, (e) => playingAt(e, 0), reason: 'playing 0');
      await audio.seekTo(1000);
      final before = await driver.reaches(
        q,
        (e) => e.positionMs >= 1000,
        reason: 'at 1 s',
      );

      await audio.skipToPrevious();
      final restarted = await driver.reaches(
        q,
        (e) => e.startCount > before.startCount && e.positionMs < 1000,
        reason: 'a restart of entry 0 (not a wrap to the last entry)',
      );
      expect(restarted.index, 0);
      expect(restarted.round, 0, reason: 'Previous never wraps');
      await driver.staysFor(
        q,
        (e) => e.index != 0,
        const Duration(seconds: 1),
        reason: 'Previous on the first entry stays on it',
      );
    });
  });

  group('Previous (whole-second rule)', () {
    testWidgets('from 4.0 s restarts, at 3.9 s goes back', (tester) async {
      // 3.9 s: three whole seconds played, not more than 3: goes back.
      const early = 'rules-prev-3900';
      await start(early, [longUri, longUri], index: 1, positionMs: 3900);
      await driver.reaches(
        early,
        (e) => e.status == EngineStatus.ready && e.index == 1,
        reason: 'ready at 3.9 s',
      );
      expect(
        (await audio.getState()).positionMs,
        inInclusiveRange(3000, 3999),
        reason: 'the platform may not round 3.9 s up to 4 s',
      );
      await audio.skipToPrevious();
      await driver.reaches(early, (e) => e.index == 0, reason: 'back to 0');

      // 4.0 s: four whole seconds: the same entry restarts.
      const late = 'rules-prev-4000';
      await start(late, [longUri, longUri], index: 1, positionMs: 4000);
      final ready = await driver.reaches(
        late,
        (e) => e.status == EngineStatus.ready && e.index == 1,
        reason: 'ready at 4.0 s',
      );
      expect(ready.positionMs, inInclusiveRange(4000, 4999));
      await audio.skipToPrevious();
      final restarted = await driver.reaches(
        late,
        (e) => e.startCount > ready.startCount && e.positionMs < 1000,
        reason: 'restarted entry 1',
      );
      expect(restarted.index, 1);
    });
  });

  group('gapless off', () {
    testWidgets('tracks still advance by themselves', (tester) async {
      const q = 'rules-gapless-off';
      await audio.setGapless(false);
      await start(q, [shortUri, shortUri, shortUri]);
      expect((await audio.getQueue()).gapless, isFalse);
      final log = EventLog(audio, q);
      try {
        await audio.play();
        final ended = await driver.reaches(
          q,
          (e) => e.status == EngineStatus.ended,
          reason: 'the queue played through with gapless off',
        );
        expect(ended.index, 2);
        expect(ended.errorMessage, isNull);
        expect(log.indexes, [0, 1, 2], reason: 'every track played, in order');
      } finally {
        await log.close();
      }
    });
  });

  group('unplayable entries', () {
    late String bad;
    setUpAll(() async => bad = await damagedUri('bad_a'));

    /// The one allowed skip: only an engine that applies the rule itself is
    /// held to it.
    Future<bool> engineSkips() async {
      final state = await audio.getState();
      if (state.skipsUnplayable) return true;
      final reason =
          'the ${Platform.operatingSystem} engine reports '
          'skipsUnplayable: false, so the Dart player applies the '
          'unplayable-entry rule on this platform and the engine is not '
          'asserted (this is the one allowed skip)';
      markTestSkipped(reason);
      // ignore: avoid_print
      print('SKIPPED: $reason');
      return false;
    }

    testWidgets('a damaged file reached automatically is skipped', (
      tester,
    ) async {
      if (!await engineSkips()) return;
      const q = 'rules-bad-auto';
      await start(q, [shortUri, bad, shortUri], positionMs: 500);
      final log = EventLog(audio, q);
      try {
        await audio.play();
        final ended = await driver.reaches(
          q,
          (e) => e.status == EngineStatus.ended,
          reason: 'played through past the damaged entry',
        );
        expect(ended.index, 2);
        expect(ended.errorMessage, isNull);
        expect(log.indexes, contains(2));
      } finally {
        await log.close();
      }
    });

    testWidgets('a damaged last entry has nothing after it: the error stays', (
      tester,
    ) async {
      if (!await engineSkips()) return;
      const q = 'rules-bad-last';
      await start(q, [shortUri, bad], positionMs: 500);
      await audio.play();
      final failed = await driver.reaches(
        q,
        (e) => e.index == 1 && e.errorMessage != null,
        reason: 'the error on the damaged last entry (repeat off)',
      );
      expect(failed.queueLength, 2);
    });

    testWidgets('under repeat all it skips at most one lap', (tester) async {
      if (!await engineSkips()) return;
      const q = 'rules-bad-all';
      await audio.setRepeatMode(EngineRepeatMode.all);
      await start(q, [shortUri, bad], positionMs: 500);
      await audio.play();
      final wrapped = await driver.reaches(
        q,
        (e) => e.round >= 1 && e.index == 0 && e.errorMessage == null,
        reason: 'the damaged entry skipped by the wrap back to 0',
      );
      expect(wrapped.round, 1);

      // Two damaged entries in a row: both skipped (a lap is at most the
      // queue's length in skips), and the wrap reaches the good entry.
      const two = 'rules-bad-all-two';
      await start(two, [shortUri, bad, bad], positionMs: 500);
      await audio.play();
      final lap = await driver.reaches(
        two,
        (e) => e.round >= 1 && e.index == 0 && e.errorMessage == null,
        reason: 'two damaged entries skipped, then the wrap to 0',
      );
      expect(lap.round, 1);
    });

    testWidgets('a queue the user started with damaged files only fails', (
      tester,
    ) async {
      if (!await engineSkips()) return;
      const q = 'rules-bad-only';
      await audio.setRepeatMode(EngineRepeatMode.all);
      await start(q, [bad, bad]);
      await audio.play();
      final failed = await driver.reaches(
        q,
        (e) => e.errorMessage != null,
        reason: 'the error on a chosen damaged entry',
      );
      expect(failed.index, 0, reason: 'a chosen entry is not skipped');
      await driver.staysFor(
        q,
        (e) => e.index != 0,
        const Duration(seconds: 1),
        reason: 'the error stays on entry 0 (no skipping)',
      );
    });

    testWidgets('never repeat one on it: a chosen one stays failed', (
      tester,
    ) async {
      if (!await engineSkips()) return;
      const q = 'rules-bad-one';
      await audio.setRepeatMode(EngineRepeatMode.one);
      await start(q, [shortUri, bad, shortUri]);
      await audio.skipTo(1);
      final failed = await driver.reaches(
        q,
        (e) => e.index == 1 && e.errorMessage != null,
        reason: 'the error on the entry skipTo chose',
      );
      expect(failed.errorMessage, isNotNull);
      await driver.staysFor(
        q,
        (e) => e.index != 1 || e.errorMessage == null,
        const Duration(seconds: 2),
        reason: 'a chosen damaged entry stays failed under repeat one',
      );
    });

    testWidgets('one the user chose (skipTo, Next) stays failed', (
      tester,
    ) async {
      if (!await engineSkips()) return;
      const q = 'rules-bad-chosen';
      await start(q, [shortUri, bad, shortUri]);
      await audio.skipTo(1);
      await driver.reaches(
        q,
        (e) => e.index == 1 && e.errorMessage != null,
        reason: 'skipTo the damaged entry',
      );
      await driver.staysFor(
        q,
        (e) => e.index != 1,
        const Duration(seconds: 1),
        reason: 'skipTo a damaged entry is not skipped past',
      );

      const n = 'rules-bad-next';
      await start(n, [shortUri, bad, shortUri]);
      await audio.skipToNext();
      await driver.reaches(
        n,
        (e) => e.index == 1 && e.errorMessage != null,
        reason: 'Next onto the damaged entry',
      );
      await driver.staysFor(
        n,
        (e) => e.index != 1,
        const Duration(seconds: 1),
        reason: 'Next onto a damaged entry is not skipped past',
      );
    });
  });

  group('output', () {
    testWidgets('the route is reported once playing', (tester) async {
      const q = 'rules-route';
      await start(q, [longUri]);
      await audio.play();
      final playing = await driver.reaches(
        q,
        (e) => e.isPlaying,
        reason: 'playing',
      );
      // Route changes send an event; allow the platform a moment to report.
      final routed = await driver.reaches(
        q,
        (e) => e.output.route != EngineRoute.unknown,
        reason: 'a route other than unknown once playing',
        timeout: const Duration(seconds: 10),
      );
      // ignore: avoid_print
      print(
        'OUTPUT route=${routed.output.route.name} name=${routed.output.name} '
        'rate=${routed.output.sampleRate} depth=${routed.output.bitDepth} '
        '(was ${playing.output.route.name})',
      );
      expect(routed.output.route, isNot(EngineRoute.unknown));
    });
  });
}
