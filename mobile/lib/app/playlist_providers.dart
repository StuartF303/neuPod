// SPDX-License-Identifier: MPL-2.0

/// Music > Playlists (phase 6): On-The-Go, the named playlists, the smart
/// lists, import and export, wired to the app.
library;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:neupod/app/library_view_providers.dart';
import 'package:neupod/app/providers.dart';
import 'package:neupod/data/playlists/drift_playlist_library.dart';
import 'package:neupod/data/playlists/file_playlist_store.dart';
import 'package:neupod/data/playlists/storage_playlist_dialogs.dart';
import 'package:neupod/domain/playlists/playlist_ports.dart';
import 'package:neupod/domain/playlists/playlists.dart';

/// The kept playlists' files: a `playlists/` folder in neupod_storage's
/// backed-up data folder, beside `stats.sqlite`, so phone backups keep them
/// (owner decision 20's rule for what a rescan cannot rebuild).
final playlistStoreProvider = Provider<PlaylistStore>((ref) {
  final storage = ref.watch(neupodStorageProvider);
  return FilePlaylistStore(
    () async => '${await storage.backedUpDataPath()}/playlists',
  );
});

/// What the playlist screens and the row menu's `Add to On-The-Go` call
/// (owner decision 22).
final playlistActionsProvider = Provider<PlaylistActions>((ref) {
  final playlists = Playlists(
    store: ref.watch(playlistStoreProvider),
    library: DriftPlaylistLibrary(
      library: ref.watch(libraryDatabaseProvider),
      stats: ref.watch(statsDatabaseProvider),
      view: () => ref.read(libraryViewProvider.future),
    ),
    dialogs: StoragePlaylistDialogs(ref.watch(neupodStorageProvider)),
  );
  ref.onDispose(playlists.dispose);
  return playlists;
});
