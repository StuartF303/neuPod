// SPDX-License-Identifier: MPL-2.0

// What each engine reports as its output (EngineOutput, decision 0014) while
// it plays the 44.1/16, 48/24, 96/24 and 192/24 fixtures: the route, and the
// rate and depth the platform gives for the output (docs/app/passthrough.md).
//
// The checks are the ones that hold on every phone, not the numbers of one:
// - the stream is reported at the file's own rate and depth;
// - Android: the AudioTrack the engine opens runs at the file's own rate, so
//   the app itself resampled nothing (the system mixer may still convert,
//   after the AudioTrack); a 24-bit file reaches it as float, never cut to
//   16 bits (the mixer may still reduce it, after the AudioTrack);
// - iOS: a sanity check only. The output reports some rate above zero and
//   no depth (iOS does not expose it); the rate itself is printed, not
//   asserted, because the hardware chooses it (the app's preferred rate is
//   only a hint) and it may be above or below the file's: a 44.1 kHz file
//   on a 48 kHz-only output reports 48000.
// Each fixture's numbers are printed (`OUTPUT_RATE`) for the passthrough
// write-up. A simulator's or an emulator's numbers are not a phone's.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:neupod_audio/neupod_audio.dart';

const _timeout = Duration(seconds: 30);
const _assets = 'integration_test/assets/audio';

/// The fixtures (from #183), one per source rate: 44.1/16, 48/24, 96/24,
/// 192/24.
const _fixtures = [
  'flac16_44k_st.flac',
  'wav24_48k_st.wav',
  'flac24_96k_st.flac',
  'flac24_192k_st.flac',
];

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

  setUp(() async {
    await audio.clear();
    // The fixtures are 0.5 to 1 s long: repeat one keeps each playing while
    // the output is read.
    await audio.setRepeatMode(EngineRepeatMode.one);
  });
  tearDownAll(() async {
    await audio.clear();
    await audio.setRepeatMode(EngineRepeatMode.off);
  });

  Future<Map<String, Object?>> manifest(String name) async {
    final json = jsonDecode(
      await rootBundle.loadString('$_assets/manifest.json'),
    ) as Map<String, Object?>;
    return (json['files']! as List<Object?>)
        .cast<Map<String, Object?>>()
        .firstWhere((f) => f['path'] == name);
  }

  /// Copies a fixture out of the asset bundle: the engine plays file URIs.
  Future<String> copy(String name) async {
    final file = File('${Directory.systemTemp.path}/neupod_output_rate/$name');
    final data = await rootBundle.load('$_assets/$name');
    await file.parent.create(recursive: true);
    await file.writeAsBytes(
      data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
      flush: true,
    );
    return file.uri.toString();
  }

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
          '$reason not reached; last: status ${last?.status}, playing '
          '${last?.isPlaying}, error ${last?.errorMessage}',
        ),
      );
    } finally {
      await sub.cancel();
    }
  }

  for (final name in _fixtures) {
    testWidgets('$name: the output the platform reports', (tester) async {
      final entry = await manifest(name);
      final rate = entry['rate']! as int;
      final bits = entry['bits']! as int;
      final q = 'output-rate:$name';
      await audio.setQueue(q, [EngineItem(id: '$q:0', uri: await copy(name))]);
      await audio.play();
      await reaches(q, (e) => e.isPlaying, reason: '$name playing');
      // Let a rate change the app asked for (iOS's preferred rate) settle,
      // then read the output as it stands.
      await Future<void>.delayed(const Duration(seconds: 2));
      final now = await audio.getState();
      final out = now.output;
      debugPrint(
        'OUTPUT_RATE ${Platform.operatingSystem} $name: source '
        '$rate/$bits ${now.format?.codec}; output route ${out.route.name}, '
        'name ${out.name}, rate ${out.sampleRate}, depth ${out.bitDepth}',
      );
      expect(now.queueId, q);
      expect(now.isPlaying, isTrue, reason: 'still playing (repeat one)');
      expect(now.errorMessage, isNull);

      // The stream: the file's own rate and depth.
      expect(now.format?.sampleRate, rate);
      expect(now.format?.bitsPerSample, bits);

      // The output: a route, and a rate the platform reports.
      expect(out.route, isNot(EngineRoute.unknown));
      expect(out.sampleRate, isNotNull);
      expect(out.sampleRate, greaterThan(0));
      if (Platform.isAndroid) {
        // The AudioTrack runs at the file's rate: nothing in the app
        // resampled it. Checked on the emulators; a real phone may cap the
        // AudioTrack's rate (192 kHz has not been tried on the Pixel 7), so a
        // failure on a phone is not automatically a regression: read the
        // printed OUTPUT_RATE line first (docs/app/passthrough.md, section 4).
        expect(out.sampleRate, rate, reason: 'the AudioTrack at the file rate');
        // Never fewer bits than the file: 24-bit goes as float (32). With
        // float output on, Media3 asks the MediaCodec decoder for float
        // whatever the file's depth, so 16-bit FLAC goes as float too
        // (exact); 16-bit integer PCM (WAV, ALAC) would stay 16.
        expect(
          out.bitDepth,
          bits == 16 ? anyOf(16, 32) : 32,
          reason: 'the AudioTrack depth for a $bits-bit file',
        );
      } else {
        // A sanity check only: iOS reports the session's rate, which the
        // hardware chooses (printed above, not compared with the file's),
        // and no depth.
        expect(out.bitDepth, isNull, reason: 'iOS does not report the depth');
      }
      await audio.pause();
    });
  }
}
