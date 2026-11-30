// SPDX-License-Identifier: MPL-2.0

/// The queue controller and what it needs: the saved playback modes, the
/// resume record, and the library lookups that restore a saved queue
/// (`domain/playback/queue_controller.dart`).
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:neupod/app/library_view_providers.dart';
import 'package:neupod/app/providers.dart';
import 'package:neupod/data/playback/drift_track_sizes.dart';
import 'package:neupod/data/playback/file_resume_store.dart';
import 'package:neupod/data/playback/settings_playback_store.dart';
import 'package:neupod/domain/library_view/library_view.dart';
import 'package:neupod/domain/playback/playback_modes.dart';
import 'package:neupod/domain/playback/queue_controller.dart';
import 'package:neupod/domain/playback/resume.dart';

/// Shuffle, repeat and gapless, saved in the app's settings file.
final playbackSettingsStoreProvider = Provider<PlaybackSettingsStore>(
  (ref) => SettingsPlaybackStore(ref.watch(settingsStoreProvider)),
);

/// The resume record: two files in the settings folder (beside
/// `settings.json`, so phone backups keep it as they keep the settings:
/// owner decision 20).
final resumeStoreProvider = Provider<ResumeStore>((ref) {
  final storage = ref.watch(neupodStorageProvider);
  return FileResumeStore(() async {
    final stats = await storage.backedUpDataPath();
    return '${Directory(stats).parent.path}/settings';
  });
});

/// Looks up a saved queue's songs in the library now: playable ones as
/// queue items with their file sizes, null for one that is gone or greyed.
final resumeResolverProvider = Provider<ResumeResolver>((ref) {
  return (ids) async {
    final LibraryView view;
    try {
      view = await ref.read(libraryViewProvider.future);
    } on Object {
      return List.filled(ids.length, null);
    }
    final songs = <Song?>[];
    for (final id in ids) {
      final song = await view.song(id);
      songs.add(song != null && song.playable ? song : null);
    }
    final found = [for (final s in songs) ?s];
    final items = await ref.read(queueMapperProvider)(found);
    final sizes = DriftTrackSizes(ref.read(libraryDatabaseProvider));
    final out = <ResumeTrack?>[];
    var k = 0;
    for (final s in songs) {
      if (s == null || k >= items.length) {
        out.add(null);
        continue;
      }
      final item = items[k++];
      out.add(ResumeTrack(item, size: await sizes.sizeOf(item.id)));
    }
    return out;
  };
});

/// The queue controller over the player: every Play, Shuffle Songs, Next,
/// Previous, seek and mode change goes through it. Started (the saved
/// modes loaded, the player followed) when first read.
final queueControllerProvider = Provider<QueueController>((ref) {
  final clock = Stopwatch()..start();
  final controller = QueueController(
    player: ref.watch(playerProvider),
    settings: ref.watch(playbackSettingsStoreProvider),
    resume: ref.watch(resumeStoreProvider),
    entropy: () => DateTime.now().microsecondsSinceEpoch,
    nowMs: () => clock.elapsedMilliseconds,
    resolve: (ids) => ref.read(resumeResolverProvider)(ids),
    sizeOf: (item) =>
        DriftTrackSizes(ref.read(libraryDatabaseProvider)).sizeOf(item.id),
  );
  unawaited(controller.start());
  ref.onDispose(controller.dispose);
  return controller;
});

/// The saved modes, kept current.
final playbackModesProvider = StreamProvider<PlaybackModes>((ref) async* {
  final controller = ref.watch(queueControllerProvider);
  await controller.start();
  yield controller.modes;
  yield* controller.modeChanges;
});

/// Gapless on or off (a saved setting, on by default; its Settings row is
/// phase 6).
final gaplessProvider = Provider<bool>(
  (ref) => ref.watch(playbackModesProvider).value?.gapless ?? true,
);

/// At app launch: adopts the queue Android's service kept playing, or
/// restores the saved one, paused; and saves the place whenever the app
/// leaves the front.
final playbackLaunchProvider = FutureProvider<void>((ref) async {
  final controller = ref.watch(queueControllerProvider);
  final lifecycle = AppLifecycleListener(
    onHide: () => unawaited(controller.saveNow()),
    onDetach: () => unawaited(controller.saveNow()),
  );
  ref.onDispose(lifecycle.dispose);
  await controller.launch();
});
