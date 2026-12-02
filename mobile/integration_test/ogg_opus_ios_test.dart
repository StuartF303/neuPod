// SPDX-License-Identifier: MPL-2.0

// Ogg Vorbis and Ogg Opus on iOS through the bundled Xiph decoders (owner
// decision 5, decision 0015): the format the engine reports, the exact
// length (the Vorbis granule and the Opus pre-skip and end granule trimmed),
// playback ending on time, a seek, the gapless Vorbis pair joined without a
// reload, the decoder chosen by content rather than by name, and a damaged
// file failing as unplayable. Fixtures and their expected values:
// integration_test/assets/audio (README.md, manifest.json).
//
// The timed plays run under the engine's PCM capture, read for its dropouts:
// a play the output dropped out of (an audio overload, which ends it early
// by the clock; see untilUndisturbed in support/engine_driver.dart) is not
// measured, and the case is set up again, at most three times.
//
// The playback tests are iOS only: Android plays Ogg through Media3, which
// its own engine work checks. The unreadable-file test runs on both.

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
final _notIos = !Platform.isIOS;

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
  setUp(audio.clear);
  tearDownAll(audio.clear);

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

  /// The engine's duration for [frames] at [rate]: it reports whole
  /// milliseconds, truncated (AudioEngine.durationMs).
  int durationMs(String name) {
    final f = manifest[name]!;
    return (f['frames'] as int) * 1000 ~/ (f['rate'] as int);
  }

  /// Copies fixture [name] out of the asset bundle (the engine plays files),
  /// as [as] if given.
  Future<String> fixture(String name, {String? as}) async {
    final file = File(
      '${Directory.systemTemp.path}/neupod_ogg_it/${as ?? name}',
    );
    final data = await rootBundle.load('$_fixtures/$name');
    await file.parent.create(recursive: true);
    await file.writeAsBytes(
      data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
      flush: true,
    );
    return file.uri.toString();
  }

  /// Every event about [queueId], from now, with the time it arrived.
  ({List<(Duration, EngineEvent)> events, Future<void> Function() stop}) record(
    String queueId,
  ) {
    final clock = Stopwatch()..start();
    final events = <(Duration, EngineEvent)>[];
    final sub = audio.events.listen((e) {
      if (e.queueId == queueId) events.add((clock.elapsed, e));
    });
    return (events: events, stop: sub.cancel);
  }

  /// The first state of [queueId] that passes [test], now or later.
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
          'status ${last?.status}, error ${last?.errorMessage}',
        ),
      );
    } finally {
      await sub.cancel();
    }
  }

  // An untimed warm-up, from a copy of its own (as alac_flac_test.dart
  // does): the first play after a simulator boots can stall while iOS
  // brings up audio. The timed checks below keep their bounds.
  setUpAll(() async {
    if (!Platform.isIOS) return;
    const q = 'ogg-warm-up';
    await audio.setQueue(q, [
      EngineItem(
        id: '$q:0',
        uri: await fixture('vorbis_44k_st.ogg', as: 'warm-up.ogg'),
      ),
    ]);
    await reaches(q, (e) => e.status == EngineStatus.ready, reason: 'ready');
    await audio.play();
    await reaches(q, (e) => e.status == EngineStatus.ended, reason: 'warm-up');
    await audio.clear();
    // And XCTest's own start inside the app, which stands the main thread
    // still for up to about 2 s, before anything is timed (as
    // alac_flac_test.dart does).
    debugPrint(await afterXcTestStarted(audio));
  });

  /// Where a timed play's capture goes (read only for its dropouts).
  final capturePath = '${Directory.systemTemp.path}/neupod_ogg_it/timed.wav';

  /// Runs [play] (a timed play, from setting the queue to its end) under a
  /// capture kept only for its dropouts (the engine ends as it would
  /// without one), and returns what it measured once a play had no
  /// dropout. [everyAttempt] checks what does not depend on the clock, on
  /// every attempt, disturbed or not.
  ///
  /// Nor is a play during which the app's main thread stood still for more
  /// than half a second (maxStall and watchingStalls,
  /// support/engine_driver.dart): the events cannot reach the test
  /// meanwhile, so the clock would measure the stall, not the engine.
  Future<T> undisturbed<T>(
    String what,
    Future<T> Function() play, {
    void Function(T measured)? everyAttempt,
  }) async {
    final (measured, stall) = await untilUndisturbed(
      what,
      () async {
        final (played, cap) = await underCapture(
          audio,
          capturePath,
          () => watchingStalls(play),
          max: const Duration(seconds: 5),
        );
        everyAttempt?.call(played.$1);
        return (played, cap);
      },
      reset: audio.clear,
      stallOf: (r) => r.$2,
    );
    debugPrint(
      '$what: the main thread stood still for at most '
      '${stall.inMilliseconds} ms',
    );
    return measured;
  }

  /// Plays [names] as one queue from the top and returns the events, timed.
  Future<List<(Duration, EngineEvent)>> playOnce(
    String q,
    List<String> names,
  ) async {
    await audio.setQueue(q, [
      for (final (i, n) in names.indexed)
        EngineItem(id: '$q:$i', uri: await fixture(n), title: n),
    ]);
    await reaches(q, (e) => e.status == EngineStatus.ready, reason: 'ready');
    final rec = record(q);
    await audio.play();
    await reaches(
      q,
      (e) => e.status == EngineStatus.ended,
      reason: 'ended',
    ).timeout(_timeout);
    await rec.stop();
    return rec.events;
  }

  /// [playOnce], set up again if the output dropped out; [everyAttempt]
  /// as in [undisturbed].
  Future<List<(Duration, EngineEvent)>> playToEnd(
    String q,
    List<String> names, {
    void Function(List<(Duration, EngineEvent)> events)? everyAttempt,
  }) => undisturbed(q, () => playOnce(q, names), everyAttempt: everyAttempt);

  /// When the engine first reported [test] true.
  Duration firstAt(
    List<(Duration, EngineEvent)> events,
    bool Function(EngineEvent e) test,
  ) => events.firstWhere((t) => test(t.$2)).$1;

  void expectFormat(
    EngineEvent e, {
    required String codec,
    required int rate,
    required int channels,
  }) {
    expect(e.errorMessage, isNull);
    expect(e.format?.codec, codec);
    expect(e.format?.sampleRate, rate);
    expect(e.format?.channelCount, channels);
    // Lossy: no source bit depth to show (the format line reads `VORBIS 44.1`).
    expect(e.format?.bitsPerSample, isNull);
  }

  testWidgets('Ogg Vorbis: format, exact length, ends on time', (tester) async {
    const name = 'vorbis_44k_st.ogg';
    const q = 'ogg-vorbis';
    final events = await playToEnd(
      q,
      [name],
      everyAttempt: (events) {
        final playing = events.firstWhere((t) => t.$2.isPlaying).$2;
        expectFormat(playing, codec: 'vorbis', rate: 44100, channels: 2);
        // 44100 frames: exactly 1000 ms. A decoder that kept the codec's
        // padding, or lost the last block, would be off by milliseconds.
        expect(playing.durationMs, durationMs(name));
        expect(playing.durationMs, 1000);
        final ended = events.last.$2;
        expect(ended.errorMessage, isNull);
        expect(ended.positionMs, 1000);
      },
    );

    final start = firstAt(events, (e) => e.isPlaying);
    final end = firstAt(events, (e) => e.status == EngineStatus.ended);
    final took = (end - start).inMilliseconds;
    debugPrint('vorbis: played 1000 ms in $took ms');
    expect(took, inInclusiveRange(900, 1600));
  }, skip: _notIos);

  testWidgets('Ogg Opus: format, exact length with the pre-skip trimmed, '
      'ends on time', (tester) async {
    const name = 'opus_48k_st.opus';
    const q = 'ogg-opus';
    final events = await playToEnd(
      q,
      [name],
      everyAttempt: (events) {
        final playing = events.firstWhere((t) => t.$2.isPlaying).$2;
        expectFormat(playing, codec: 'opus', rate: 48000, channels: 2);
        // 48000 frames once the 312-frame pre-skip and the end padding are
        // trimmed: 1000 ms, not 1006.
        expect(playing.durationMs, durationMs(name));
        expect(playing.durationMs, 1000);
        expect(events.last.$2.errorMessage, isNull);
        expect(events.last.$2.positionMs, 1000);
      },
    );

    final start = firstAt(events, (e) => e.isPlaying);
    final end = firstAt(events, (e) => e.status == EngineStatus.ended);
    final took = (end - start).inMilliseconds;
    debugPrint('opus: played 1000 ms in $took ms');
    expect(took, inInclusiveRange(900, 1600));
  }, skip: _notIos);

  testWidgets('a seek in an Opus file plays the rest and ends on time', (
    tester,
  ) async {
    const q = 'ogg-seek';
    final uri = await fixture('opus_48k_st.opus');
    final events = await undisturbed(q, () async {
      await audio.setQueue(q, [EngineItem(id: '$q:0', uri: uri)]);
      await reaches(q, (e) => e.status == EngineStatus.ready, reason: 'ready');
      await audio.seekTo(600);
      final seeked = await reaches(
        q,
        (e) => e.positionMs == 600,
        reason: 'seeked',
      );
      expect(seeked.errorMessage, isNull);
      final rec = record(q);
      await audio.play();
      await reaches(q, (e) => e.status == EngineStatus.ended, reason: 'ended');
      await rec.stop();
      return rec.events;
    });
    final took =
        (firstAt(events, (e) => e.status == EngineStatus.ended) -
                firstAt(events, (e) => e.isPlaying))
            .inMilliseconds;
    debugPrint('opus from 600 ms: played the last 400 ms in $took ms');
    expect(took, inInclusiveRange(300, 1000));
  }, skip: _notIos);

  testWidgets('the gapless Vorbis pair joins without a reload and ends on '
      'time', (tester) async {
    const a = 'gapless_vorbis_a.ogg';
    const b = 'gapless_vorbis_b.ogg';
    const q = 'ogg-gapless';
    // The engine's own PCM capture (debug builds, decision 0014) measures
    // the join to the frame; the events show B starts without the queue
    // ever leaving ready, and the wall clock that it is on time.
    // A play the output dropped out of is played again (see above). This
    // capture holds the engine at the end (holdAtEnd), as it always has:
    // the file must hold all of B, so `ended` comes before the engine stops
    // and the end time below does not include the stop.
    final (:events, :capture) = await untilUndisturbed(q, () async {
      final (events, capture) = await underCapture(
        audio,
        '${Directory.systemTemp.path}/neupod_ogg_it/join.wav',
        () => playOnce(q, [a, b]),
        max: const Duration(seconds: 3),
        holdAtEnd: true,
      );
      // What does not depend on the clock, on every attempt.
      final first = events.firstWhere((t) => t.$2.isPlaying).$2;
      expectFormat(first, codec: 'vorbis', rate: 44100, channels: 2);
      expect(first.index, 0);
      expect(first.durationMs, durationMs(a)); // 32989 frames: 748 ms

      // Once playing, every event until the end is ready (or the final
      // ended): no load, no error, at the join.
      final start = events.indexWhere((t) => t.$2.isPlaying);
      final run = events.sublist(start).map((t) => t.$2).toList();
      expect(
        run.every(
          (e) =>
              e.errorMessage == null &&
              (e.status == EngineStatus.ready ||
                  e.status == EngineStatus.ended),
        ),
        isTrue,
        reason: 'a gapless join never reloads: ${run.map((e) => e.status)}',
      );
      final second = run.firstWhere((e) => e.index == 1);
      expect(second.durationMs, durationMs(b)); // 33161 frames: 751 ms
      expect(second.startCount, first.startCount + 1);
      expect(second.format?.codec, 'vorbis');
      return ((events: events, capture: capture), capture);
    }, reset: audio.clear);

    final playedAt = firstAt(events, (e) => e.isPlaying);
    final joinAt = firstAt(events, (e) => e.index == 1);
    final endAt = firstAt(events, (e) => e.status == EngineStatus.ended);
    final join = (joinAt - playedAt).inMilliseconds;
    final total = (endAt - playedAt).inMilliseconds;
    debugPrint(
      'gapless vorbis: join at $join ms (748), end at $total ms (1500)',
    );
    expect(join, inInclusiveRange(650, 1250));
    expect(total, inInclusiveRange(1400, 2100));

    // 66150 frames in all, B's first exactly 32989 after A's.
    // (underCapture fails the test if the iOS engine wrote no capture.)
    final marks = {for (final m in capture.marks) m.itemId: m.frame};
    expect(marks['$q:1']! - marks['$q:0']!, 32989);
    expect(capture.frameCount - marks['$q:0']!, greaterThanOrEqualTo(66150));
  }, skip: _notIos);

  testWidgets('the decoder is chosen by content, not by the file name', (
    tester,
  ) async {
    const q = 'ogg-by-content';
    await audio.setQueue(q, [
      EngineItem(
        id: '$q:0',
        uri: await fixture('vorbis_44k_st.ogg', as: 'not_really.m4a'),
      ),
    ]);
    final ready = await reaches(
      q,
      (e) => e.status == EngineStatus.ready || e.errorMessage != null,
      reason: 'ready',
    );
    expectFormat(ready, codec: 'vorbis', rate: 44100, channels: 2);
    expect(ready.durationMs, 1000);
  }, skip: _notIos);

  testWidgets('a damaged Ogg file fails as unplayable, as other files do', (
    tester,
  ) async {
    // The Vorbis fixture cut inside its header packets: the first page is
    // there, so the bundled decoder is chosen, but the stream cannot open.
    final whole = (await rootBundle.load('$_fixtures/vorbis_44k_st.ogg')).buffer
        .asUint8List();
    final cut = File('${Directory.systemTemp.path}/neupod_ogg_it/cut.ogg');
    await cut.parent.create(recursive: true);
    await cut.writeAsBytes(whole.sublist(0, 200), flush: true);
    const q = 'ogg-damaged';
    await audio.setQueue(q, [EngineItem(id: '$q:0', uri: cut.uri.toString())]);
    final failed = await reaches(
      q,
      (e) => e.errorMessage != null,
      reason: 'error',
    );
    debugPrint('damaged ogg: ${failed.errorMessage}');
    expect(failed.index, 0);
    expect(failed.isPlaying, isFalse);
  }, skip: _notIos);

  for (final rate in [4000, 400000]) {
    testWidgets('a Vorbis header claiming $rate Hz is reported unplayable', (
      tester,
    ) async {
      // The fixture with its identification header's rate rewritten and its
      // first page's CRC recomputed, so libvorbis accepts the header (it
      // only requires a rate above 0) and the engine's bounds (8 to 384 kHz,
      // 1 to 8 channels) must refuse it.
      final bytes = Uint8List.fromList(
        (await rootBundle.load('$_fixtures/vorbis_44k_st.ogg')).buffer
            .asUint8List(),
      );
      final packet = 27 + bytes[26];
      expect(
        String.fromCharCodes(bytes.sublist(packet + 1, packet + 7)),
        'vorbis',
      );
      ByteData.sublistView(bytes)
          .setUint32(packet + 12, rate, Endian.little); // the rate field
      final pageLength = packet + bytes.sublist(27, packet).fold<int>(0, _sum);
      bytes.setRange(22, 26, [0, 0, 0, 0]);
      ByteData.sublistView(bytes)
          .setUint32(22, _oggCrc(bytes.sublist(0, pageLength)), Endian.little);
      final file = File(
        '${Directory.systemTemp.path}/neupod_ogg_it/rate_$rate.ogg',
      );
      await file.parent.create(recursive: true);
      await file.writeAsBytes(bytes, flush: true);

      final q = 'ogg-rate-$rate';
      await audio.setQueue(q, [
        EngineItem(id: '$q:0', uri: file.uri.toString()),
      ]);
      final failed = await reaches(
        q,
        (e) => e.errorMessage != null,
        reason: 'error',
      );
      debugPrint('rate $rate: ${failed.errorMessage}');
      expect(failed.errorMessage, contains('unsupported format'));
      expect(failed.errorMessage, contains('$rate Hz'));
      expect(failed.isPlaying, isFalse);
    }, skip: _notIos);
  }

  testWidgets('a file that is not audio at all, named .ogg, is reported '
      'unplayable', (tester) async {
    final junk = File('${Directory.systemTemp.path}/neupod_ogg_it/junk.ogg');
    await junk.parent.create(recursive: true);
    await junk.writeAsBytes(
      List.generate(4096, (i) => (i * 7919) & 0xff),
      flush: true,
    );
    const q = 'ogg-junk';
    await audio.setQueue(q, [EngineItem(id: '$q:0', uri: junk.uri.toString())]);
    final failed = await reaches(
      q,
      (e) => e.errorMessage != null,
      reason: 'error',
    );
    expect(failed.index, 0);
    expect(failed.isPlaying, isFalse);
  });
}

int _sum(int a, int b) => a + b;

/// The Ogg page checksum: CRC-32 with polynomial 0x04c11db7, not reflected,
/// starting from 0, over the page with its checksum field zeroed (RFC 3533).
int _oggCrc(List<int> page) {
  var crc = 0;
  for (final byte in page) {
    crc ^= byte << 24;
    for (var i = 0; i < 8; i++) {
      crc = (crc & 0x80000000) != 0
          ? ((crc << 1) ^ 0x04c11db7) & 0xffffffff
          : (crc << 1) & 0xffffffff;
    }
  }
  return crc;
}
