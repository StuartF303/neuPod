// SPDX-License-Identifier: MPL-2.0

// The iOS engine's own phase 4 checks (AudioEngine.swift, the package
// README "iOS engine package: fill in"), on the simulator: the joins the
// engine pre-schedules (repeat one's restart, repeat all's wrap into the
// next round) are sample-exact in the PCM capture, a mode change lets a
// failed entry the queue reached be skipped (the firmware's service()
// poll), the lock screen's Next on the last entry gives its stop reason,
// and the output is reported with the achieved rate. The
// platform-neutral rules are in the other playback tests. Runs on iOS only.
//
// A capture the output dropped out of (an audio overload, see
// untilUndisturbed in support/engine_driver.dart) is not measured: the case
// is set up again, at most three times.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:neupod/audio/test_media.dart';
import 'package:neupod_audio/neupod_audio.dart';

import 'support/engine_driver.dart'
    show afterXcTestStarted, underCapture, untilUndisturbed;

const _timeout = Duration(seconds: 30);
const _rate = 44100;

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  if (!Platform.isIOS) {
    test('iOS engine checks', () {}, skip: 'iOS only');
    return;
  }

  // As in playback_test.dart: under `xcodebuild test` iOS turns
  // accessibility on moments after launch; wait for it.
  setUpAll(() async {
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (!binding.platformDispatcher.semanticsEnabled &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  });

  final audio = NeupodAudio();

  Future<void> reset() async {
    await audio.stopPcmCapture();
    await audio.clear();
    await audio.setRepeatMode(EngineRepeatMode.off);
    await audio.setGapless(true);
  }

  // XCTest's own start inside the app stands the main thread still for up
  // to about 2 s; wait it out before the plays, whose waits are set against
  // the tracks' lengths (as alac_flac_test.dart does).
  setUpAll(() async {
    // ignore: avoid_print
    print(await afterXcTestStarted(audio));
  });
  setUp(reset);
  tearDownAll(reset);

  Future<EngineEvent> reaches(
    String queueId,
    bool Function(EngineEvent e) test, {
    required String reason,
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
          '$reason not reached; last: index ${last?.index}, '
          'status ${last?.status}, round ${last?.round}, '
          'start ${last?.startCount}, error ${last?.errorMessage}',
        ),
      );
    } finally {
      await sub.cancel();
    }
  }

  Future<String> capturePath(String name) async {
    final file = File(
      '${Directory.systemTemp.path}/neupod_ios_engine/$name.wav',
    );
    await file.parent.create(recursive: true);
    if (file.existsSync()) file.deleteSync();
    return file.path;
  }

  testWidgets('repeat one restarts a FLAC gaplessly, sample for sample', (
    tester,
  ) async {
    final flac = await const TestMedia().flacItem();
    const q = 'ios-repeat-one';
    final path = await capturePath(q);
    // Set up from scratch each attempt (repeat one, the capture, the start
    // counts); a play the output dropped out of is played again.
    final (
      :cap,
      :startsBefore,
      :startsAfter,
      :counts,
    ) = await untilUndisturbed(q, () async {
      await audio.setRepeatMode(EngineRepeatMode.one);
      await audio.startPcmCapture(
        path,
        maxDuration: const Duration(seconds: 10),
      );
      PcmCapture? cap;
      late EngineEvent first;
      late int startsBefore;
      late int startsAfter;
      final counts = <int>[];
      final sub = audio.events.listen((e) {
        if (e.queueId == q && (counts.isEmpty || counts.last != e.startCount)) {
          counts.add(e.startCount);
        }
      });
      try {
        await audio.setQueue(q, [EngineItem(id: '$q:0', uri: flac.uri)]);
        first = await reaches(
          q,
          (e) => e.status == EngineStatus.ready,
          reason: 'ready',
        );
        await audio.play();
        // Two restarts: three plays of the entry back to back.
        final again = await reaches(
          q,
          (e) => e.startCount >= first.startCount + 2,
          reason: 'two repeat-one restarts',
        );
        expect(again.index, 0);
        expect(again.round, 0);
        // Stop the capture while playing (it drains what was rendered),
        // with the count read on either side: every start counted before
        // the stop is in the capture; one counted during it may be.
        startsBefore = (await audio.getState()).startCount - first.startCount;
        cap = await audio.stopPcmCapture();
        startsAfter = (await audio.getState()).startCount - first.startCount;
      } finally {
        cap ??= await audio.stopPcmCapture();
        await audio.pause();
        await sub.cancel();
      }
      expect(cap, isNotNull);
      final captured = cap!;
      return (
        (
          cap: captured,
          startsBefore: startsBefore,
          startsAfter: startsAfter,
          counts: counts,
        ),
        captured,
      );
    }, reset: reset);
    final marks = cap.marks.where((m) => m.itemId == '$q:0').toList();
    // ignore: avoid_print
    print(
      'IOS repeat-one capture: ${cap.sampleRate} Hz ${cap.channelCount} ch '
      '${cap.bitsPerSample}-bit float ${cap.isFloat}, ${cap.frameCount} '
      'frames, marks ${marks.map((m) => m.frame)}',
    );
    expect(cap.isFloat, isTrue);
    expect(cap.bitsPerSample, 32);
    expect(cap.sampleRate, _rate);
    // Exactly one start per restart: the count moved one at a time, and
    // each start is one play in the capture (the first play is no restart:
    // play only resumes a loaded entry).
    expect(startsBefore, greaterThanOrEqualTo(2));
    for (var i = 1; i < counts.length; i++) {
      expect(counts[i] - counts[i - 1], 1, reason: 'start counts $counts');
    }
    // The upper bound allows one play more than counted: a play's start is
    // counted when the one before it has played out (`.dataPlayedBack`),
    // a little after its first buffer has reached the capture.
    expect(
      marks.length - 1,
      inInclusiveRange(startsBefore, startsAfter + 1),
      reason: 'one play per start ($startsBefore to $startsAfter starts)',
    );
    final length = marks[1].frame - marks[0].frame;
    expect(length, greaterThan(0));
    expect(
      marks[2].frame - marks[1].frame,
      length,
      reason: 'each repeat starts right where the last one ended',
    );
    final wav = await _FloatWav.read(path);
    expect(wav.frames, cap.frameCount);
    // The second play is the first again, exactly: no frame lost or added
    // at the join.
    var worst = 0.0;
    for (var i = 0; i < length; i++) {
      for (var c = 0; c < wav.channels; c++) {
        final d =
            (wav.at(marks[0].frame + i, c) - wav.at(marks[1].frame + i, c))
                .abs();
        if (d > worst) worst = d;
      }
    }
    expect(worst, 0.0, reason: 'the repeat matches the first play exactly');
  });

  testWidgets('repeat all wraps into the next round gaplessly', (tester) async {
    const la = 17640; // 0.4 s
    const lb = 13230; // 0.3 s
    final a = await _noiseWav('wrap_a', 0, la);
    final b = await _noiseWav('wrap_b', la, lb);
    const q = 'ios-wrap';
    final path = await capturePath(q);
    // Set up from scratch each attempt (repeat all, the queue, the next
    // round, the capture); a play the output dropped out of is played again.
    final (:cap, :queue) = await untilUndisturbed(q, () async {
      await audio.setRepeatMode(EngineRepeatMode.all);
      final (_, cap) = await underCapture(
        audio,
        path,
        () async {
          await audio.setQueue(q, [
            EngineItem(id: '$q:a', uri: a),
            EngineItem(id: '$q:b', uri: b),
          ]);
          await reaches(
            q,
            (e) => e.status == EngineStatus.ready,
            reason: 'ready',
          );
          // The next round opens with b: b plays twice in a row across the
          // wrap.
          await audio.setNextRound(0, ['$q:b', '$q:a']);
          await audio.play();
          final wrapped = await reaches(
            q,
            (e) => e.round == 1 && e.index == 1,
            reason: 'the wrap, then a in the new round',
          );
          expect(wrapped.itemId, '$q:a');
          await Future<void>.delayed(const Duration(milliseconds: 300));
        },
        max: const Duration(seconds: 10),
        holdAtEnd: true,
      );
      return ((cap: cap, queue: await audio.getQueue()), cap);
    }, reset: reset);
    expect(queue.items.map((i) => i.id), ['$q:b', '$q:a']);
    final marks = cap.marks.map((m) => '${m.itemId}@${m.frame}').toList();
    // ignore: avoid_print
    print('IOS wrap capture marks: $marks');
    expect(cap.marks.length, greaterThanOrEqualTo(4));
    final m = cap.marks;
    expect(m.take(4).map((x) => x.itemId), ['$q:a', '$q:b', '$q:b', '$q:a']);
    expect(m[1].frame - m[0].frame, la, reason: 'a, then b with no gap');
    expect(m[2].frame - m[1].frame, lb, reason: 'the wrap joins with no gap');
    expect(m[3].frame - m[2].frame, lb);
    final wav = await _FloatWav.read(path);
    // Every frame from a's mark on is the source: a, b, b, a.
    final expected = [
      for (var i = 0; i < la; i++) _noise(i),
      for (var r = 0; r < 2; r++)
        for (var i = 0; i < lb; i++) _noise(la + i),
      for (var i = 0; i < 1000; i++) _noise(i),
    ];
    var firstBad = -1;
    for (var i = 0; i < expected.length; i++) {
      if (wav.at(m[0].frame + i, 0) != expected[i] / 32768) {
        firstBad = i;
        break;
      }
    }
    expect(firstBad, -1, reason: 'the capture is the source, frame for frame');
  });

  testWidgets('repeat all set on a failed entry the queue reached skips it', (
    tester,
  ) async {
    final good = await _noiseWav('fail_good', 0, 8820);
    final bad = await _damaged('fail_bad');
    const q = 'ios-mode-skip';
    await audio.setQueue(q, [
      EngineItem(id: '$q:0', uri: good),
      EngineItem(id: '$q:1', uri: bad),
    ]);
    final state = await audio.getState();
    expect(state.skipsUnplayable, isTrue);
    await audio.play();
    // Repeat off and nothing after it: the failed entry stays failed.
    final failed = await reaches(
      q,
      (e) => e.index == 1 && e.errorMessage != null,
      reason: 'the error on the last entry',
    );
    expect(failed.round, 0);
    // Now it may wrap: the firmware's next poll would skip it.
    await audio.setRepeatMode(EngineRepeatMode.all);
    final skipped = await reaches(
      q,
      (e) => e.round == 1 && e.index == 0 && e.errorMessage == null,
      reason: 'skipped by the wrap',
    );
    // One start: the skip into the next round, which opens on entry 0.
    expect(skipped.startCount, failed.startCount + 1);
  });

  testWidgets('the lock screen\'s Next on the last entry stops with '
      'nextAtEnd, and wraps under repeat all', (tester) async {
    final flac = await const TestMedia().flacItem();
    List<EngineItem> items(String q) => [
      EngineItem(id: '$q:0', uri: flac.uri),
      EngineItem(id: '$q:1', uri: flac.uri),
    ];
    // Paused, so the short fixture does not end by itself meanwhile.
    const q = 'ios-remote-next';
    await audio.setQueue(q, items(q), startIndex: 1);
    await reaches(
      q,
      (e) => e.status == EngineStatus.ready && e.index == 1,
      reason: 'ready on the last entry',
    );
    // Offered on the last entry too, as the device's Next is.
    expect((await audio.getSessionInfo()).commands, contains('next'));
    // Through the handler MPRemoteCommandCenter calls (NowPlaying.swift):
    // the lock screen's, a headset's and Bluetooth's Next.
    expect(await audio.debugEngine('remote:next'), 'next sent');
    final idle = await reaches(
      q,
      (e) => e.status == EngineStatus.idle,
      reason: 'idle after the remote Next',
    );
    expect(idle.stopReason, EngineStopReason.nextAtEnd);
    expect(idle.index, 1);
    expect(idle.queueLength, 2);
    expect(idle.errorMessage, isNull);

    const all = 'ios-remote-next-all';
    await audio.setRepeatMode(EngineRepeatMode.all);
    await audio.setQueue(all, items(all), startIndex: 1);
    await reaches(
      all,
      (e) => e.status == EngineStatus.ready && e.index == 1,
      reason: 'ready on the last entry (repeat all)',
    );
    expect(await audio.debugEngine('remote:next'), 'next sent');
    final wrapped = await reaches(
      all,
      (e) => e.round == 1 && e.index == 0,
      reason: 'wrapped by the remote Next',
    );
    expect(wrapped.stopReason, isNull);
  });

  // The other remote commands, through the handlers MPRemoteCommandCenter
  // calls (NowPlaying.swift), on a 6 s file, paused unless the case plays.

  testWidgets('the lock screen\'s Previous mid-queue: before 4 s it goes '
      'back, from 4 s it restarts (pq_prev)', (tester) async {
    final long = await _noiseWav('remote_long', 0, _rate * 6);
    // The rule counts whole seconds played: floor(position s) > 3 restarts.
    Future<EngineEvent> previousFrom(String q, int atMs) async {
      await audio.setQueue(
        q,
        [EngineItem(id: '$q:0', uri: long), EngineItem(id: '$q:1', uri: long)],
        startIndex: 1,
        startPositionMs: atMs,
      );
      final ready = await reaches(
        q,
        (e) => e.status == EngineStatus.ready && e.index == 1,
        reason: 'ready on entry 1 at $atMs ms',
      );
      expect(ready.playWhenReady, isFalse);
      expect(ready.positionMs, closeTo(atMs, 1));
      expect(await audio.debugEngine('remote:previous'), 'previous sent');
      final moved = await reaches(
        q,
        (e) =>
            e.startCount == ready.startCount + 1 &&
            e.status == EngineStatus.ready,
        reason: 'the remote Previous from $atMs ms',
      );
      expect(moved.positionMs, 0, reason: '$moved');
      expect(moved.playWhenReady, isFalse, reason: 'still paused: $moved');
      expect(moved.errorMessage, isNull);
      return moved;
    }

    final back = await previousFrom('ios-remote-prev-3950', 3950);
    expect(back.index, 0, reason: '3.95 s: the previous entry');
    final restarted = await previousFrom('ios-remote-prev-4050', 4050);
    expect(restarted.index, 1, reason: '4.05 s: the same entry, restarted');
  });

  testWidgets('the lock screen\'s play, pause and a headset\'s play/pause', (
    tester,
  ) async {
    final long = await _noiseWav('remote_long', 0, _rate * 6);
    const q = 'ios-remote-transport';
    await audio.setQueue(q, [EngineItem(id: '$q:0', uri: long)]);
    final ready = await reaches(
      q,
      (e) => e.status == EngineStatus.ready,
      reason: 'ready',
    );
    expect(ready.playWhenReady, isFalse);
    final commands = (await audio.getSessionInfo()).commands;
    expect(commands, containsAll(['play', 'pause']));

    Future<EngineEvent> send(String command, bool playing) async {
      expect(await audio.debugEngine('remote:$command'), '$command sent');
      final e = await reaches(
        q,
        (e) => e.playWhenReady == playing && e.isPlaying == playing,
        reason: '${playing ? 'playing' : 'paused'} after $command',
      );
      expect(e.status, EngineStatus.ready, reason: '$e');
      expect(e.startCount, ready.startCount, reason: 'no new start: $e');
      expect(e.index, 0);
      return e;
    }

    /// Polls the position until it passes [ms]: the output really plays
    /// (and renders) again; returns the first read.
    Future<int> playsPast(int ms) async {
      final first = (await audio.getState()).positionMs;
      final deadline = DateTime.now().add(_timeout);
      var now = first;
      while (now <= ms && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        now = (await audio.getState()).positionMs;
      }
      expect(now, greaterThan(ms), reason: 'never played past $ms ms');
      return first;
    }

    await send('play', true);
    // Played a little first, so the pause has a position to hold.
    await playsPast(200);
    final paused = await send('pause', false);
    expect(paused.positionMs, greaterThan(0));
    await send('togglePlayPause', true);
    // A pause sent at once after a resume held a position 22 ms behind the
    // first one (CI: paused at 213 ms, again at 191 ms): before the
    // output's first render the node's time seems to read one IO buffer
    // back. So the second pause comes once the position has moved on.
    final first = await playsPast(paused.positionMs);
    // ignore: avoid_print
    print(
      'IOS resumed: first read $first ms, paused at '
      '${paused.positionMs} ms',
    );
    final again = await send('togglePlayPause', false);
    expect(again.positionMs, greaterThan(paused.positionMs));
    expect(again.positionMs, lessThan(6000));
  });

  testWidgets('the lock screen\'s scrub moves to the position', (tester) async {
    final long = await _noiseWav('remote_long', 0, _rate * 6);
    const q = 'ios-remote-seek';
    await audio.setQueue(q, [EngineItem(id: '$q:0', uri: long)]);
    final ready = await reaches(
      q,
      (e) => e.status == EngineStatus.ready,
      reason: 'ready',
    );
    expect((await audio.getSessionInfo()).commands, contains('seek'));
    expect(await audio.debugEngine('remote:seek:2500'), 'seek sent');
    final moved = await reaches(
      q,
      (e) => e.status == EngineStatus.ready && e.positionMs != 0,
      reason: 'moved by the scrub',
    );
    expect(moved.positionMs, closeTo(2500, 1));
    expect(moved.playWhenReady, isFalse, reason: 'still paused: $moved');
    expect(moved.startCount, ready.startCount, reason: 'a seek starts nothing');
    expect(moved.index, 0);
    expect((await audio.getSessionInfo()).positionMs, closeTo(2500, 1));
  });

  testWidgets('the output names the route and the achieved rate', (
    tester,
  ) async {
    final tone = await _noiseWav('route', 0, _rate * 2);
    const q = 'ios-output';
    await audio.setQueue(q, [EngineItem(id: '$q:0', uri: tone)]);
    await audio.play();
    final playing = await reaches(q, (e) => e.isPlaying, reason: 'playing');
    final out = playing.output;
    // ignore: avoid_print
    print(
      'IOS output: route ${out.route.name}, name ${out.name}, '
      'rate ${out.sampleRate}, depth ${out.bitDepth}',
    );
    expect(out.route, isNot(EngineRoute.unknown));
    expect(out.name, isNotNull);
    expect(out.sampleRate, isNotNull);
    expect(out.sampleRate, greaterThan(0));
    expect(out.bitDepth, isNull, reason: 'iOS does not report the depth');
    await audio.pause();
  });
}

