// SPDX-License-Identifier: MPL-2.0

// The phase 4 playback contract (decision 0014) on the real engines, on an
// Android emulator and an iOS simulator: the queue read back through the
// Android session, entry ids through edits, the start count on restarts,
// the skip-back rule's 4.0 s boundary, the next round's checks, and the
// stop reason of Next on the last entry. Driven through NeupodAudio with
// queue ids of its own.

import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:neupod/audio/test_media.dart';
import 'package:neupod_audio/neupod_audio.dart';

const _timeout = Duration(seconds: 30);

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
  const media = TestMedia();

  // Paused and empty before each test: setQueue keeps the play intent, so
  // the positions below stay where they were put.
  setUp(audio.clear);
  tearDownAll(audio.clear);

  /// The first engine state about [queueId] that passes [test], now or
  /// later.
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
          '${reason ?? 'state'} not reached; last: '
          'index ${last?.index}, status ${last?.status}, '
          'start ${last?.startCount}, error ${last?.errorMessage}',
        ),
      );
    } finally {
      await sub.cancel();
    }
  }

  testWidgets('getQueue reads the queue back, uri and track id included', (
    tester,
  ) async {
    final flac = await media.flacItem();
    final mp3 = await media.mp3Item();
    const q = 'it-getqueue';
    await audio.setQueue(q, [
      EngineItem(id: '$q:0', uri: flac.uri, trackId: 'track-flac', title: 'F'),
      EngineItem(
        id: '$q:1',
        uri: mp3.uri,
        trackId: 'track-mp3',
        title: 'M',
        artist: 'A',
        album: 'B',
        durationMs: 1000,
      ),
    ]);
    // Ready: on Android the items have been to the session and back.
    await reaches(q, (e) => e.status == EngineStatus.ready, reason: 'ready');

    final got = await audio.getQueue();
    expect(got.queueId, q);
    expect(got.index, 0);
    expect(got.round, 0);
    expect(got.items.map((i) => i.id), ['$q:0', '$q:1']);
    expect(got.items.map((i) => i.uri), [flac.uri, mp3.uri]);
    expect(got.items.map((i) => i.trackId), ['track-flac', 'track-mp3']);
    expect(got.items.map((i) => i.title), ['F', 'M']);
    expect(got.items[1].artist, 'A');
    expect(got.items[1].album, 'B');
  });

  testWidgets('entry ids survive insert, move and remove in the engine', (
    tester,
  ) async {
    final flac = await media.flacItem();
    final mp3 = await media.mp3Item();
    const q = 'it-edits';
    await audio.setQueue(q, [
      EngineItem(id: '$q:0', uri: flac.uri, trackId: 'a'),
      EngineItem(id: '$q:1', uri: mp3.uri, trackId: 'b'),
    ]);
    await reaches(q, (e) => e.status == EngineStatus.ready, reason: 'ready');

    await audio.insert(1, [EngineItem(id: '$q:2', uri: mp3.uri, trackId: 'c')]);
    // [0, 2, 1] -> move the current entry to the end: [2, 1, 0].
    await audio.move(0, 2);
    // Remove a non-current entry: [1, 0].
    await audio.remove(0);
    final edited = await reaches(
      q,
      (e) => e.queueLength == 2 && e.index == 1,
      reason: 'edited',
    );
    expect(edited.itemId, '$q:0');

    final got = await audio.getQueue();
    expect(got.queueId, q);
    expect(got.items.map((i) => i.id), ['$q:1', '$q:0']);
    expect(got.items.map((i) => i.trackId), ['b', 'a']);
    expect(got.index, 1);
  });

  testWidgets('a restart of the same entry counts a start', (tester) async {
    final wav = await _toneWav('six_seconds', const Duration(seconds: 6));
    const q = 'it-starts';
    await audio.setQueue(q, [
      EngineItem(id: '$q:0', uri: wav, trackId: 'w0'),
      EngineItem(id: '$q:1', uri: wav, trackId: 'w1'),
    ]);
    await reaches(q, (e) => e.status == EngineStatus.ready, reason: 'ready');
    // Two seconds in, so a restart shows as the position going back to the
    // top as well as the count going up (Android reports the new queue's
    // own start separately, so the count alone could move late).
    await audio.seekTo(2000);
    final ready = await reaches(
      q,
      (e) => e.positionMs >= 2000,
      reason: 'seeked to 2 s',
    );

    // Previous on the first entry restarts it.
    await audio.skipToPrevious();
    final restarted = await reaches(
      q,
      (e) => e.startCount > ready.startCount && e.positionMs < 1000,
      reason: 'a start after Previous',
    );
    expect(restarted.index, 0);

    // skipTo the entry that is current starts it again.
    await audio.seekTo(2000);
    final seeked = await reaches(
      q,
      (e) => e.positionMs >= 2000,
      reason: 'seeked to 2 s again',
    );
    await audio.skipTo(0);
    final again = await reaches(
      q,
      (e) => e.startCount > seeked.startCount && e.positionMs < 1000,
      reason: 'a start after skipTo the current entry',
    );
    expect(again.index, 0);

    // A seek is not a start.
    await audio.seekTo(1000);
    await reaches(q, (e) => e.positionMs >= 1000, reason: 'seeked');
    expect((await audio.getState()).startCount, again.startCount);
  });

  testWidgets('Previous goes back before 4.0 s and restarts from 4.0 s', (
    tester,
  ) async {
    final wav = await _toneWav('six_seconds', const Duration(seconds: 6));
    List<EngineItem> items(String q) => [
      EngineItem(id: '$q:0', uri: wav),
      EngineItem(id: '$q:1', uri: wav),
    ];

    // 3.9 s: whole seconds played are 3, not more than 3: the previous entry.
    const early = 'it-prev-3900';
    await audio.setQueue(
      early,
      items(early),
      startIndex: 1,
      startPositionMs: 3900,
    );
    await reaches(
      early,
      (e) => e.status == EngineStatus.ready && e.index == 1,
      reason: 'ready at 3.9 s',
    );
    // Three whole seconds, whatever the platform's rounding of 3.9 s.
    expect((await audio.getState()).positionMs, inInclusiveRange(3000, 3999));
    await audio.skipToPrevious();
    await reaches(early, (e) => e.index == 0, reason: 'back to entry 0');

    // 4.0 s: 4 whole seconds: the same entry restarts.
    const late = 'it-prev-4000';
    await audio.setQueue(
      late,
      items(late),
      startIndex: 1,
      startPositionMs: 4000,
    );
    final ready = await reaches(
      late,
      (e) => e.status == EngineStatus.ready && e.index == 1,
      reason: 'ready at 4.0 s',
    );
    // Four whole seconds: the restart side of the boundary.
    expect(ready.positionMs, inInclusiveRange(4000, 4999));
    await audio.skipToPrevious();
    final restarted = await reaches(
      late,
      (e) => e.startCount > ready.startCount && e.positionMs < 1000,
      reason: 'restarted',
    );
    expect(restarted.index, 1);
  });

  testWidgets('Next on the last entry stops with the reason nextAtEnd', (
    tester,
  ) async {
    final wav = await _toneWav('six_seconds', const Duration(seconds: 6));
    List<EngineItem> items(String q) => [
      EngineItem(id: '$q:0', uri: wav),
      EngineItem(id: '$q:1', uri: wav),
    ];
    addTearDown(() => audio.setRepeatMode(EngineRepeatMode.off));

    // Repeat off, then one: Next ignores repeat one (`pq_next`), so both
    // stop at the end of the queue, the queue and the index kept.
    for (final mode in [EngineRepeatMode.off, EngineRepeatMode.one]) {
      final q = 'it-next-end-${mode.name}';
      await audio.setRepeatMode(mode);
      await audio.setQueue(q, items(q), startIndex: 1);
      await audio.play();
      final playing = await reaches(
        q,
        (e) => e.isPlaying && e.index == 1,
        reason: 'playing the last entry ($mode)',
      );
      expect(playing.stopReason, isNull);
      await audio.skipToNext();
      final idle = await reaches(
        q,
        (e) => e.status == EngineStatus.idle,
        reason: 'idle after Next ($mode)',
      );
      expect(idle.stopReason, EngineStopReason.nextAtEnd, reason: '$mode');
      expect(idle.index, 1);
      expect(idle.queueLength, 2);
      expect(idle.errorMessage, isNull);
      expect(idle.playWhenReady, isFalse);
      // Remembered on disk for a launch after the process died.
      expect((await audio.getQueue()).endedQueueId, q, reason: '$mode');

      // A start drops the reason, and the ended queue is not ended any more.
      await audio.play();
      final again = await reaches(
        q,
        (e) => e.status != EngineStatus.idle,
        reason: 'loading again after play ($mode)',
      );
      expect(again.stopReason, isNull);
      expect((await audio.getQueue()).endedQueueId, isNull, reason: '$mode');
      await audio.pause();
    }

    // A new queue drops the ended one.
    const next = 'it-next-end-new';
    await audio.setRepeatMode(EngineRepeatMode.off);
    await audio.setQueue(next, items(next), startIndex: 1);
    await reaches(next, (e) => e.status == EngineStatus.ready, reason: 'ready');
    await audio.skipToNext();
    await reaches(next, (e) => e.status == EngineStatus.idle, reason: 'ended');
    expect((await audio.getQueue()).endedQueueId, next);
    const fresh = 'it-next-end-fresh';
    await audio.setQueue(fresh, items(fresh));
    expect((await audio.getQueue()).endedQueueId, isNull);
    await audio.skipTo(1);
    await audio.skipToNext();
    await reaches(fresh, (e) => e.status == EngineStatus.idle, reason: 'ended');
    await audio.clear();
    expect((await audio.getQueue()).endedQueueId, isNull, reason: 'clear');

    // Repeat all: Next on the last entry wraps; no stop, no reason.
    const all = 'it-next-end-all';
    await audio.setRepeatMode(EngineRepeatMode.all);
    await audio.setQueue(all, items(all), startIndex: 1);
    await audio.play();
    await reaches(all, (e) => e.isPlaying && e.index == 1, reason: 'playing');
    await audio.skipToNext();
    final wrapped = await reaches(
      all,
      (e) => e.round == 1 && e.index == 0,
      reason: 'wrapped',
    );
    expect(wrapped.status, isNot(EngineStatus.idle));
    expect(wrapped.stopReason, isNull);
  });

  testWidgets('a wrong next round is refused', (tester) async {
    final flac = await media.flacItem();
    final mp3 = await media.mp3Item();
    const q = 'it-round';
    await audio.setQueue(q, [
      EngineItem(id: '$q:0', uri: flac.uri),
      EngineItem(id: '$q:1', uri: mp3.uri),
    ]);
    await reaches(q, (e) => e.status == EngineStatus.ready, reason: 'ready');

    Matcher refused(String code) =>
        throwsA(isA<PlatformException>().having((e) => e.code, 'code', code));
    await expectLater(audio.setNextRound(0, ['$q:0']), refused('bad-round'));
    await expectLater(
      audio.setNextRound(0, ['$q:0', '$q:0']),
      refused('bad-round'),
    );
    await expectLater(
      audio.setNextRound(0, ['$q:0', 'other:1']),
      refused('bad-round'),
    );
    // For a round the queue is not in.
    await expectLater(
      audio.setNextRound(1, ['$q:1', '$q:0']),
      refused('stale-round'),
    );
    // The right order, and none, are taken.
    await audio.setNextRound(0, ['$q:1', '$q:0']);
    await audio.setNextRound(0, null);
  });
}

/// A mono 16-bit 44.1 kHz WAV of a quiet 440 Hz tone, [length] long, in the
/// temporary folder; its file URI. Made here rather than bundled: the
/// bundled fixtures are all shorter than the 4 s skip-back boundary.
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
  final file = File('${Directory.systemTemp.path}/neupod_contract/$name.wav');
  await file.parent.create(recursive: true);
  await file.writeAsBytes(bytes.buffer.asUint8List(), flush: true);
  return file.uri.toString();
}
