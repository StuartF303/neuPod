// SPDX-License-Identifier: MPL-2.0

// ALAC (16-bit 44.1 kHz, 24-bit 48 kHz) and 24-bit/192 kHz FLAC through the
// app's engine (decision 0016; phase 4 "Each format decodes"). On Android,
// ALAC goes through Apple's decoder (the engine's AlacAudioRenderer) and FLAC
// through Media3's own path; on iOS both go through AVAudioFile. On both, each
// file plays at its own rate and depth as the engine reports it, lasts as long
// as its frames say, and ends on time; two ALAC tracks play back to back. A
// damaged ALAC file reports an error on Android; on iOS AVAudioFile plays it
// to its end with no error (decision 0016, open), so that test is skipped
// there with the reason. The codec names differ by platform
// (Android's MIME types, iOS's short names). The exact samples are checked on
// Android by the package's instrumented test (AlacFlacDecodeTest.kt), which
// sees the decoded PCM.
//
// On iOS a timed play during which the output dropped out (an audio
// overload, which a loaded CI simulator has: see EngineDriver.undisturbed)
// is not measured: the play runs under the engine's PCM capture only to
// read its dropouts, and is set up again, up to three times. A play
// without a dropout is checked as before. Android reports no dropouts.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:neupod/audio/neupod_player.dart';
import 'package:neupod/domain/playback/player_state.dart';
import 'package:neupod/domain/playback/queue_item.dart';
import 'package:neupod_audio/neupod_audio.dart';

import 'support/engine_driver.dart' show maxAttempts;

const _timeout = Duration(seconds: 30);
const _assets = 'integration_test/assets/audio';

