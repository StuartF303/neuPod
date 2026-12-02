// SPDX-License-Identifier: MPL-2.0

// The iOS engine when the system stops AVAudioEngine under a playing track
// (a route or hardware-format change, session reactivation): the player
// node's completion callbacks fire for the stopped segments, and they can
// reach the main thread before AVAudioEngineConfigurationChange does. The
// engine must take them for what they are, a stop, and resume from where it
// was once the configuration change arrives: never end the track, or skip to
// the next one, early.
//
// `NeupodAudio.debugEngine` (debug builds) does what the system does:
// `configurationChange` in that racing order, `stopOnly` with no
// notification at all (the engine must reload by itself), and
// `mediaServicesReset`. Each case interrupts a track a third of the way in
// and checks, by the wall clock, that the rest still takes about as long as
// it should (the bug ended it within milliseconds), that the play start
// count is unchanged, and that it ends at its full length.
//
// And the other side: a natural end must never be taken for a stop. With
// the session's IO buffer at 93 ms (4096 frames, what iOS uses when locked
// in the background), `.dataPlayedBack` can come before the node's sample
// time has caught up with the end; the track must still end, and a gapless
// join still happen, on time.
//
// And a session interruption (a call) or headphones unplugged: the engine
// pauses and stays paused; today's behaviour, pinned.
//
// iOS only (the name holds `_ios_`): Android's Media3 engine has no
// equivalent of AVAudioEngine's configuration change.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:neupod_audio/neupod_audio.dart';

import 'support/engine_driver.dart'
    show afterXcTestStarted, underCapture, untilUndisturbed, watchingStalls;

const _timeout = Duration(seconds: 30);
const _fixtures = 'integration_test/assets/audio';

/// Where each track is interrupted (ms of playback).
const _interruptAtMs = 300;

/// How far past [_interruptAtMs] the position may be when the interruption
/// is sent: the shortest entry interrupted (gapless A) is 748 ms long.
const _interruptWindowMs = 250;

/// How many times a run is set up again when the host delayed the position
/// reads past [_interruptWindowMs].
const _setUpAttempts = 3;

