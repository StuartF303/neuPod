// SPDX-License-Identifier: MPL-2.0

// The iOS engine when the system stops AVAudioEngine under a playing track
// (a route or hardware-format change, session reactivation): the player
// node's completion callbacks fire for the stopped segments, and they can
// reach the main thread before AVAudioEngineConfigurationChange does. The
// engine must take them for what they are, a stop, and resume from where it
// was once the configuration change arrives: never end the track, or skip to
// the next one, early.
//
// `NeupodAudio.debugInterruptEngine` (debug builds) does what the system
// does, in that racing order. Each case interrupts a track a third of the
// way in and checks, by the wall clock, that the rest still takes about as
// long as it should (the bug ended it within milliseconds), that the play
// start count is unchanged, and that it ends at its full length.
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

const _timeout = Duration(seconds: 30);
const _fixtures = 'integration_test/assets/audio';

/// Where each track is interrupted (ms of playback).
const _interruptAtMs = 300;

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
  });

  setUp(audio.clear);
  tearDownAll(audio.clear);

  /// Plays [names] from the top, interrupts the engine [_interruptAtMs] in,
  /// and returns the state just before the interruption, the events from
  /// then on with the time each arrived, and the end.
  Future<
    ({
      EngineEvent before,
      List<(Duration, EngineEvent)> after,
      EngineEvent ended,
    })
  >
  interruptAndPlayOut(String q, List<String> names) async {
    await audio.setQueue(q, [
      for (final (i, n) in names.indexed)
        EngineItem(id: '$q:$i', uri: await fixture(n), title: n),
    ]);
    await reaches(q, (e) => e.status == EngineStatus.ready, reason: 'ready');
    await audio.play();
    await reaches(q, (e) => e.isPlaying, reason: 'playing');
    // Events come with changes of state, not as the position moves: poll.
    var before = await audio.getState();
    final deadline = DateTime.now().add(_timeout);
    while (before.positionMs < _interruptAtMs &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
      before = await audio.getState();
    }
    expect(before.positionMs, greaterThanOrEqualTo(_interruptAtMs));
    expect(before.index, 0);
    expect(
      before.status,
      EngineStatus.ready,
      reason:
          'the test could not interrupt mid-track: the first state read after '
          'playing began was already $before (state reads go through the '
          'main thread; a stalled host delays them)',
    );

    final clock = Stopwatch()..start();
    final after = <(Duration, EngineEvent)>[];
    final sub = audio.events.listen((e) {
      if (e.queueId == q) after.add((clock.elapsed, e));
    });
    try {
      await audio.debugInterruptEngine();
      final ended = await reaches(
        q,
        (e) => e.status == EngineStatus.ended,
        reason: 'ended',
      );
      return (before: before, after: after, ended: ended);
    } finally {
      await sub.cancel();
    }
  }

  Duration firstAt(
    List<(Duration, EngineEvent)> events,
    bool Function(EngineEvent e) test,
  ) => events.firstWhere((t) => test(t.$2)).$1;

  for (final name in ['vorbis_44k_st.ogg', 'flac16_44k_st.flac']) {
    testWidgets('$name: interrupted, it resumes where it was and ends on '
        'time', (tester) async {
      final q = 'interrupt-${name.split('.').first}';
      final total = durationMs(name);
      final r = await interruptAndPlayOut(q, [name]);
      final rest = total - r.before.positionMs;
      final took = firstAt(
        r.after,
        (e) => e.status == EngineStatus.ended,
      ).inMilliseconds;
      debugPrint(
        '$name: interrupted at ${r.before.positionMs} ms; the remaining '
        '$rest ms took $took ms',
      );

      // Not ended by the stop: the rest of the track was played.
      expect(took, greaterThanOrEqualTo(rest - _earlyByMs));
      expect(took, lessThanOrEqualTo(rest + 1500));
      // Resumed, not restarted or advanced: the same start, the same entry.
      for (final (_, e) in r.after) {
        expect(e.startCount, r.before.startCount, reason: '$e');
        expect(e.index, 0, reason: '$e');
        expect(e.errorMessage, isNull, reason: '$e');
      }
      final resumed = r.after
          .map((t) => t.$2)
          .firstWhere((e) => e.isPlaying, orElse: () => r.ended);
      expect(resumed.positionMs, greaterThanOrEqualTo(_interruptAtMs - 50));
      expect(r.ended.positionMs, total);
    });
  }

  testWidgets('the gapless Vorbis pair: interrupted in A, it does not skip to '
      'B early', (tester) async {
    const a = 'gapless_vorbis_a.ogg';
    const b = 'gapless_vorbis_b.ogg';
    const q = 'interrupt-gapless';
    final r = await interruptAndPlayOut(q, [a, b]);
    final restOfA = durationMs(a) - r.before.positionMs;
    final join = firstAt(r.after, (e) => e.index == 1).inMilliseconds;
    final end = firstAt(
      r.after,
      (e) => e.status == EngineStatus.ended,
    ).inMilliseconds;
    debugPrint(
      'gapless vorbis: interrupted at ${r.before.positionMs} ms; B began '
      '$join ms later (A had $restOfA ms left), the end $end ms later',
    );

    expect(join, greaterThanOrEqualTo(restOfA - _earlyByMs));
    expect(end, greaterThanOrEqualTo(restOfA + durationMs(b) - _earlyByMs));
    final second = r.after.map((t) => t.$2).firstWhere((e) => e.index == 1);
    expect(second.startCount, r.before.startCount + 1);
    expect(r.ended.index, 1);
    expect(r.ended.positionMs, durationMs(b));
  });

  test('the hook is debug-only', () {
    expect(kDebugMode, isTrue, reason: 'integration tests run debug builds');
  });
}