/// The test signal: deterministic noise, never periodic, so a frame lost or
/// added anywhere shows. Sample [i] of the whole signal, 16-bit.
int _noise(int i) {
  final x = (i * 2654435761) & 0xffffffff;
  return ((x >> 16) & 0x0fff) - 0x800;
}

/// A mono 16-bit 44.1 kHz WAV holding frames [from] .. [from] + [frames] of
/// [_noise]; its file URI.
Future<String> _noiseWav(String name, int from, int frames) async {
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
    ..setUint16(20, 1, Endian.little)
    ..setUint16(22, 1, Endian.little)
    ..setUint32(24, _rate, Endian.little)
    ..setUint32(28, _rate * 2, Endian.little)
    ..setUint16(32, 2, Endian.little)
    ..setUint16(34, 16, Endian.little);
  ascii(36, 'data');
  bytes.setUint32(40, frames * 2, Endian.little);
  for (var i = 0; i < frames; i++) {
    bytes.setInt16(44 + i * 2, _noise(from + i), Endian.little);
  }
  final file = File('${Directory.systemTemp.path}/neupod_ios_engine/$name.wav');
  await file.parent.create(recursive: true);
  await file.writeAsBytes(bytes.buffer.asUint8List(), flush: true);
  return file.uri.toString();
}

