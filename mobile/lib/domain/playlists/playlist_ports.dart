// SPDX-License-Identifier: MPL-2.0

/// What the playlists need from the rest of the app: the kept playlist files,
/// the library and its ratings and play counts, and the system's file
/// dialogs. The data layer implements them (`lib/data/playlists/`).
library;

import 'dart:typed_data';

import 'package:neupod/domain/library_view/library_view.dart';

/// One track of the library, as the playlists find songs by path.
final class LibraryTrack {
  const LibraryTrack({
    required this.id,
    required this.folder,
    required this.folderOrder,
    required this.relPath,
    required this.size,
    required this.mtime,
    this.title = '',
    this.artist = '',
    this.durationMs = 0,
  });

  /// The library's id ([Song.id]).
  final String id;

  /// The library folder's id (neupod_storage's root id).
  final String folder;

  /// The order the folder was added in (`sources.id`): the first folder
  /// first.
  final int folderOrder;

  /// The path in the folder, `/`-separated, no leading `/`.
  final String relPath;

  /// Bytes; with [path], the track's ratings and play counts key.
  final int size;

  /// Last modified, milliseconds since the epoch; 0 when unknown.
  final int mtime;

  /// The title and artist tags as read ('' when none) and the length: what a
  /// playlist file's `#EXTINF` line says of it.
  final String title;
  final String artist;
  final int durationMs;

  /// The device's form of the path (`/` + [relPath]).
  String get path => '/$relPath';

  @override
  String toString() => 'LibraryTrack($id, $folder:$relPath)';
}

/// One track's ratings and play counts (a `track_stats` row, decision 0011).
final class TrackStat {
  const TrackStat({
    required this.path,
    required this.size,
    this.stars = 0,
    this.plays = 0,
    this.lastPlayed = 0,
    this.stamp = 0,
  });

  final String path;
  final int size;
  final int stars;
  final int plays;
  final int lastPlayed;
  final int stamp;
}

/// The library and its numbers, read when a list is opened.
abstract interface class PlaylistLibrary {
  /// Every track, in the app's walk order (folder by folder, each depth
  /// first).
  Future<List<LibraryTrack>> tracks();

  /// Every song, by title (the Songs list's order), as the screens show them.
  Future<List<Song>> songs();

  /// Every row of the ratings and play counts.
  Future<List<TrackStat>> stats();

  /// Notes a track in the plays store without counting a play, as the device
  /// does when a song is added to On-The-Go (`plays_record(..., false)` in
  /// `p2_add_otg`).
  Future<void> note(String path, int size);
}

/// The kept playlists: On-The-Go and the named ones, as files in the data
/// that phone backups keep. Each write replaces a whole file atomically.
abstract interface class PlaylistStore {
  /// On-The-Go's file, or null when there is none yet.
  Future<Uint8List?> readOnTheGo();
  Future<void> writeOnTheGo(Uint8List bytes);

  /// The named playlists' ids.
  Future<List<String>> namedIds();

  /// A named playlist's file, or null when there is no such id.
  Future<Uint8List?> readNamed(String id);

  /// Writes a named playlist's file (a new id makes a new one).
  Future<void> writeNamed(String id, Uint8List bytes);

  /// Deletes a named playlist's file. False when there was none.
  Future<bool> deleteNamed(String id);

  /// A new id, unused.
  Future<String> newId();
}

/// A playlist file the owner picked to import.
final class PickedPlaylistFile {
  const PickedPlaylistFile({
    required this.name,
    required this.bytes,
    this.cut = false,
    this.folder,
    this.relPath,
  });

  /// The file's name (`Night drive.m3u8`).
  final String name;

  /// Its bytes, at most what was asked for.
  final Uint8List bytes;

  /// The file was longer than what was read.
  final bool cut;

  /// When the file is inside one of the app's library folders: that folder's
  /// id, and the file's path in it (`Playlists/Night drive.m3u8`).
  final String? folder;
  final String? relPath;
}

/// The system's file dialogs. Neither ever writes into a library folder by
/// itself: the pick only reads, and the export hands the bytes to the
/// system's save or share dialog.
abstract interface class PlaylistFileDialogs {
  /// Shows the system file picker for a playlist file and reads at most
  /// [maxBytes] of it. Null when the owner cancelled.
  Future<PickedPlaylistFile?> pickFile({required int maxBytes});

  /// Offers [bytes] as a file named [name] through the system's save dialog.
  /// False when the owner cancelled.
  Future<bool> exportFile(String name, Uint8List bytes);
}