/// Wall-clock slack for "ends on time": the engine reports `ended` once the
/// audio track has played out, and the event then crosses the session and
/// the platform channel.
const _lateBy = Duration(milliseconds: 1500);

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  // Under `xcodebuild test` (ios/RunnerTests) the tests start as the app
  // launches, and iOS turns accessibility on moments later; wait for it so
  // the binding's SemanticsHandle does not open inside a test (as in
  // playback_test.dart).
  setUpAll(() async {
    if (!Platform.isIOS) return;
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (!binding.platformDispatcher.semanticsEnabled &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  });

  final audio = NeupodAudio();
  final player = NeupodPlayer(audio);

  Future<PlayerState> until(
    bool Function(PlayerState s) test, {
    String? reason,
  }) => player.states
      .firstWhere(test)
      .timeout(
        _timeout,
        onTimeout: () => throw TimeoutException(
          '${reason ?? 'state'} not reached; last: ${player.state}',
        ),
      );

  Future<Map<String, Object?>> manifest(String name) async {
    final json = jsonDecode(
      await rootBundle.loadString('$_assets/manifest.json'),
    ) as Map<String, Object?>;
    return (json['files']! as List<Object?>)
        .cast<Map<String, Object?>>()
        .firstWhere((f) => f['path'] == name);
  }

  /// Copies a fixture out of the asset bundle: the engine plays file URIs.
  Future<File> copy(String name, {String? as}) async {
    final file = File(
      '${Directory.systemTemp.path}/neupod_alac_flac/${as ?? name}',
    );
    final data = await rootBundle.load('$_assets/$name');
    await file.parent.create(recursive: true);
    await file.writeAsBytes(
      data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
      flush: true,
    );
    return file;
  }

  Future<QueueItem> item(String name, {String? id}) async => QueueItem(
    id: id ?? 'fixture:$name',
    uri: (await copy(name)).uri.toString(),
    title: name,
  );

  // An untimed warm-up: the first file of a run starts on a simulator just
  // booted, where the first play can stall for seconds (CI saw 7.3 s for a
  // 1 s file, the 16-bit one) while iOS brings up audio. Playing both ALAC
  // fixtures to their end first, untimed, makes the timed checks below
  // measure the engine, not the boot; the slack ([_lateBy]) stays as it was
  // (decision 0016).
  setUpAll(() async {
    for (final name in ['alac16_44k_st.m4a', 'alac24_48k_st.m4a']) {
      // A copy of its own: the timed test of the same fixture then opens a
      // file the warm-up never touched.
      final file = await copy(name, as: 'warm-up_$name');
      await player.setQueue([
        QueueItem(id: 'warm-up:$name', uri: file.uri.toString(), title: name),
      ]);
      await player.play();
      await until(
        (s) => s.status == PlaybackStatus.ended,
        reason: 'warm-up with $name',
      );
    }
    await player.setQueue(const []);
  });

  setUp(() => player.setQueue(const []));

  /// Runs [play] (a timed play, from setting the queue to its end) and
  /// returns what it measured, once a play had no output dropout; at most
  /// [maxAttempts] times. On iOS each play runs under a PCM capture, kept
  /// only for its dropouts (EngineDriver.undisturbed says why a play with
  /// one is not measured). Android has no such signal: it plays once.
  Future<T> undisturbed<T>(String what, Future<T> Function() play) async {
    if (!Platform.isIOS) return play();
    final path = '${Directory.systemTemp.path}/neupod_capture/alac_flac.wav';
    await File(path).parent.create(recursive: true);
    final seen = <String>[];
    for (var i = 1; i <= maxAttempts; i++) {
      await audio.startPcmCapture(
        path,
        maxDuration: const Duration(seconds: 5),
      );
      final T result;
      PcmCapture? cap;
      try {
        result = await play();
      } finally {
        cap = await audio.stopPcmCapture();
      }
      if (cap == null) throw StateError('$what: no capture was running');
      if (cap.dropouts.isEmpty) return result;
      final line =
          'attempt $i of $maxAttempts: the output dropped out at capture '
          'frame(s) ${cap.dropouts}';
      // ignore: avoid_print
      print('DROPOUT $what: $line; setting the case up again');
      seen.add(line);
      await player.setQueue(const []);
    }
    throw StateError(
      '$what: the output dropped out in every attempt, nothing measured: '
      '${seen.join('; ')}',
    );
  }

  /// Plays [name] alone and checks the format, the duration and the end.
  Future<void> playsToItsEnd(String name, String codec) async {
    final entry = await manifest(name);
    final rate = entry['rate']! as int;
    final frames = entry['frames']! as int;
    final expected = Duration(microseconds: frames * 1000000 ~/ rate);

    final queue = [await item(name)];
    final (playing, ended, elapsed) = await undisturbed(name, () async {
      await player.setQueue(queue);
      await player.play();
      final playing = await until((s) => s.isPlaying, reason: '$name playing');
      final clock = Stopwatch()..start();
      final ended = await until(
        (s) => s.status == PlaybackStatus.ended,
        reason: '$name ended',
      );
      clock.stop();
      return (playing, ended, clock.elapsed);
    });
    expect(playing.error, isNull);
    debugPrint('$name playing: ${playing.format}');
    expect(playing.format?.codec, Platform.isAndroid ? 'audio/$codec' : codec);
    expect(playing.format?.sampleRate, rate);
    expect(playing.format?.channelCount, entry['channels']);
    expect(playing.format?.bitsPerSample, entry['bits']);
    expect(ended.error, isNull);
    expect(
      ended.duration?.inMilliseconds,
      closeTo(expected.inMilliseconds, 5),
      reason: 'duration of $frames frames at $rate Hz',
    );
    // Not cut short (the sink played every frame), and not stalled.
    expect(
      elapsed,
      greaterThanOrEqualTo(expected - const Duration(milliseconds: 150)),
    );
    expect(elapsed, lessThanOrEqualTo(expected + _lateBy));
  }

  testWidgets('ALAC 16-bit 44.1 kHz plays to its end', (tester) async {
    await playsToItsEnd('alac16_44k_st.m4a', 'alac');
  });

  testWidgets('ALAC 24-bit 48 kHz plays to its end', (tester) async {
    await playsToItsEnd('alac24_48k_st.m4a', 'alac');
  });

  testWidgets('FLAC 24-bit 192 kHz plays to its end', (tester) async {
    await playsToItsEnd('flac24_192k_st.flac', 'flac');
  });

  testWidgets('two ALAC tracks play back to back and end on time', (
    tester,
  ) async {
    final queue = [
      await item('alac16_44k_st.m4a', id: 'a'),
      await item('alac16_44k_st.m4a', id: 'b'),
    ];
    final (ended, indexes, elapsed) = await undisturbed('two ALAC', () async {
      final indexes = <int>[];
      final sub = player.states.listen((s) {
        final i = s.index;
        if (i != null && (indexes.isEmpty || indexes.last != i)) {
          indexes.add(i);
        }
      });
      try {
        await player.setQueue(queue);
        await player.play();
        await until((s) => s.isPlaying, reason: 'playing');
        final clock = Stopwatch()..start();
        final ended = await until(
          (s) => s.status == PlaybackStatus.ended,
          reason: 'ended',
        );
        clock.stop();
        return (ended, indexes, clock.elapsed);
      } finally {
        await sub.cancel();
      }
    });
    expect(ended.error, isNull);
    expect(indexes, [0, 1]);
    // 2 x 44100 frames: 2.0 s, with no stop and start between them.
    expect(
      elapsed,
      greaterThanOrEqualTo(
        const Duration(seconds: 2) - const Duration(milliseconds: 150),
      ),
    );
    expect(elapsed, lessThanOrEqualTo(const Duration(seconds: 2) + _lateBy));
  });

  testWidgets(
    'a damaged ALAC file is reported, not played',
    // Found on CI's iOS 26.5 simulator (2026-11-30): AVAudioFile decodes the
    // scrambled packets without an error and the entry plays to its end. The
    // iOS engine owns that; recorded in decision 0016.
    skip: Platform.isIOS,
    (tester) async {
      final good = await copy('alac24_48k_st.m4a');
      final bytes = await good.readAsBytes();
      // The packets start after the 4 KB header (the moov is first): scramble them.
      for (var i = 4200; i < bytes.length; i += 7) {
        bytes[i] ^= 0x5a;
      }
      final damaged = File('${good.parent.path}/alac_damaged.m4a');
      await damaged.writeAsBytes(bytes, flush: true);
      await player.setQueue([
        QueueItem(id: 'damaged', uri: damaged.uri.toString(), title: 'Damaged'),
      ]);
      await player.play();
      final failed = await until((s) => s.error != null, reason: 'error');
      expect(failed.isPlaying, isFalse);
    },
  );
}
