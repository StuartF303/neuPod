// SPDX-License-Identifier: MPL-2.0

// Resume on a real device, emulator or simulator (phase 4, "Resume queue,
// track and position"): play through the queue controller, quit the app's
// Dart side (the controller and the player go; the record stays in its
// files), launch again, and the same queue, track and position come back,
// paused (the firmware's default: app/runtime/resume.c, player.c
// `player_resume_folder`). Both ways back: from the saved record when the
// engine holds nothing (a new process; iOS always), and by adopting the
// queue the engine still holds (Android's service outliving the app).

import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:neupod/audio/neupod_player.dart';
import 'package:neupod/audio/test_media.dart';
import 'package:neupod/data/playback/file_resume_store.dart';
import 'package:neupod/data/playback/settings_playback_store.dart';
import 'package:neupod/data/settings/file_settings_store.dart';
import 'package:neupod/domain/playback/player_state.dart';
import 'package:neupod/domain/playback/queue_controller.dart';
import 'package:neupod/domain/playback/queue_item.dart';
import 'package:neupod/domain/playback/resume.dart';
import 'package:neupod_audio/neupod_audio.dart';

const _timeout = Duration(seconds: 30);

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  // As playback_test.dart: on iOS, wait for accessibility to come on.
  setUpAll(() async {
    if (!Platform.isIOS) return;
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (!binding.platformDispatcher.semanticsEnabled &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  });

  // One native engine; each "launch" makes a new plugin instance, player
  // and controller on it, as a new Dart side does (the newest instance
  // receives the engine's events).
  NeupodPlayer newPlayer() => NeupodPlayer(NeupodAudio());
  const media = TestMedia();
  late Directory dir;
  late List<QueueItem> items;
  var resolved = 0;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('neupod_resume_');
    items = [await media.flacItem(), await media.mp3Item()];
    resolved = 0;
  });

  tearDown(() async {
    final player = newPlayer();
    await player.clear();
    await player.dispose();
    await dir.delete(recursive: true);
  });

  int sizeOf(QueueItem item) => File.fromUri(Uri.parse(item.uri)).lengthSync();

  QueueController controllerOn(NeupodPlayer player) {
    final clock = Stopwatch()..start();
    return QueueController(
      player: player,
      settings: SettingsPlaybackStore(FileSettingsStore(() async => dir.path)),
      resume: FileResumeStore(() async => dir.path),
      entropy: () => DateTime.now().microsecondsSinceEpoch,
      nowMs: () => clock.elapsedMilliseconds,
      // The library, as the app's resolver gives it: found by file.
      resolve: (entries) async {
        resolved++;
        final byUri = {for (final i in items) i.uri: i};
        return [
          for (final e in entries)
            byUri[e.uri] == null
                ? null
                : ResumeTrack(byUri[e.uri]!, size: sizeOf(byUri[e.uri]!)),
        ];
      },
      sizeOf: (item) async => sizeOf(item),
    );
  }

  Future<PlayerState> until(
    NeupodPlayer player,
    bool Function(PlayerState s) test,
    String what,
  ) => player.states
      .firstWhere(test)
      .timeout(
        _timeout,
        onTimeout: () =>
            throw TimeoutException('$what not reached; last: ${player.state}'),
      );

  /// Plays the queue from the MP3 (the longer tone), pauses, and seeks to
  /// 500 ms: the place to come back to. Returns the position.
  Future<Duration> playAndLeave(
    NeupodPlayer player,
    QueueController controller,
  ) async {
    await controller.play(items, 1);
    await until(player, (s) => s.isPlaying, 'playing');
    await controller.playPause();
    await until(player, (s) => !s.playWhenReady, 'paused');
    expect(await controller.seek(const Duration(milliseconds: 500)), isTrue);
    final paused = await until(
      player,
      (s) => s.position.inMilliseconds >= 450,
      'the seek',
    );
    await controller.saveNow();
    return paused.position;
  }

  void expectSamePlace(PlayerState s, Duration position) {
    expect([for (final i in s.queue) i.id], [for (final i in items) i.id]);
    expect(s.index, 1);
    expect(s.current!.uri, items[1].uri);
    expect(s.position.inMilliseconds, closeTo(position.inMilliseconds, 120));
    expect(s.playWhenReady, isFalse, reason: 'back paused');
  }

  testWidgets('from the saved record: the same queue, track and position, '
      'paused', (tester) async {
    final first = newPlayer();
    final c1 = controllerOn(first);
    await c1.start();
    final position = await playAndLeave(first, c1);
    expect(
      File('${dir.path}/${FileResumeStore.queueFile}').existsSync(),
      isTrue,
    );
    expect(
      File('${dir.path}/${FileResumeStore.placeFile}').existsSync(),
      isTrue,
    );

    // Quit: the Dart side goes; a new process finds the engine empty.
    await c1.dispose();
    await first.clear();
    await first.dispose();

    final second = newPlayer();
    final c2 = controllerOn(second);
    addTearDown(c2.dispose);
    await c2.launch();
    final back = await until(
      second,
      (s) => s.index == 1 && s.status == PlaybackStatus.ready,
      'the restored queue',
    );
    expect(resolved, 1, reason: 'restored from the record');
    expectSamePlace(back, position);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(second.state.isPlaying, isFalse, reason: 'still paused');
    await second.dispose();
  });

  testWidgets('a queue the engine still holds is adopted, not restored', (
    tester,
  ) async {
    final first = newPlayer();
    final c1 = controllerOn(first);
    await c1.start();
    final position = await playAndLeave(first, c1);

    // Quit the Dart side only: the engine keeps its queue.
    await c1.dispose();
    await first.dispose();

    final second = newPlayer();
    final c2 = controllerOn(second);
    addTearDown(c2.dispose);
    await c2.launch();
    final back = await until(
      second,
      (s) => s.index == 1 && s.queue.length == 2,
      'the adopted queue',
    );
    expect(resolved, 0, reason: 'adopted, not restored');
    expect(c2.hasQueue, isTrue);
    expectSamePlace(back, position);
    await second.dispose();
  });

  testWidgets('a queue that ran out leaves nothing to resume', (tester) async {
    final first = newPlayer();
    final c1 = controllerOn(first);
    await c1.start();
    await c1.play(items, 1);
    await until(first, (s) => s.isPlaying, 'playing');
    await c1.next(); // Next on the last song, repeat off: the queue ends
    await until(first, (s) => s.queue.isEmpty, 'the queue emptied');
    expect(
      File('${dir.path}/${FileResumeStore.queueFile}').existsSync(),
      isFalse,
    );
    expect(
      File('${dir.path}/${FileResumeStore.placeFile}').existsSync(),
      isFalse,
    );
    await c1.dispose();
    await first.dispose();

    final second = newPlayer();
    final c2 = controllerOn(second);
    await c2.launch();
    expect(second.state.queue, isEmpty);
    expect(c2.hasQueue, isFalse);
    await c2.dispose();
    await second.dispose();
  });
}
