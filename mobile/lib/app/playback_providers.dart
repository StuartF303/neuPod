// SPDX-License-Identifier: MPL-2.0

/// The queue controller and what it needs: the saved playback modes, the
/// resume record, and the library lookups that restore a saved queue
/// (`domain/playback/queue_controller.dart`).
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:neupod/app/library_scan_providers.dart';
import 'package:neupod/app/library_view_providers.dart';
import 'package:neupod/app/providers.dart';
import 'package:neupod/data/playback/drift_track_sizes.dart';
import 'package:neupod/data/playback/file_resume_store.dart';
import 'package:neupod/data/playback/library_scan_marker.dart';
import 'package:neupod/data/playback/settings_playback_store.dart';
import 'package:neupod/domain/library_view/library_view.dart';
import 'package:neupod/domain/playback/playback_modes.dart';
import 'package:neupod/domain/playback/queue_controller.dart';
import 'package:neupod/domain/playback/queue_item.dart';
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

/// Finds library tracks by their files: ids and sizes for a list of URIs,
/// in a few queries.
abstract interface class TrackFiles {
  Future<Map<String, TrackFile>> byUris(List<String> uris);

  Future<int> sizeOf(String trackId);
}

class _DriftTrackFiles implements TrackFiles {
  _DriftTrackFiles(this._sizes);

  final DriftTrackSizes _sizes;

  @override
  Future<Map<String, TrackFile>> byUris(List<String> uris) =>
      _sizes.byUris(uris);

  @override
  Future<int> sizeOf(String trackId) => _sizes.sizeOf(trackId);
}

/// The library database's tracks, by file.
final trackFilesProvider = Provider<TrackFiles>(
  (ref) =>
      _DriftTrackFiles(DriftTrackSizes(ref.watch(libraryDatabaseProvider))),
);

/// Whether the library database has had a full scan: until then its tracks
/// are only the first batches of one (or none, after a phone restore), and
/// a song not in it is not gone.
final libraryScanMarkerProvider = Provider<LibraryScanMarker>((ref) {
  final storage = ref.watch(neupodStorageProvider);
  return LibraryScanMarker(storage.appSupportPath);
});

/// Looks a saved queue's songs up in the library now, by file (the library
/// database is not backed up, and a rebuild gives new ids): one query for
/// every file's id and size, then the library's songs once. A song found
/// that cannot play now is given as not playable, not gone. Null (nothing
/// is gone) when the library could not be read, holds no songs, or has not
/// finished a full scan yet (its first, after the phone was restored from a
/// backup: the songs not scanned yet are not gone).
final resumeResolverProvider = Provider<ResumeResolver>((ref) {
  return (entries) async {
    try {
      if (!await ref.read(libraryScanMarkerProvider).isSet()) return null;
      final view = await ref.read(libraryViewProvider.future);
      final all = await view.songs();
      if (all.isEmpty) return null;
      final songs = {for (final s in all) s.id: s};
      final files = await ref.read(trackFilesProvider).byUris([
        for (final e in entries) e.uri,
      ]);
      final found = <Song?>[for (final e in entries) songs[files[e.uri]?.id]];
      final playable = [
        for (final s in found)
          if (s != null && s.playable) s,
      ];
      final items = await ref.read(queueMapperProvider)(playable);
      if (items.length != playable.length) return null;
      final byId = {for (final i in items) i.id: i};
      return [
        for (final (k, s) in found.indexed)
          s == null
              ? null
              : ResumeTrack(
                  byId[s.id] ?? QueueItem(id: s.id, uri: s.uri),
                  size: files[entries[k].uri]?.size ?? 0,
                  playable: s.playable && byId.containsKey(s.id),
                ),
      ];
    } on Object catch (e) {
      debugPrint('neupod: resume lookup failed, record kept: $e');
      return null;
    }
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
    resolve: (entries) => ref.read(resumeResolverProvider)(entries),
    sizeOf: (item) => ref.read(trackFilesProvider).sizeOf(item.id),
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
  // A full scan finished: the library is whole. Mark it, and restore now if
  // launch could not look the record up before (nothing is playing).
  ref.listen(libraryScanProvider, (was, now) {
    final finished =
        was != null &&
        !was.done &&
        now != null &&
        now.done &&
        now.error == null;
    if (!finished) return;
    unawaited(() async {
      await ref.read(libraryScanMarkerProvider).set();
      await controller.restoreSaved();
    }());
  });
  await controller.launch();
});
