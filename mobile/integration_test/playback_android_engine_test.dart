// SPDX-License-Identifier: MPL-2.0

// The Android engine's own rules, beyond the platform-neutral tests: that
// the modes and the counters live in the playback service (so a new Flutter
// engine's plugin reads them back), and that the lock screen's and
// Bluetooth's path (the platform session's transport controls) follows the
// firmware's rules too, and a Stop is told from Next at the end. Also the
// interruptions (audio focus, headphones unplugged) and the media keys
// (Previous by its 4 s rule, play, pause, the headset button). Driven through
// NeupodAudio, plus the debug-only test hooks of the Android plugin
// (EngineTestHooks.kt). Android only.

import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:neupod_audio/neupod_audio.dart';

const _timeout = Duration(seconds: 30);
const _hooks = MethodChannel('net.stuartfraser.neupod/neupod_audio_test');

/// Media3's `Player.REPEAT_MODE_*`.
const _repeatAll = 2;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final skip = Platform.isAndroid ? null : 'the Android engine only';

  final audio = NeupodAudio();
  late String wav;

  setUpAll(() async {
    if (!Platform.isAndroid) return;
    wav = await _toneWav('six_seconds', const Duration(seconds: 6));
  });
  setUp(() async {
    if (!Platform.isAndroid) return;
    // A focus request a failed test left held is given up.
    await _hooks.invokeMethod<void>('focus', 'gain');
    await audio.clear();
    await audio.setRepeatMode(EngineRepeatMode.off);
    await audio.setGapless(true);
  });

  List<EngineItem> items(String q, int n) => [
    for (var i = 0; i < n; i++) EngineItem(id: '$q:$i', uri: wav),
  ];

  Future<EngineEvent> reaches(
    String q,
    bool Function(EngineEvent e) test, {
    required String reason,
  }) async {
    final found = Completer<EngineEvent>();
    EngineEvent? last;
    void check(EngineEvent e) {
      if (e.queueId != q) return;
      last = e;
      if (test(e) && !found.isCompleted) found.complete(e);
    }

    final sub = audio.events.listen(check);
    try {
      check(await audio.getState());
      return await found.future.timeout(
        _timeout,
        onTimeout: () => throw TimeoutException(
          '$reason not reached; last: index ${last?.index}, status '
          '${last?.status}, start ${last?.startCount}, round ${last?.round}',
        ),
      );
    } finally {
      await sub.cancel();
    }
  }

  testWidgets('the modes and the counters outlive the plugin instance', (
    tester,
  ) async {
    const q = 'android-reattach';
    await audio.setRepeatMode(EngineRepeatMode.all);
    await audio.setGapless(false);
    await audio.setQueue(q, items(q, 2), startIndex: 1);
    await audio.play();
    await reaches(q, (e) => e.isPlaying && e.index == 1, reason: 'playing');
    // Next on the last entry wraps: round 1, and a few starts counted.
    await audio.skipToNext();
    final before = await reaches(
      q,
      (e) => e.round == 1 && e.index == 0,
      reason: 'wrapped',
    );
    expect(before.startCount, greaterThanOrEqualTo(2));

    // As a new Flutter engine's plugin: a new controller, nothing kept here.
    await _hooks.invokeMethod<void>('reattach');
    final after = await audio.getState();
    expect(after.queueId, q);
    expect(after.repeatMode, EngineRepeatMode.all);
    expect(after.round, 1);
    expect(
      after.startCount,
      before.startCount,
      reason: 'the count is the service\'s: it does not start again at 0',
    );
    final queue = await audio.getQueue();
    expect(queue.gapless, isFalse);
    expect(queue.round, 1);
    expect(queue.repeatMode, EngineRepeatMode.all);
  }, skip: skip != null);

  testWidgets('lock-screen Previous on the first entry restarts, never wraps', (
    tester,
  ) async {
    const q = 'android-lock-prev';
    await audio.setRepeatMode(EngineRepeatMode.all);
    await audio.setQueue(q, items(q, 2), startPositionMs: 2000);
    await audio.play();
    final playing = await reaches(
      q,
      (e) => e.isPlaying && e.positionMs >= 2000,
      reason: 'playing entry 0 at 2 s',
    );
    await _hooks.invokeMethod<void>('transport', 'previous');
    final restarted = await reaches(
      q,
      (e) => e.startCount > playing.startCount && e.positionMs < 1500,
      reason: 'a restart from the lock screen',
    );
    expect(restarted.index, 0, reason: 'never wraps to the last entry');
    expect(restarted.round, 0);
  }, skip: skip != null);

  testWidgets('lock-screen Next on the last entry stops idle (repeat off)', (
    tester,
  ) async {
    const q = 'android-lock-next';
    await audio.setQueue(q, items(q, 2), startIndex: 1);
    await audio.play();
    await reaches(q, (e) => e.isPlaying && e.index == 1, reason: 'playing');
    await _hooks.invokeMethod<void>('transport', 'next');
    final idle = await reaches(
      q,
      (e) => e.status == EngineStatus.idle,
      reason: 'idle after the lock screen\'s Next',
    );
    expect(idle.index, 1);
    expect(idle.queueLength, 2);
    expect(idle.errorMessage, isNull);
    expect(idle.playWhenReady, isFalse);
    expect(idle.stopReason, EngineStopReason.nextAtEnd);
  }, skip: skip != null);

  testWidgets('a controller\'s Next on the last entry (a car, a watch) '
      'stops with nextAtEnd', (tester) async {
    const q = 'android-controller-next';
    await audio.setQueue(q, items(q, 2), startIndex: 1);
    await audio.play();
    await reaches(q, (e) => e.isPlaying && e.index == 1, reason: 'playing');
    await _hooks.invokeMethod<void>('controller', 'next');
    final idle = await reaches(
      q,
      (e) => e.status == EngineStatus.idle,
      reason: 'idle after the controller\'s Next',
    );
    expect(idle.stopReason, EngineStopReason.nextAtEnd);
    expect(idle.index, 1);
    expect(idle.queueLength, 2);
  }, skip: skip != null);

  testWidgets('Next after a plain Stop behaves as when not stopped', (
    tester,
  ) async {
    // Mid-queue: a Bluetooth Next moves on to the next entry, and plays: a
    // Stop from playing keeps the play intent (a Stop from paused would leave
    // it paused, decision 0014).
    const mid = 'android-stop-next-mid';
    await audio.setQueue(mid, items(mid, 3));
    await audio.play();
    await reaches(mid, (e) => e.isPlaying && e.index == 0, reason: 'playing');
    await _hooks.invokeMethod<void>('transport', 'stop');
    await reaches(
      mid,
      (e) => e.stopReason == EngineStopReason.stop,
      reason: 'stopped (mid-queue)',
    );
    await _hooks.invokeMethod<void>('transport', 'next');
    final moved = await reaches(
      mid,
      (e) => e.index == 1 && e.isPlaying,
      reason: 'moved on and playing after Stop',
    );
    expect(moved.playWhenReady, isTrue);
    expect(moved.stopReason, isNull);

    // On the last entry: Next ends the queue, as when not stopped.
    const last = 'android-stop-next-last';
    await audio.setQueue(last, items(last, 2), startIndex: 1);
    await audio.play();
    await reaches(last, (e) => e.isPlaying && e.index == 1, reason: 'playing');
    await _hooks.invokeMethod<void>('transport', 'stop');
    await reaches(
      last,
      (e) => e.stopReason == EngineStopReason.stop,
      reason: 'stopped (last entry)',
    );
    await _hooks.invokeMethod<void>('transport', 'next');
    final ended = await reaches(
      last,
      (e) => e.stopReason == EngineStopReason.nextAtEnd,
      reason: 'nextAtEnd after Stop',
    );
    expect(ended.index, 1);
    expect(ended.status, EngineStatus.idle);
    expect((await audio.getQueue()).endedQueueId, last);
  }, skip: skip != null);

  testWidgets('removing the current entry after Next at the end drops the '
      'reason and the ended mark', (tester) async {
    const q = 'android-next-end-remove';
    await audio.setQueue(q, items(q, 2), startIndex: 1);
    await audio.play();
    await reaches(q, (e) => e.isPlaying && e.index == 1, reason: 'playing');
    await _hooks.invokeMethod<void>('transport', 'next');
    final ended = await reaches(
      q,
      (e) => e.stopReason == EngineStopReason.nextAtEnd,
      reason: 'nextAtEnd',
    );
    expect((await audio.getQueue()).endedQueueId, q);
    expect(ended.index, 1);
    await audio.remove(1);
    final after = await reaches(
      q,
      (e) => e.queueLength == 1,
      reason: 'the current entry removed',
    );
    expect(after.stopReason, isNull);
    expect((await audio.getQueue()).endedQueueId, isNull);
  }, skip: skip != null);

  testWidgets('no controller changes the speed or the volume', (tester) async {
    // A MediaController (a car, a watch, any app) and the platform session's
    // transport controls (the system UI, Bluetooth) ask for speed 2 and, the
    // MediaController, volume 0.5: refused, so the samples are not processed.
    const q = 'android-no-processing';
    await audio.setQueue(q, items(q, 1));
    // Loaded first: until the entry is prepared it is not seekable, and the
    // session offers no seek (run 46761348233: "Controller isn't allowed to
    // call command= 5", so the controller's seek to 3 s never came).
    await reaches(
      q,
      (e) => e.status == EngineStatus.ready && e.durationMs != null,
      reason: 'the entry loaded',
    );
    // 'engine' calls the engine's setters directly, past both command
    // checks: only its no-op setters (the second guard) keep the levels at 1.
    for (final path in ['controller', 'platform', 'engine']) {
      await audio.seekTo(0);
      await _hooks.invokeMethod<void>('tryProcessing', path);
      // Each path's seek to 3 s follows its requests: once it shows, they
      // were handled.
      await reaches(
        q,
        (e) => e.positionMs >= 3000,
        reason: 'the $path seek after the requests',
      );
      final levels = (await _hooks.invokeMapMethod<String, Object?>('levels'))!;
      expect(levels['speed'], 1.0, reason: path);
      expect(levels['pitch'], 1.0, reason: path);
      expect(levels['volume'], 1.0, reason: path);
    }
    final levels = (await _hooks.invokeMapMethod<String, Object?>('levels'))!;
    expect(levels['controllerSpeed'], isFalse);
    expect(levels['controllerVolume'], isFalse);
    // The volume keys and the device's volume bar adjust the system's
    // stream: the session plays locally (PlaybackInfo.PLAYBACK_TYPE_LOCAL).
    expect(levels['playbackType'], 1);
  }, skip: skip != null);

  testWidgets('a plain Stop keeps the queue and says stop, not nextAtEnd', (
    tester,
  ) async {
    // A Bluetooth device's Stop key, then a controller's stop (a car, a
    // watch), each on the last entry, where Next would end the queue.
    for (final path in ['transport', 'controller']) {
      final q = 'android-stop-$path';
      await audio.setQueue(q, items(q, 2), startIndex: 1);
      await audio.play();
      await reaches(q, (e) => e.isPlaying && e.index == 1, reason: 'playing');
      await _hooks.invokeMethod<void>(path, 'stop');
      final idle = await reaches(
        q,
        (e) => e.status == EngineStatus.idle,
        reason: 'idle after $path stop',
      );
      expect(idle.stopReason, EngineStopReason.stop, reason: path);
      expect(idle.index, 1);
      expect(idle.queueLength, 2);
      expect(idle.errorMessage, isNull);
      // Play loads it again: the reason goes.
      await audio.play();
      final again = await reaches(
        q,
        (e) => e.isPlaying,
        reason: 'playing again after $path stop',
      );
      expect(again.stopReason, isNull);
    }
  }, skip: skip != null);

  testWidgets('a repeat mode set through the session is reported', (
    tester,
  ) async {
    const q = 'android-session-repeat';
    await audio.setQueue(q, items(q, 2));
    await _hooks.invokeMethod<void>('controllerRepeat', _repeatAll);
    final e = await reaches(
      q,
      (e) => e.repeatMode == EngineRepeatMode.all,
      reason: 'repeat all from another controller',
    );
    expect(e.repeatMode, EngineRepeatMode.all);
    expect((await audio.getQueue()).repeatMode, EngineRepeatMode.all);
  }, skip: skip != null);

  testWidgets('a next round is not visible before the wrap', (tester) async {
    const q = 'android-round-hidden';
    await audio.setRepeatMode(EngineRepeatMode.all);
    await audio.setQueue(q, items(q, 3), startIndex: 2, startPositionMs: 3000);
    await audio.setNextRound(0, ['$q:1', '$q:2', '$q:0']);
    await audio.play();
    final last = await reaches(
      q,
      (e) => e.isPlaying && e.index == 2,
      reason: 'playing the last entry',
    );
    // While the last entry plays (the round's first is pre-buffered), the
    // queue keeps its order and the round is 0.
    expect(last.itemId, '$q:2');
    expect(last.round, 0);
    final queue = await audio.getQueue();
    expect(queue.items.map((i) => i.id), ['$q:0', '$q:1', '$q:2']);
    expect(queue.index, 2);
    expect(queue.round, 0);

    final wrapped = await reaches(
      q,
      (e) => e.round == 1,
      reason: 'the wrap into the round',
    );
    expect(wrapped.index, 0);
    expect(wrapped.itemId, '$q:1');
    expect((await audio.getQueue()).items.map((i) => i.id), [
      '$q:1',
      '$q:2',
      '$q:0',
    ]);
  }, skip: skip != null);

  /// The state again after [settle]: what a change that came late would show.
  Future<EngineEvent> settled([
    Duration settle = const Duration(milliseconds: 1500),
  ]) async {
    await Future<void>.delayed(settle);
    return audio.getState();
  }

  /// Media3's audio-focus gain (1.0, or its duck multiplier), once it is [want].
  Future<double> focusVolume(double want) async {
    final end = DateTime.now().add(const Duration(seconds: 10));
    double? volume;
    while (DateTime.now().isBefore(end)) {
      volume = (await _hooks.invokeMethod<double>('focusVolume'))!;
      // A float on the native side: 0.2f is 0.2000000030 as a double.
      if ((volume - want).abs() < 1e-6) return volume;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    return volume!;
  }

  Future<EngineEvent> playing(String q, int n, {int startIndex = 0}) async {
    await audio.setQueue(q, items(q, n), startIndex: startIndex);
    await audio.play();
    return reaches(
      q,
      (e) => e.isPlaying && e.index == startIndex,
      reason: 'playing entry $startIndex',
    );
  }

  testWidgets('a permanent focus loss pauses, and stays paused when the other '
      'app gives focus up', (tester) async {
    const q = 'android-focus-loss';
    addTearDown(() => _hooks.invokeMethod<void>('focus', 'gain'));
    await playing(q, 2);
    // Another music app starts (AUDIOFOCUS_GAIN): Media3 pauses and gives
    // its focus up.
    await _hooks.invokeMethod<void>('focus', 'loss');
    final paused = await reaches(
      q,
      (e) => !e.playWhenReady && !e.isPlaying,
      reason: 'paused by the focus loss',
    );
    expect(paused.status, EngineStatus.ready);
    expect(paused.index, 0);
    await _hooks.invokeMethod<void>('focus', 'gain');
    final after = await settled();
    expect(after.playWhenReady, isFalse, reason: 'no resume after a loss');
    expect(after.isPlaying, isFalse);
    expect(after.index, 0);
  }, skip: skip != null);

  testWidgets('current behaviour: a transient focus loss (a call) holds '
      'playback as suppressed, and regaining focus resumes by itself', (
    tester,
  ) async {
    // Today's Media3 behaviour (handleAudioFocus), pinned as it is: the owner
    // has an open question about resuming after a call.
    const q = 'android-focus-transient';
    addTearDown(() => _hooks.invokeMethod<void>('focus', 'gain'));
    await playing(q, 2);
    await _hooks.invokeMethod<void>('focus', 'loss_transient');
    final held = await reaches(
      q,
      (e) => e.playWhenReady && !e.isPlaying,
      reason: 'suppressed by the transient loss',
    );
    // Dart's `suppressed`: ready, the play intent kept, no sound.
    expect(held.status, EngineStatus.ready);
    final still = await settled();
    expect(still.playWhenReady, isTrue);
    expect(still.isPlaying, isFalse);
    expect(
      (still.positionMs - held.positionMs).abs(),
      lessThan(250),
      reason: 'the position holds while suppressed',
    );
    await _hooks.invokeMethod<void>('focus', 'gain');
    final resumed = await reaches(
      q,
      (e) => e.isPlaying,
      reason: 'resumed when focus came back',
    );
    expect(resumed.playWhenReady, isTrue);
    expect(resumed.index, 0);
  }, skip: skip != null);

  testWidgets('current behaviour: a duckable focus loss from within the app '
      'plays on at Media3\'s 0.2 gain', (tester) async {
    // The requester is this app's own uid, so the system hands the duck to
    // Media3 (from another app, API 26+ ducks in the system's mixer and
    // Media3 is not told).
    const q = 'android-focus-duck';
    addTearDown(() => _hooks.invokeMethod<void>('focus', 'gain'));
    await playing(q, 2);
    expect(await focusVolume(1.0), closeTo(1.0, 1e-6));
    await _hooks.invokeMethod<void>('focus', 'loss_transient_can_duck');
    expect(await focusVolume(0.2), closeTo(0.2, 1e-6));
    final ducked = await audio.getState();
    expect(ducked.isPlaying, isTrue, reason: 'a duck does not pause');
    expect(ducked.playWhenReady, isTrue);
    final levels = (await _hooks.invokeMapMethod<String, Object?>('levels'))!;
    expect(levels['volume'], 1.0, reason: 'the player volume is untouched');
    await _hooks.invokeMethod<void>('focus', 'gain');
    expect(await focusVolume(1.0), closeTo(1.0, 1e-6));
    expect((await audio.getState()).isPlaying, isTrue);
  }, skip: skip != null);

  testWidgets('headphones unplugged (becoming noisy) pauses and does not '
      'resume', (tester) async {
    const q = 'android-noisy';
    await playing(q, 2);
    await _hooks.invokeMethod<void>('noisy');
    final paused = await reaches(
      q,
      (e) => !e.playWhenReady,
      reason: 'paused by becoming noisy',
    );
    expect(paused.index, 0);
    final after = await settled();
    expect(after.playWhenReady, isFalse);
    expect(after.isPlaying, isFalse);
  }, skip: skip != null);

  testWidgets('media-key Previous mid-queue goes back before 4 s and restarts '
      'from 4 s', (tester) async {
    // Paused, so the position is exact: 3.95 s and 4.05 s either side of the
    // rule (back while the position is at most 3.999 s).
    const q = 'android-key-prev';
    await playing(q, 3, startIndex: 1);
    await audio.pause();
    Future<EngineEvent> at(int ms) async {
      await audio.seekTo(ms);
      return reaches(
        q,
        (e) =>
            e.index == 1 &&
            e.status == EngineStatus.ready &&
            (e.positionMs - ms).abs() <= 5,
        reason: 'entry 1 at $ms ms',
      );
    }

    final early = await at(3950);
    await _hooks.invokeMethod<void>('transport', 'previous');
    final back = await reaches(
      q,
      (e) => e.index == 0,
      reason: 'back to entry 0 from 3.95 s',
    );
    expect(back.positionMs, lessThan(500));
    expect(back.startCount, greaterThan(early.startCount));

    await audio.skipTo(1);
    final late = await at(4050);
    await _hooks.invokeMethod<void>('transport', 'previous');
    final restarted = await reaches(
      q,
      (e) => e.startCount > late.startCount,
      reason: 'a restart from 4.05 s',
    );
    expect(restarted.index, 1, reason: 'restarts entry 1, not back');
    expect(restarted.positionMs, lessThan(500));
  }, skip: skip != null);

  testWidgets('media-key Pause and Play', (tester) async {
    const q = 'android-key-play-pause';
    await playing(q, 2);
    await _hooks.invokeMethod<void>('transport', 'pause');
    final paused = await reaches(
      q,
      (e) => !e.playWhenReady && !e.isPlaying,
      reason: 'paused by the Pause key',
    );
    expect(paused.index, 0);
    await _hooks.invokeMethod<void>('transport', 'play');
    final again = await reaches(
      q,
      (e) => e.playWhenReady && e.isPlaying,
      reason: 'playing after the Play key',
    );
    expect(again.index, 0);
    expect(again.startCount, paused.startCount, reason: 'resumes, no restart');
  }, skip: skip != null);

  testWidgets('headset button once toggles pause and play', (tester) async {
    const q = 'android-hook-once';
    final start = await playing(q, 3);
    await _hooks.invokeMethod<void>('headsethook', 1);
    final paused = await reaches(
      q,
      (e) => !e.playWhenReady,
      reason: 'paused by one press',
    );
    expect(paused.index, 0);
    await _hooks.invokeMethod<void>('headsethook', 1);
    final again = await reaches(
      q,
      (e) => e.playWhenReady && e.isPlaying,
      reason: 'playing after a second single press',
    );
    expect(again.index, 0);
    expect(again.startCount, start.startCount);
  }, skip: skip != null);

  testWidgets('current behaviour: headset button twice is Next (Media3\'s '
      'double tap)', (tester) async {
    const q = 'android-hook-twice';
    await playing(q, 3);
    await _hooks.invokeMethod<void>('headsethook', 2);
    await reaches(q, (e) => e.index == 1, reason: 'Next by a double press');
    final after = await settled();
    expect(after.index, 1);
    expect(after.playWhenReady, isTrue, reason: 'no pause as well');
    expect(after.isPlaying, isTrue);
  }, skip: skip != null);

  testWidgets('current behaviour: headset button three times is Next, then a '
      'single press (pause)', (tester) async {
    // Media3 has no triple press: the first two are its double tap (Next),
    // the third starts a new single press, which toggles after the double
    // tap timeout.
    const q = 'android-hook-thrice';
    await playing(q, 3);
    await _hooks.invokeMethod<void>('headsethook', 3);
    await reaches(
      q,
      (e) => e.index == 1 && !e.playWhenReady,
      reason: 'Next and paused by a triple press',
    );
    final after = await settled();
    expect(after.index, 1, reason: 'one Next, not two');
    expect(after.playWhenReady, isFalse);
  }, skip: skip != null);
}

