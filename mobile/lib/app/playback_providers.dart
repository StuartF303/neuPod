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
import 'package:neupod/data/playback/settings_playback_store.dart';
import 'package:neupod/data/settings/resume_playing_setting.dart';
import 'package:neupod/domain/library_view/library_view.dart';
import 'package:neupod/domain/playback/playback_modes.dart';
import 'package:neupod/domain/playback/queue_actions.dart';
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
/// in a few queries, and whether every source has been listed in full.
abstract interface class TrackFiles {
  Future<TrackLookup> byUris(List<String> uris);

  Future<int> sizeOf(String trackId);

  /// Where tracks' files are, with the library's folders, for the resume
  /// record (decision 0017).
  Future<ResumePlaces> placesOf(List<String> trackIds);

  /// Saved files not found by URI, looked for by where they were
  /// (decision 0017).
  Future<List<MovedFile>> moved(List<ResumeWhere> files);
}

class _DriftTrackFiles implements TrackFiles {
  _DriftTrackFiles(this._sizes);

  final DriftTrackSizes _sizes;

  @override
  Future<TrackLookup> byUris(List<String> uris) => _sizes.byUris(uris);

  @override
  Future<int> sizeOf(String trackId) => _sizes.sizeOf(trackId);

  @override
  Future<ResumePlaces> placesOf(List<String> trackIds) =>
      _sizes.placesOf(trackIds);

  @override
  Future<List<MovedFile>> moved(List<ResumeWhere> files) => _sizes.moved(files);
}

/// The library database's tracks, by file.
final trackFilesProvider = Provider<TrackFiles>(
  (ref) =>
      _DriftTrackFiles(DriftTrackSizes(ref.watch(libraryDatabaseProvider))),
);

/// A scan has run to its end since the app started (not cancelled): a song
/// that might still turn up in a folder that has not been listed in full
/// is no longer waited for (decision 0017), since that folder may never be
/// (an unreadable subfolder, access lost).
final resumeScanSettledProvider = Provider<bool>(
  (ref) => ref.watch(
    libraryScanProvider.select(
      (s) => s != null && s.done && s.error != scanCancelled,
    ),
  ),
);