/// A file no decoder opens: a FLAC marker and then nothing a decoder reads.
Future<String> _damaged(String name) async {
  final file = File(
    '${Directory.systemTemp.path}/neupod_ios_engine/$name.flac',
  );
  await file.parent.create(recursive: true);
  await file.writeAsBytes([
    ...'fLaC'.codeUnits,
    for (var i = 0; i < 4096; i++) (i * 37 + 11) & 0xff,
  ], flush: true);
  return file.uri.toString();
}

/// The capture: a canonical WAV of 32-bit IEEE float samples.
class _FloatWav {
  _FloatWav(this.channels, this.samples);

  final int channels;
  final Float32List samples;

  int get frames => samples.length ~/ channels;

  double at(int frame, int channel) => samples[frame * channels + channel];

  static Future<_FloatWav> read(String path) async {
    final raw = await File(path).readAsBytes();
    final data = ByteData.sublistView(raw);
    expect(String.fromCharCodes(raw.sublist(0, 4)), 'RIFF');
    var at = 12;
    var channels = 0;
    while (at + 8 <= raw.length) {
      final id = String.fromCharCodes(raw.sublist(at, at + 4));
      final size = data.getUint32(at + 4, Endian.little);
      if (id == 'fmt ') {
        expect(data.getUint16(at + 8, Endian.little), 3, reason: 'IEEE float');
        channels = data.getUint16(at + 10, Endian.little);
      } else if (id == 'data') {
        final count = size ~/ 4;
        final out = Float32List(count);
        for (var i = 0; i < count; i++) {
          out[i] = data.getFloat32(at + 8 + i * 4, Endian.little);
        }
        return _FloatWav(channels, out);
      }
      at += 8 + size;
    }
    throw const FormatException('no data chunk');
  }
}
