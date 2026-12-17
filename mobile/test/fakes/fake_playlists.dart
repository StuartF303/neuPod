// SPDX-License-Identifier: MPL-2.0

// The real `Playlists` over memory: the kept files in a map, the gate
// library's songs as the library's tracks, and system dialogs the test
// answers. The playlist screens' tests use it, so they run the domain's
// rules, not a copy of them.

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:neupod/app/playlist_providers.dart';
import 'package:neupod/domain/library_view/library_view.dart';
import 'package:neupod/domain/playlists/playlist.dart';
import 'package:neupod/domain/playlists/playlist_file.dart';
import 'package:neupod/domain/playlists/playlist_ports.dart';
import 'package:neupod/domain/playlists/playlists.dart';

/// The kept files in memory.
class MemoryPlaylistStore implements PlaylistStore {
  Uint8List? otg;
  final Map<String, Uint8List> named = {};
  int _next = 0;

  /// Every write fails while set.
  bool failWrites = false;

  @override
  Future<Uint8List?> readOnTheGo() async => otg;

  @override
  Future<void> writeOnTheGo(Uint8List bytes) async {
    if (failWrites) throw StateError('write refused');
    otg = bytes;
  }

  @override
  Future<List<String>> namedIds() async => [...named.keys];

  @override
  Future<Uint8List?> readNamed(String id) async => named[id];

  @override
  Future<void> writeNamed(String id, Uint8List bytes) async {
    if (failWrites) throw StateError('write refused');
    named[id] = bytes;
  }

  @override
  Future<bool> deleteNamed(String id) async => named.remove(id) != null;

  @override
  Future<String> newId() async => 'p${_next++}';

  /// A named playlist's name and paths, as kept.
  ({String name, List<String> paths}) read(String id) {
    final d = decodeKeptPlaylist(named[id]!);
    return (name: d.name, paths: [for (final e in d.entries) e.path]);
  }

  /// On-The-Go's paths, as kept.
  List<String> otgPaths() => otg == null
      ? const []
      : [for (final e in decodeKeptPlaylist(otg!).entries) e.path];
}

/// The path a gate song is kept under.
String gatePath(Song s) => '/gate/${s.id}.flac';

/// A library of [songs]: each is a track at [gatePath].
class SongsPlaylistLibrary implements PlaylistLibrary {
  SongsPlaylistLibrary(this.songList);

  final List<Song> songList;
  final List<TrackStat> statList = [];

  @override
  Future<List<LibraryTrack>> tracks() async => [
    for (final (i, s) in songList.indexed)
      LibraryTrack(
        id: s.id,
        folder: 'gate',
        folderOrder: 1,
        relPath: gatePath(s).substring(1),
        size: 1000 + i,
        mtime: 1000 + i,
        title: s.title,
        artist: s.artist,
        durationMs: s.duration?.inMilliseconds ?? 0,
      ),
  ];

  @override
  Future<List<Song>> songs() async => [...songList];

  @override
  Future<List<TrackStat>> stats() async => [...statList];

  @override
  Future<void> note(String path, int size) async {}
}

/// System dialogs the test answers.
class FakePlaylistDialogs implements PlaylistFileDialogs {
  PickedPlaylistFile? toPick;
  bool save = true;
  String? exportedName;
  Uint8List? exported;

  /// The text of what was exported.
  String get exportedText => utf8.decode(exported!);

  @override
  Future<PickedPlaylistFile?> pickFile({required int maxBytes}) async => toPick;

  @override
  Future<bool> exportFile(String name, Uint8List bytes) async {
    exportedName = name;
    exported = bytes;
    return save;
  }
}

/// The playlists over memory, and the overrides that put them in the app.
class PlaylistRig {
  PlaylistRig(List<Song> songs) : library = SongsPlaylistLibrary(songs) {
    playlists = Playlists(store: store, library: library, dialogs: dialogs);
  }

  final MemoryPlaylistStore store = MemoryPlaylistStore();
  final FakePlaylistDialogs dialogs = FakePlaylistDialogs();
  final SongsPlaylistLibrary library;
  late final Playlists playlists;

  List<Override> get overrides => [
    playlistActionsProvider.overrideWithValue(playlists),
  ];

  /// Makes a named playlist [name] of [songs]; its ref.
  Future<PlaylistRef> named(String name, List<Song> songs) async =>
      (await playlists.createPlaylist(name, songs: songs)).ref!;
}