/// How much sooner than the remaining audio the end (or the join) may be
/// seen: the engine's position is read a little after the interruption, and
/// events reach Dart a little late (which only lengthens what is measured).
const _earlyByMs = 150;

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
  late Map<String, Map<String, dynamic>> manifest;

  setUpAll(() async {
    final json = jsonDecode(
      await rootBundle.loadString('$_fixtures/manifest.json'),
    ) as Map<String, dynamic>;
    manifest = {
      for (final f in (json['files'] as List).cast<Map<String, dynamic>>())
        f['path'] as String: f,
    };
  });

  int durationMs(String name) {
    final f = manifest[name]!;
    return (f['frames'] as int) * 1000 ~/ (f['rate'] as int);
  }

  Future<String> fixture(String name, {String? as}) async {
    final file = File(
      '${Directory.systemTemp.path}/neupod_interrupt_it/${as ?? name}',
    );
    final data = await rootBundle.load('$_fixtures/$name');
    await file.parent.create(recursive: true);
    await file.writeAsBytes(
      data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
      flush: true,
    );
    return file.uri.toString();
  }

  Future<EngineEvent> reaches(
    String queueId,
    bool Function(EngineEvent e) test, {
    String? reason,
  }) async {
    final found = Completer<EngineEvent>();
    EngineEvent? last;
    void check(EngineEvent e) {
      if (e.queueId != queueId) return;
      last = e;
      if (test(e) && !found.isCompleted) found.complete(e);
    }

    final sub = audio.events.listen(check);
    try {
      check(await audio.getState());
      return await found.future.timeout(
        _timeout,
        onTimeout: () => throw TimeoutException(
          '${reason ?? 'state'} not reached; last: index ${last?.index}, '
          'status ${last?.status}, position ${last?.positionMs}',
        ),
      );
    } finally {
      await sub.cancel();
    }
  }

  // An untimed warm-up, from a copy of its own: the first play after a
  // simulator boots can stall while iOS brings up audio.
  setUpAll(() async {
    const q = 'warm-up';
    await audio.setQueue(q, [
      EngineItem(
        id: '$q:0',
        uri: await fixture('wav16_44k_st.wav', as: 'warm-up.wav'),
      ),
    ]);
    await reaches(q, (e) => e.status == EngineStatus.ready, reason: 'ready');
    await audio.play();
    await reaches(q, (e) => e.status == EngineStatus.ended, reason: 'warm-up');
    // And XCTest's own start inside the app, which stands the main thread
    // still for up to about 2 s, before anything is timed (as
    // alac_flac_test.dart does).
    debugPrint(await afterXcTestStarted(audio));
  });

  setUp(audio.clear);
  tearDownAll(audio.clear);

  /// Queues [names] and starts playing; returns once the position has
  /// passed [_interruptAtMs], with the state then.
  ///
  /// The position is polled (events come with changes of state, not as the
  /// position moves), and each read goes through the main thread: on a
  /// loaded host a read can take hundreds of milliseconds, and the first
  /// one past [_interruptAtMs] can land late in the track, in the next
  /// entry, or after the end. Such a run is no test of the interruption, so
  /// it is set up again, at most [_setUpAttempts] times; the checks that
  /// follow only ever see a run interrupted where intended.
  Future<EngineEvent> playPastInterruptPoint(
    String q,
    List<String> names,
  ) async {
    final missed = <String>[];
    for (var attempt = 1; attempt <= _setUpAttempts; attempt++) {
      await audio.setQueue(q, [
        for (final (i, n) in names.indexed)
          EngineItem(id: '$q:$i', uri: await fixture(n), title: n),
      ]);
      await reaches(q, (e) => e.status == EngineStatus.ready, reason: 'ready');
      await audio.play();
      await reaches(q, (e) => e.isPlaying, reason: 'playing');
      var before = await audio.getState();
      final deadline = DateTime.now().add(_timeout);
      while (before.status == EngineStatus.ready &&
          before.index == 0 &&
          before.positionMs < _interruptAtMs &&
          DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        before = await audio.getState();
      }
      if (before.status == EngineStatus.ready &&
          before.isPlaying &&
          before.index == 0 &&
          before.positionMs >= _interruptAtMs &&
          before.positionMs <= _interruptAtMs + _interruptWindowMs) {
        return before;
      }
      missed.add(
        'attempt $attempt: first read past $_interruptAtMs ms was index '
        '${before.index}, ${before.status}, ${before.positionMs} ms',
      );
      debugPrint('$q: set up again (${missed.last})');
      await audio.clear();
    }
    fail(
      'could not interrupt mid-track in $_setUpAttempts attempts (the host '
      'delayed every state read): ${missed.join('; ')}',
    );
  }

  /// Plays [names] from the top, does [action] to the engine
  /// [_interruptAtMs] in, and returns the state just before, the events
  /// from then on with the time each arrived, and the end.
  Future<
    ({
      EngineEvent before,
      List<(Duration, EngineEvent)> after,
      EngineEvent ended,
      Duration stall,
    })
  >
  interruptAndPlayOut(
    String q,
    List<String> names, {
    String action = 'configurationChange',
    String? arm,
    String? replyContains,
  }) async {
    final before = await playPastInterruptPoint(q, names);
    final clock = Stopwatch()..start();
    final after = <(Duration, EngineEvent)>[];
    final sub = audio.events.listen((e) {
      if (e.queueId == q) after.add((clock.elapsed, e));
    });
    try {
      // The longest the main thread stood still meanwhile, printed with
      // the timing: a stall holds the events back while the clock runs.
      final (ended, stall) = await watchingStalls(() async {
        if (arm != null) {
          debugPrint('debugEngine($arm): ${await audio.debugEngine(arm)}');
        }
        final reply = await audio.debugEngine(action);
        debugPrint('debugEngine($action): $reply');
        if (replyContains != null) expect(reply, contains(replyContains));
        return reaches(
          q,
          (e) => e.status == EngineStatus.ended,
          reason: 'ended',
        );
      });
      return (before: before, after: after, ended: ended, stall: stall);
    } finally {
      await sub.cancel();
    }
  }

  Duration firstAt(
    List<(Duration, EngineEvent)> events,
    bool Function(EngineEvent e) test,
  ) => events.firstWhere((t) => test(t.$2)).$1;

  /// Interrupts [name] with [action] (after [arm], if given) and checks it
  /// resumed where it was and played the rest: not ended early, not
  /// restarted or advanced. [waitMs] is how long the engine may
  /// legitimately wait before reloading; [mustWaitMs], how long it must
  /// (the end comes at least that much later than the rest alone would).
  /// [intentKept]: the play intent never drops on the way.
  Future<void> resumesAndEndsOnTime(
    String name, {
    String action = 'configurationChange',
    String? arm,
    String? replyContains,
    int waitMs = 0,
    int mustWaitMs = 0,
    bool intentKept = false,
  }) async {
    final q = 'interrupt-${arm ?? ''}$action-${name.split('.').first}';
    final total = durationMs(name);
    final r = await interruptAndPlayOut(
      q,
      [name],
      action: action,
      arm: arm,
      replyContains: replyContains,
    );
    final rest = total - r.before.positionMs;
    final took = firstAt(
      r.after,
      (e) => e.status == EngineStatus.ended,
    ).inMilliseconds;
    debugPrint(
      '$name (${arm == null ? '' : '$arm, '}$action): interrupted at '
      '${r.before.positionMs} ms; the remaining $rest ms took $took ms '
      '(main thread stood still for at most ${r.stall.inMilliseconds} ms)',
    );

    // Not ended by the stop: the rest of the track was played.
    expect(took, greaterThanOrEqualTo(rest + mustWaitMs - _earlyByMs));
    expect(took, lessThanOrEqualTo(rest + waitMs + 1500));
    // Resumed, not restarted or advanced: the same start, the same entry.
    for (final (_, e) in r.after) {
      expect(e.startCount, r.before.startCount, reason: '$e');
      expect(e.index, 0, reason: '$e');
      expect(e.errorMessage, isNull, reason: '$e');
      if (intentKept) expect(e.playWhenReady, isTrue, reason: '$e');
    }
    final resumed = r.after
        .map((t) => t.$2)
        .firstWhere((e) => e.isPlaying, orElse: () => r.ended);
    expect(resumed.positionMs, greaterThanOrEqualTo(_interruptAtMs - 50));
    expect(r.ended.positionMs, total);
  }

  for (final name in ['vorbis_44k_st.ogg', 'flac16_44k_st.flac']) {
    testWidgets('$name: interrupted, it resumes where it was and ends on '
        'time', (tester) async {
      await resumesAndEndsOnTime(name);
    });
  }

  testWidgets('stopped with no configuration change after, it reloads by '
      'itself and ends on time', (tester) async {
    // The engine waits 0.5 s for a configuration change, then reloads.
    await resumesAndEndsOnTime(
      'vorbis_44k_st.ogg',
      action: 'stopOnly',
      waitMs: 500,
    );
  });

  testWidgets('a media services reset while playing: a new engine plays on '
      'from where it was', (tester) async {
    await resumesAndEndsOnTime(
      'vorbis_44k_st.ogg',
      action: 'mediaServicesReset',
    );
  });

  testWidgets('a media services reset while paused: it stays paused there, '
      'and plays on when asked', (tester) async {
    const name = 'vorbis_44k_st.ogg';
    const q = 'interrupt-reset-paused';
    await playPastInterruptPoint(q, [name]);
    await audio.pause();
    final paused = await reaches(q, (e) => !e.playWhenReady, reason: 'paused');
    debugPrint(
      'debugEngine(mediaServicesReset): '
      '${await audio.debugEngine('mediaServicesReset')}',
    );
    await Future<void>.delayed(const Duration(milliseconds: 300));
    final after = await audio.getState();
    expect(after.status, EngineStatus.ready, reason: '$after');
    expect(after.playWhenReady, isFalse, reason: '$after');
    expect(after.isPlaying, isFalse, reason: '$after');
    expect(after.index, 0);
    expect(
      (after.positionMs - paused.positionMs).abs(),
      lessThanOrEqualTo(50),
      reason: 'paused at ${paused.positionMs}, after the reset $after',
    );

    final clock = Stopwatch()..start();
    await audio.play();
    final ended = await reaches(
      q,
      (e) => e.status == EngineStatus.ended,
      reason: 'ended',
    );
    final rest = durationMs(name) - after.positionMs;
    final took = clock.elapsedMilliseconds;
    debugPrint('reset while paused: the remaining $rest ms took $took ms');
    expect(took, greaterThanOrEqualTo(rest - _earlyByMs));
    expect(ended.positionMs, durationMs(name));
    expect(ended.startCount, paused.startCount);
  });

  /// The gapless Vorbis pair, A interrupted with [action]: B begins when A's
  /// audio runs out, not before, and counts as one start.
  Future<void> gaplessPairJoinsOnTime(String action) async {
    const a = 'gapless_vorbis_a.ogg';
    const b = 'gapless_vorbis_b.ogg';
    final q = 'interrupt-$action-gapless';
    final r = await interruptAndPlayOut(q, [a, b], action: action);
    final restOfA = durationMs(a) - r.before.positionMs;
    final join = firstAt(r.after, (e) => e.index == 1).inMilliseconds;
    final end = firstAt(
      r.after,
      (e) => e.status == EngineStatus.ended,
    ).inMilliseconds;
    debugPrint(
      'gapless vorbis ($action): interrupted at ${r.before.positionMs} ms; B '
      'began $join ms later (A had $restOfA ms left), the end $end ms later '
      '(main thread stood still for at most ${r.stall.inMilliseconds} ms)',
    );

    expect(join, greaterThanOrEqualTo(restOfA - _earlyByMs));
    expect(end, greaterThanOrEqualTo(restOfA + durationMs(b) - _earlyByMs));
    final second = r.after.map((t) => t.$2).firstWhere((e) => e.index == 1);
    expect(second.startCount, r.before.startCount + 1);
    expect(r.ended.index, 1);
    expect(r.ended.positionMs, durationMs(b));
  }

  testWidgets('the gapless Vorbis pair: interrupted in A, it does not skip to '
      'B early', (tester) async {
    await gaplessPairJoinsOnTime('configurationChange');
  });

  // A natural end must never be taken for a stop. `.dataPlayedBack` can come
  // before the node's sample time has caught up with the end (its time moves
  // once per render cycle, up to 93 ms locked in the background); the
  // simulator does not show that timing even with a 93 ms IO buffer (see the
  // group below), so the completion is delivered early on purpose, a third
  // of the way in, with the node still playing. The engine must look again
  // later, never end, advance or reload.
  testWidgets('a completion that comes before the node has caught up does '
      'not end the track', (tester) async {
    await resumesAndEndsOnTime('vorbis_44k_st.ogg', action: 'earlyCompletion');
  });

  testWidgets('a completion that comes before the node has caught up does '
      'not move the gapless pair on to B', (tester) async {
    await gaplessPairJoinsOnTime('earlyCompletion');
  });

  // The other way round: a node whose time stops moving while the engine
  // runs and the node still says it plays, with its completion come early.
  // AVAudioEngine has no public way to make one (a disconnected or paused
  // node reports not playing), so `freezeNode` pins the engine's reading of
  // the node's time: this tests the engine's decision. The engine looks
  // again at most every 0.25 s and takes time standing still for 0.2 s as
  // a stop: it holds the position, and its fallback reloads 0.5 s later.
  // Without that it would look at the standing time for ever, and the track
  // would never end.
  testWidgets('a node whose time stands still is taken for a stop and '
      'reloaded where it was', (tester) async {
    await resumesAndEndsOnTime(
      'vorbis_44k_st.ogg',
      action: 'freezeNode',
      // The engine read the pinned time as short of the end, not as a stop:
      // the standing-time path is the one under test.
      replyContains: 'the engine saw short(',
      // At most 0.25 s to the first look again, 0.2 s more for it to count
      // as standing still (one more look), then the 0.5 s fallback.
      waitMs: 1250,
    );
  });

  // The fallback reload may find the output not ready to start this soon:
  // the first start fails (on purpose here), quietly: the play intent and
  // the need to reload stay, no error is shown, and one retry 1.5 s later
  // starts it. So the end comes at least 0.5 + 1.5 s later than the rest of
  // the track alone would.
  testWidgets('a fallback reload whose start fails keeps the intent and '
      'retries', (tester) async {
    await resumesAndEndsOnTime(
      'vorbis_44k_st.ogg',
      arm: 'failNextStart',
      action: 'stopOnly',
      waitMs: 2000,
      mustWaitMs: 2000,
      intentKept: true,
    );
  });

  // A call or another app's audio (the session's interruption), and
  // headphones unplugged. Today's behaviour, pinned: the engine pauses, says
  // so to Dart, and never resumes by itself, whatever the interruption's end
  // says (whether it should resume after a call is an open owner question).
  // `interruptBegan` and `interruptEnded:<resume|noresume>` post the
  // session's notification (the system's own stop of the engine is not
  // faked); `routeLost` runs the route-change handler with headphones in the
  // previous route, the current route being the simulator's own.

  /// Plays vorbis to the interrupt point, sends [action], and checks the
  /// engine paused there and told Dart; then [after] (if given), and checks
  /// it is still paused at the same place 1.5 s later; then plays the rest.
  Future<void> pausesAndStaysPaused(
    String q,
    String action, {
    String? after,
    String? replyContains,
  }) async {
    const name = 'vorbis_44k_st.ogg';
    final total = durationMs(name);
    final before = await playPastInterruptPoint(q, [name]);
    final reply = await audio.debugEngine(action);
    debugPrint('debugEngine($action): $reply');
    if (replyContains != null) expect(reply, contains(replyContains));
    final paused = await reaches(
      q,
      (e) => !e.playWhenReady,
      reason: 'paused by $action',
    );
    expect(paused.status, EngineStatus.ready, reason: '$paused');
    expect(paused.isPlaying, isFalse, reason: '$paused');
    expect(paused.index, 0);
    expect(paused.startCount, before.startCount);
    expect(paused.errorMessage, isNull);
    expect(paused.positionMs, greaterThanOrEqualTo(before.positionMs - 50));
    expect(paused.positionMs, lessThan(total));

    if (after != null) {
      debugPrint('debugEngine($after): ${await audio.debugEngine(after)}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    final still = await audio.getState();
    expect(still.status, EngineStatus.ready, reason: '$still');
    expect(still.playWhenReady, isFalse, reason: 'resumed by itself: $still');
    expect(still.isPlaying, isFalse, reason: '$still');
    expect(
      (still.positionMs - paused.positionMs).abs(),
      lessThanOrEqualTo(50),
      reason: 'paused at ${paused.positionMs}, 1.5 s later $still',
    );

    // Play reloads from there and plays the rest, as the same start.
    final clock = Stopwatch()..start();
    await audio.play();
    final ended = await reaches(
      q,
      (e) => e.status == EngineStatus.ended,
      reason: 'ended',
    );
    final rest = total - still.positionMs;
    debugPrint(
      '$action: the remaining $rest ms took '
      '${clock.elapsedMilliseconds} ms',
    );
    expect(clock.elapsedMilliseconds, greaterThanOrEqualTo(rest - _earlyByMs));
    expect(ended.positionMs, total);
    expect(ended.startCount, before.startCount);
    expect(ended.errorMessage, isNull);
  }

  for (final resume in ['resume', 'noresume']) {
    testWidgets('an interruption pauses and tells Dart; its end '
        '($resume) leaves it paused (current behaviour)', (tester) async {
      await pausesAndStaysPaused(
        'interrupt-session-$resume',
        'interruptBegan',
        after: 'interruptEnded:$resume',
      );
    });
  }

  testWidgets('headphones unplugged: it pauses and stays paused (current '
      'behaviour)', (tester) async {
    await pausesAndStaysPaused(
      'interrupt-route-lost',
      'routeLost',
      // The simulator's route has no personal output left: an unplug.
      replyContains: 'playWhenReady false',
    );
  });

  group('with a 93 ms IO buffer (iOS locked in the background)', () {
    // The preference found before the group set its own, put back after.
    late double preferredBefore;
    setUp(() async {
      final set = await audio.debugEngine('ioBuffer:0.093');
      debugPrint('large IO buffer: $set');
      final was = RegExp(r'was preferring ([0-9.e-]+) s').firstMatch(set);
      expect(was, isNotNull, reason: set);
      preferredBefore = double.parse(was!.group(1)!);
    });
    tearDown(() async {
      await audio.clear();
      final back = await audio.debugEngine('ioBuffer:$preferredBefore');
      debugPrint('IO buffer back: $back');
    });

    /// The session's IO buffer now (asked again while it is active).
    Future<double> ioBuffer() async {
      final line = await audio.debugEngine('ioBuffer:0.093');
      final seconds = RegExp(r'ioBufferDuration ([0-9.e-]+) s')
          .firstMatch(line);
      expect(seconds, isNotNull, reason: line);
      return double.parse(seconds!.group(1)!);
    }

    /// Plays [names] to the end once, timed from the first playing state.
    Future<List<(Duration, EngineEvent)>> playOnce(
      String q,
      List<String> names,
    ) async {
      await audio.setQueue(q, [
        for (final (i, n) in names.indexed)
          EngineItem(id: '$q:$i', uri: await fixture(n), title: n),
      ]);
      await reaches(q, (e) => e.status == EngineStatus.ready, reason: 'ready');
      final clock = Stopwatch()..start();
      final events = <(Duration, EngineEvent)>[];
      final sub = audio.events.listen((e) {
        if (e.queueId == q) events.add((clock.elapsed, e));
      });
      try {
        await audio.play();
        await reaches(q, (e) => e.isPlaying, reason: 'playing');
        // The buffer this run really had: the check below means nothing
        // with a short one.
        final buffer = await ioBuffer();
        debugPrint('$q: IO buffer $buffer s while playing');
        expect(
          buffer,
          greaterThanOrEqualTo(0.08),
          reason: 'the session did not give a large IO buffer',
        );
        await reaches(
          q,
          (e) => e.status == EngineStatus.ended,
          reason: 'ended',
        );
        return events;
      } finally {
        await sub.cancel();
      }
    }

    /// Plays [names] to the end, timed from the first playing state, under
    /// a PCM capture kept only for its dropouts (it does not hold the
    /// engine at the end: the end path is the one without a capture). A
    /// play the output dropped out of (an audio overload: one skipped 93 ms
    /// cycle ends it that much early, and the 900 ms lower bound allows one)
    /// is not measured, and is set up again, at most three times
    /// (untilUndisturbed, support/engine_driver.dart). [everyAttempt]
    /// checks what does not depend on the clock, on every attempt.
    ///
    /// The interruption cases above run without a capture. Their lower
    /// bounds are the rest of the track less 150 ms ([_earlyByMs]); at the
    /// default IO buffer a skipped cycle is about 11 to 16 ms, so it takes
    /// ten or more overloads inside one short play to fail them, and the
    /// upper bounds are a second and more over. A capture would also change
    /// what they test: it cannot follow the engine a media services reset
    /// replaces, and its render notify and tap would sit on the engine the
    /// other cases stop and restart under the node.
    Future<List<(Duration, EngineEvent)>> playToEnd(
      String q,
      List<String> names, {
      required void Function(List<(Duration, EngineEvent)> events) everyAttempt,
    }) async {
      // A play during which the main thread stood still for more than half
      // a second is set up again too (maxStall and watchingStalls,
      // support/engine_driver.dart): the end cannot reach the test
      // meanwhile, so the clock would measure the stall.
      final (events, stall) = await untilUndisturbed(
        q,
        () async {
          final (played, cap) = await underCapture(
            audio,
            '${Directory.systemTemp.path}/neupod_interrupt_it/$q.wav',
            () => watchingStalls(() => playOnce(q, names)),
            max: const Duration(seconds: 5),
          );
          everyAttempt(played.$1);
          return (played, cap);
        },
        reset: audio.clear,
        stallOf: (r) => r.$2,
      );
      debugPrint(
        '$q: the main thread stood still for at most '
        '${stall.inMilliseconds} ms',
      );
      return events;
    }

    testWidgets('a natural end is still an end, on time', (tester) async {
      const name = 'vorbis_44k_st.ogg';
      final events = await playToEnd(
        'big-buffer-end',
        [name],
        everyAttempt: (events) {
          final playing = events.firstWhere((t) => t.$2.isPlaying);
          final ended = events.firstWhere(
            (t) => t.$2.status == EngineStatus.ended,
          );
          expect(ended.$2.positionMs, durationMs(name));
          expect(ended.$2.errorMessage, isNull);
          expect(ended.$2.startCount, playing.$2.startCount);
        },
      );
      final playing = events.firstWhere((t) => t.$2.isPlaying);
      final ended = events.firstWhere((t) => t.$2.status == EngineStatus.ended);
      final took = (ended.$1 - playing.$1).inMilliseconds;
      debugPrint('93 ms buffer: played 1000 ms in $took ms');
      expect(took, inInclusiveRange(900, 1600));
    });

    testWidgets('a gapless join is still a join, on time', (tester) async {
      const a = 'gapless_vorbis_a.ogg';
      const b = 'gapless_vorbis_b.ogg';
      final events = await playToEnd(
        'big-buffer-join',
        [a, b],
        everyAttempt: (events) {
          final playing = events.firstWhere((t) => t.$2.isPlaying);
          final joined = events.firstWhere((t) => t.$2.index == 1);
          final ended = events.firstWhere(
            (t) => t.$2.status == EngineStatus.ended,
          );
          // A join, not a reload: B counted once, the queue never left
          // ready.
          expect(joined.$2.startCount, playing.$2.startCount + 1);
          for (final (_, e) in events.skipWhile((t) => !t.$2.isPlaying)) {
            expect(
              e.status == EngineStatus.ready || e.status == EngineStatus.ended,
              isTrue,
              reason: '$e',
            );
          }
          expect(ended.$2.index, 1);
          expect(ended.$2.positionMs, durationMs(b));
        },
      );
      final playing = events.firstWhere((t) => t.$2.isPlaying);
      final joined = events.firstWhere((t) => t.$2.index == 1);
      final ended = events.firstWhere((t) => t.$2.status == EngineStatus.ended);
      final join = (joined.$1 - playing.$1).inMilliseconds;
      final total = (ended.$1 - playing.$1).inMilliseconds;
      debugPrint('93 ms buffer: join at $join ms (748), end at $total ms');
      expect(join, inInclusiveRange(650, 1250));
      expect(total, inInclusiveRange(1400, 2100));
    });
  });
}
