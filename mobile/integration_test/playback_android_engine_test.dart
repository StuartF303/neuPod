// SPDX-License-Identifier: MPL-2.0

// The Android engine's own rules, beyond the platform-neutral tests: that
// the modes and the counters live in the playback service (so a new Flutter
// engine's plugin reads them back), and that the lock screen's and
// Bluetooth's path (the platform session's transport controls) follows the
// firmware's rules too, and a Stop is told from Next at the end. Driven through NeupodAudio, plus the debug-only
// test hooks of the Android plugin (EngineTestHooks.kt). Android only.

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