/// A mono 16-bit 44.1 kHz WAV of a quiet 440 Hz tone, [length] long; its
/// file URI.
Future<String> _toneWav(String name, Duration length) async {
  const rate = 44100;
  final frames = rate * length.inMilliseconds ~/ 1000;
  final bytes = ByteData(44 + frames * 2);
  void ascii(int at, String s) {
    for (var i = 0; i < s.length; i++) {
      bytes.setUint8(at + i, s.codeUnitAt(i));
    }
  }

  ascii(0, 'RIFF');
  bytes.setUint32(4, 36 + frames * 2, Endian.little);
  ascii(8, 'WAVE');
  ascii(12, 'fmt ');
  bytes
    ..setUint32(16, 16, Endian.little)
    ..setUint16(20, 1, Endian.little) // PCM
    ..setUint16(22, 1, Endian.little) // mono
    ..setUint32(24, rate, Endian.little)
    ..setUint32(28, rate * 2, Endian.little)
    ..setUint16(32, 2, Endian.little)
    ..setUint16(34, 16, Endian.little);
  ascii(36, 'data');
  bytes.setUint32(40, frames * 2, Endian.little);
  for (var i = 0; i < frames; i++) {
    final v = (sin(2 * pi * 440 * i / rate) * 1000).round();
    bytes.setInt16(44 + i * 2, v, Endian.little);
  }
  final file = File('${Directory.systemTemp.path}/neupod_android/$name.wav');
  await file.parent.create(recursive: true);
  await file.writeAsBytes(bytes.buffer.asUint8List(), flush: true);
  return file.uri.toString();
}