/// Looks a saved queue's songs up in the library now, by file (the library
/// database is not backed up, and a rebuild gives new ids): one query for
/// every file's id and size, then the library's songs once. A song found
/// that cannot play now is given as not playable, not gone. A song not
/// found is gone when its file lies under a folder that has been listed in
/// full (`sources.last_complete_scan`, the folder found by the root its
/// tracks share), or when every folder has been (a removed folder's songs
/// then too); otherwise it may be in a folder not listed yet (the first
/// scan after a phone restore, a folder never available), and it is given
/// as not known yet. A song whose file is not found by URI is looked for
/// by where it was (decision 0017: a folder removed and added again, picked
/// again after a restore), only where exactly one file fits. Null (nothing
/// is gone, the whole record is kept and looked at again when the next
/// scan ends) when the library could not be read or
/// holds no songs, and when a song looked for by where it was may still
/// turn up in a folder not listed in full yet: restoring the songs found so
/// far would save a queue without it, for good. That wait ends once a scan
/// has run to its end ([resumeScanSettledProvider]).
final resumeResolverProvider = Provider<ResumeResolver>((ref) {
  return (entries) async {
    try {
      final view = await ref.read(libraryViewProvider.future);
      final all = await view.songs();
      if (all.isEmpty) return null;
      final songs = {for (final s in all) s.id: s};
      final lookup = await ref.read(trackFilesProvider).byUris([
        for (final e in entries) e.uri,
      ]);
      final files = lookup.files;
      // Not found by URI: by where the file was, when the record has it.
      final lost = [
        for (final (k, e) in entries.indexed)
          if (files[e.uri] == null && e.where != null) k,
      ];
      final moved = <int, MovedFile>{};
      if (lost.isNotEmpty) {
        final answer = await ref.read(trackFilesProvider).moved([
          for (final k in lost) entries[k].where!,
        ]);
        if (answer.length != lost.length) return null;
        for (final (i, k) in lost.indexed) {
          moved[k] = answer[i];
        }
        // Not known yet: the whole record waits (see above), until a scan
        // has run to its end this session; then a folder that did not
        // complete is not waited for, and #193's URI rule decides.
        if (answer.any((m) => m.state == MovedState.pending) &&
            !ref.read(resumeScanSettledProvider)) {
          return null;
        }
      }
      TrackFile? fileOf(int k) => files[entries[k].uri] ?? moved[k]?.file;
      final found = <Song?>[
        for (final (k, _) in entries.indexed) songs[fileOf(k)?.id],
      ];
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
              ? (moved[k]?.state == MovedState.gone ||
                        goneIfMissing(lookup, entries[k].uri)
                    ? null
                    : ResumeTrack.unknown(entries[k]))
              : ResumeTrack(
                  byId[s.id] ?? QueueItem(id: s.id, uri: s.uri),
                  size: fileOf(k)?.size ?? 0,
                  playable: s.playable && byId.containsKey(s.id),
                  savedAs: files[entries[k].uri] == null
                      ? entries[k].uri
                      : null,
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
    placesOf: (items) =>
        ref.read(trackFilesProvider).placesOf([for (final i in items) i.id]),
    // Resume playing (owner decision 23): read from the settings file when
    // a saved queue is restored.
    resumePlaying: () => readResumePlaying(ref.read(settingsStoreProvider)),
    log: (message) => debugPrint('neupod: queue controller: $message'),
  );
  unawaited(controller.start());
  ref.onDispose(controller.dispose);
  return controller;
});

/// Play Next, Add to Queue, Move, Remove, Clear Queue and Up Next (spec
/// owner decision 22), through the queue controller: the screens' songs
/// become the player's queue items as Play makes them (`queueMapperProvider`,
/// which leaves songs that cannot be played out).
final queueActionsProvider = Provider<QueueActions>(
  (ref) => ControllerQueueActions(
    ref.watch(queueControllerProvider),
    (songs) => ref.read(queueMapperProvider)(songs),
  ),
);

/// The queue playing, in play order (the Up Next screen), kept current.
final upNextProvider = StreamProvider<UpNext>(
  (ref) => ref.watch(queueActionsProvider).upNextChanges,
);

/// [QueueActions] on the [QueueController]: songs are mapped to queue
/// items by [_toItems] (songs that cannot be played are left out, owner
/// decision 19), then handed to the controller's edit of the same name.
final class ControllerQueueActions implements QueueActions {
  ControllerQueueActions(this._controller, this._toItems);

  final QueueController _controller;
  final Future<List<QueueItem>> Function(List<Song> songs) _toItems;

  Future<List<QueueItem>> _playable(List<Song> songs) => _toItems([
    for (final s in songs)
      if (s.playable) s,
  ]);

  @override
  UpNext get upNext => _controller.upNext;

  @override
  Stream<UpNext> get upNextChanges => _controller.upNextChanges;

  /// The songs are mapped in the controller's turn, so a quick second
  /// action (another Play Next, a Next) is not overtaken by a slow mapping.
  @override
  Future<void> playNext(List<Song> songs) =>
      _controller.playNextFrom(() => _playable(songs));

  @override
  Future<void> addToQueue(List<Song> songs) =>
      _controller.addToQueueFrom(() => _playable(songs));

  @override
  Future<void> move(int entryId, {int? afterEntryId}) =>
      _controller.move(entryId, afterEntryId: afterEntryId);

  @override
  Future<void> remove(int entryId) => _controller.remove(entryId);

  @override
  Future<void> clearAfterCurrent() => _controller.clearAfterCurrent();
}

/// The saved modes, kept current.
final playbackModesProvider = StreamProvider<PlaybackModes>((ref) async* {
  final controller = ref.watch(queueControllerProvider);
  await controller.start();
  yield controller.modes;
  yield* controller.modeChanges;
});

/// Gapless on or off (a saved setting, on by default; Settings > Gapless
/// playback).
final gaplessProvider = Provider<bool>(
  (ref) => ref.watch(playbackModesProvider).value?.gapless ?? true,
);

/// At app launch: adopts the queue Android's service kept playing, as it
/// is, or restores the saved one, paused, or playing again when it was
/// playing and Resume playing is On (owner decision 23,
/// [QueueController.resumePlaying]); and saves the place whenever the app
/// leaves the front.
final playbackLaunchProvider = FutureProvider<void>((ref) async {
  final controller = ref.watch(queueControllerProvider);
  final lifecycle = AppLifecycleListener(
    onHide: () => unawaited(controller.saveNow()),
    onDetach: () => unawaited(controller.saveNow()),
  );
  ref.onDispose(lifecycle.dispose);
  // A scan ended: songs launch could not know about may be found now (a
  // folder's first complete scan), or a song waited for is no longer waited
  // for (decision 0017). Restore if nothing plays and a record is left.
  ref.listen(libraryScanProvider, (was, now) {
    final ended = was != null && !was.done && now != null && now.done;
    if (ended) unawaited(controller.restoreSaved());
  });
  await controller.launch();
});
