// SPDX-License-Identifier: MPL-2.0

/// Music > Playlists for the screens: [PlaylistActions], what the playlist
/// screens and the row menu's `Add to On-The-Go` (owner decision 22) call,
/// and [Playlists], its implementation over the ports in
/// `playlist_ports.dart`.
library;

import 'dart:async';

import 'package:neupod/domain/library_view/library_view.dart';
import 'package:neupod/domain/playlists/m3u.dart';
import 'package:neupod/domain/playlists/named_playlists.dart';
import 'package:neupod/domain/playlists/on_the_go.dart';
import 'package:neupod/domain/playlists/playlist.dart';
import 'package:neupod/domain/playlists/playlist_file.dart';
import 'package:neupod/domain/playlists/playlist_ports.dart';
import 'package:neupod/domain/playlists/smart_lists.dart';
import 'package:neupod/domain/playlists/track_resolver.dart';

/// A new named playlist, or why there is none.
typedef PlaylistCreated = ({PlaylistStatus status, PlaylistRef? ref});

/// What the playlist screens can do. Every change to a kept playlist is
/// written before its future completes, and then [changes] fires.
abstract interface class PlaylistActions {
  /// Fires after each change to On-The-Go or a named playlist.
  Stream<void> get changes;

  /// The list of lists (`pls_request_catalog`): On-The-Go, Recently added,
  /// Most played, Top rated, Unplayed, then the named playlists by name.
  Future<List<PlaylistSummary>> catalog();

  /// One list's rows (`pls_request_open`). Throws when a kept playlist
  /// cannot be read.
  Future<PlaylistContents> open(PlaylistRef ref);

  /// Adds [songs] to On-The-Go, in order, as the row menu's and Now
  /// Playing's `Add to On-The-Go` do (owner decision 22). Never touches the
  /// play queue.
  Future<OnTheGoAdd> addToOnTheGo(List<Song> songs);

  /// Takes On-The-Go's row [index] off (holding Select in the list).
  Future<PlaylistStatus> removeFromOnTheGo(int index);

  /// Moves On-The-Go's row [from] to [to].
  Future<PlaylistStatus> moveInOnTheGo(int from, int to);

  /// Empties On-The-Go (`Clear On-The-Go`, after the screen has asked).
  Future<PlaylistStatus> clearOnTheGo();

  /// Saves On-The-Go's songs as a new named playlist; On-The-Go keeps them.
  Future<PlaylistCreated> saveOnTheGoAs(String name);

  /// Makes a named playlist, holding [songs].
  Future<PlaylistCreated> createPlaylist(
    String name, {
    List<Song> songs = const [],
  });

  Future<PlaylistStatus> renamePlaylist(PlaylistRef ref, String name);

  /// Adds [songs] at the end of a named playlist.
  Future<PlaylistStatus> addToPlaylist(PlaylistRef ref, List<Song> songs);

  Future<PlaylistStatus> removeFromPlaylist(PlaylistRef ref, int index);

  Future<PlaylistStatus> moveInPlaylist(PlaylistRef ref, int from, int to);

  Future<PlaylistStatus> deletePlaylist(PlaylistRef ref);

  /// Asks for a `.m3u` / `.m3u8` file and makes a named playlist of it. Null
  /// when the owner cancelled the picker.
  Future<PlaylistImport?> importPlaylist();

  /// Offers the list as a `.m3u8` file through the system's save dialog.
  /// Null when the owner cancelled it.
  Future<PlaylistStatus?> exportPlaylist(PlaylistRef ref);
}

/// [PlaylistActions] over the kept files, the library and the system's
/// dialogs. Changes run one at a time, in the order they were asked for.
final class Playlists implements PlaylistActions {
  Playlists({
    required this._store,
    required this._library,
    required this._dialogs,
  });

  final PlaylistStore _store;
  final PlaylistLibrary _library;
  final PlaylistFileDialogs _dialogs;
  final _changes = StreamController<void>.broadcast();
  Future<void> _queue = Future<void>.value();

  @override
  Stream<void> get changes => _changes.stream;

  /// Stops [changes].
  Future<void> dispose() => _changes.close();

  /// Runs [op] after every change asked for before it.
  Future<T> _serial<T>(Future<T> Function() op) {
    final done = _queue.then((_) => op());
    _queue = done.then<void>((_) {}, onError: (Object _) {});
    return done;
  }

  void _changed() {
    if (!_changes.isClosed) _changes.add(null);
  }

  // ---- reading -----------------------------------------------------------

  Future<PlaylistDocument> _readOnTheGo() async {
    final bytes = await _store.readOnTheGo();
    return bytes == null
        ? PlaylistDocument(name: PlaylistKind.onTheGo.title, entries: const [])
        : decodeKeptPlaylist(bytes, fallbackName: PlaylistKind.onTheGo.title);
  }

  Future<PlaylistDocument?> _readNamed(String id) async {
    final bytes = await _store.readNamed(id);
    return bytes == null ? null : decodeKeptPlaylist(bytes, fallbackName: id);
  }

  Future<Map<String, PlaylistDocument>> _allNamed() async => {
    for (final id in await _store.namedIds()) id: ?await _readNamed(id),
  };

  @override
  Future<List<PlaylistSummary>> catalog() async {
    PlaylistSummary otg;
    try {
      otg = PlaylistSummary(
        ref: PlaylistRef.onTheGo,
        name: PlaylistKind.onTheGo.title,
        count: (await _readOnTheGo()).entries.length,
      );
    } on Object {
      otg = PlaylistSummary(
        ref: PlaylistRef.onTheGo,
        name: PlaylistKind.onTheGo.title,
        count: 0,
        countKnown: false,
      );
    }
    final tracks = await _library.tracks();
    final stats = await _library.stats();
    final named = (await _allNamed()).entries.toList()
      ..sort((a, b) {
        final c = asciiLower(a.value.name).compareTo(asciiLower(b.value.name));
        return c != 0 ? c : a.key.compareTo(b.key);
      });
    return [
      otg,
      ...smartSummaries(trackCount: tracks.length, stats: stats),
      for (final e in named)
        PlaylistSummary(
          ref: PlaylistRef.named(e.key),
          name: e.value.name,
          count: e.value.entries.length,
        ),
    ];
  }

  @override
  Future<PlaylistContents> open(PlaylistRef ref) async {
    final tracks = await _library.tracks();
    final songs = await _library.songs();
    final songById = {for (final s in songs) s.id: s};
    switch (ref.kind) {
      case PlaylistKind.onTheGo:
        final doc = await _readOnTheGo();
        return PlaylistContents(
          ref: ref,
          name: doc.name,
          items: _keptItems(doc.entries, tracks, songById),
        );
      case PlaylistKind.named:
        final doc = await _readNamed(ref.id!);
        if (doc == null) throw StateError('no playlist ${ref.id}');
        return PlaylistContents(
          ref: ref,
          name: doc.name,
          items: _keptItems(doc.entries, tracks, songById),
        );
      case PlaylistKind.recentlyAdded:
        return PlaylistContents(
          ref: ref,
          name: ref.kind.title,
          items: recentlyAdded(tracks, songById),
        );
      case PlaylistKind.mostPlayed:
        return PlaylistContents(
          ref: ref,
          name: ref.kind.title,
          items: mostPlayed(
            await _library.stats(),
            TrackKeys(tracks),
            songById,
          ),
        );
      case PlaylistKind.topRated:
        return PlaylistContents(
          ref: ref,
          name: ref.kind.title,
          items: topRated(await _library.stats(), TrackKeys(tracks), songById),
        );
      case PlaylistKind.unplayed:
        final stats = await _library.stats();
        return PlaylistContents(
          ref: ref,
          name: ref.kind.title,
          items: unplayed(
            songs,
            {for (final t in tracks) t.id: t},
            {for (final s in stats) (s.path, s.size): s},
          ),
        );
    }
  }

  /// The rows of a kept playlist: each entry found in the library or greyed
  /// (`open_cb`, `add_classified`).
  static List<PlaylistItem> _keptItems(
    List<PlaylistEntry> entries,
    List<LibraryTrack> tracks,
    Map<String, Song> songById,
  ) {
    final resolver = TrackResolver(tracks);
    return [
      for (final e in entries) _keptItem(e, resolver.resolveEntry(e), songById),
    ];
  }

  static PlaylistItem _keptItem(
    PlaylistEntry e,
    LibraryTrack? t,
    Map<String, Song> songById,
  ) {
    if (!e.resolvable) {
      return PlaylistItem(
        title: e.title.isNotEmpty ? e.title : e.line,
        artist: e.artist,
        state: PlaylistEntryState.unresolvable,
        entry: e,
      );
    }
    final song = t == null ? null : songById[t.id];
    if (song == null) {
      return PlaylistItem(
        title: e.title.isNotEmpty ? e.title : stemOf(e.path),
        artist: e.artist,
        folder: folderOf(e.path),
        state: PlaylistEntryState.missing,
        entry: e,
      );
    }
    return PlaylistItem(
      song: song,
      title: song.title,
      artist: song.artist,
      folder: folderOf(t!.path),
      state: song.playable
          ? PlaylistEntryState.ok
          : PlaylistEntryState.cantPlay,
      entry: e,
    );
  }

  // ---- On-The-Go ---------------------------------------------------------

  /// The kept entries for [songs], in order, by the library's tracks; null
  /// for a song the library does not have.
  Future<List<(Song, LibraryTrack?)>> _tracksOf(List<Song> songs) async {
    final byId = {for (final t in await _library.tracks()) t.id: t};
    return [for (final s in songs) (s, byId[s.id])];
  }

  static PlaylistEntry _entryOf(LibraryTrack t) => PlaylistEntry(
    path: t.path,
    folder: t.folder,
    title: t.title,
    artist: t.artist,
    secs: t.durationMs ~/ 1000,
  );

  Future<PlaylistStatus> _writeOnTheGo(List<PlaylistEntry> entries) async {
    try {
      await _store.writeOnTheGo(
        encodeKeptPlaylist(
          PlaylistDocument(name: PlaylistKind.onTheGo.title, entries: entries),
          named: false,
        ),
      );
    } on Object {
      return PlaylistStatus.error;
    }
    _changed();
    return PlaylistStatus.ok;
  }

  @override
  Future<OnTheGoAdd> addToOnTheGo(List<Song> songs) => _serial(() async {
    final found = await _tracksOf(songs);
    // The device notes the track in its plays store when the add is asked
    // for (`p2_add_otg`, as it posts the request), whatever the add answers.
    for (final (_, t) in found) {
      if (t == null) continue;
      try {
        await _library.note(t.path, t.size);
      } on Object {
        // A note that cannot be kept changes nothing the owner sees here.
      }
    }
    final List<PlaylistEntry> now;
    try {
      now = (await _readOnTheGo()).entries;
    } on Object {
      return const OnTheGoAdd(status: PlaylistStatus.error);
    }
    final adds = [
      for (final (_, t) in found)
        if (t != null) _entryOf(t),
    ];
    // A song the library does not have (gone since the screen listed it) is
    // passed over; none at all is "Can't add this".
    if (adds.isEmpty) return const OnTheGoAdd(status: PlaylistStatus.bad);
    final (result, next) = onTheGoAddAll(now, adds);
    if (result.added > 0 && await _writeOnTheGo(next) != PlaylistStatus.ok) {
      return const OnTheGoAdd(status: PlaylistStatus.error);
    }
    return result;
  });

  Future<PlaylistStatus> _changeOnTheGo(
    ListChange Function(List<PlaylistEntry>) change,
  ) => _serial(() async {
    final List<PlaylistEntry> now;
    try {
      now = (await _readOnTheGo()).entries;
    } on Object {
      return PlaylistStatus.error;
    }
    final c = change(now);
    if (c.status != PlaylistStatus.ok) return c.status;
    return _writeOnTheGo(c.entries);
  });

  @override
  Future<PlaylistStatus> removeFromOnTheGo(int index) =>
      _changeOnTheGo((l) => onTheGoRemove(l, index));

  @override
  Future<PlaylistStatus> moveInOnTheGo(int from, int to) =>
      _changeOnTheGo((l) => onTheGoMove(l, from, to));

  @override
  Future<PlaylistStatus> clearOnTheGo() => _changeOnTheGo(onTheGoClear);

  // ---- named playlists ---------------------------------------------------

  Future<PlaylistStatus> _writeNamed(String id, PlaylistDocument doc) async {
    try {
      await _store.writeNamed(id, encodeKeptPlaylist(doc));
    } on Object {
      return PlaylistStatus.error;
    }
    _changed();
    return PlaylistStatus.ok;
  }

  Future<PlaylistCreated> _create(
    String name,
    List<PlaylistEntry> entries,
  ) async {
    final Map<String, PlaylistDocument> all;
    try {
      all = await _allNamed();
    } on Object {
      return (status: PlaylistStatus.error, ref: null);
    }
    final check = checkName(name, all.values.map((d) => d.name));
    if (check != PlaylistStatus.ok) return (status: check, ref: null);
    final String id;
    try {
      id = await _store.newId();
    } on Object {
      return (status: PlaylistStatus.error, ref: null);
    }
    final s = await _writeNamed(
      id,
      PlaylistDocument(name: normaliseName(name), entries: entries),
    );
    return s == PlaylistStatus.ok
        ? (status: s, ref: PlaylistRef.named(id))
        : (status: s, ref: null);
  }

  @override
  Future<PlaylistCreated> saveOnTheGoAs(String name) => _serial(() async {
    final List<PlaylistEntry> otg;
    try {
      otg = (await _readOnTheGo()).entries;
    } on Object {
      return (status: PlaylistStatus.error, ref: null);
    }
    return _create(name, otg);
  });

  @override
  Future<PlaylistCreated> createPlaylist(
    String name, {
    List<Song> songs = const [],
  }) => _serial(() async {
    final found = await _tracksOf(songs);
    if (found.any((f) => f.$2 == null)) {
      return (status: PlaylistStatus.bad, ref: null);
    }
    final entries = [for (final (_, t) in found) _entryOf(t!)];
    if (!entries.every(keepablePath)) {
      return (status: PlaylistStatus.bad, ref: null);
    }
    return _create(name, entries);
  });

  Future<PlaylistStatus> _changeNamed(
    PlaylistRef ref,
    Future<PlaylistDocument?> Function(PlaylistDocument doc, String id) change,
  ) => _serial(() async {
    final id = ref.id;
    if (ref.kind != PlaylistKind.named || id == null) {
      return PlaylistStatus.notFound;
    }
    final PlaylistDocument? doc;
    try {
      doc = await _readNamed(id);
    } on Object {
      return PlaylistStatus.error;
    }
    if (doc == null) return PlaylistStatus.notFound;
    final PlaylistDocument? next;
    try {
      next = await change(doc, id);
    } on _Refused catch (r) {
      return r.status;
    }
    if (next == null) return PlaylistStatus.ok;
    return _writeNamed(id, next);
  });

  static PlaylistDocument _applied(PlaylistDocument doc, ListChange c) {
    if (c.status != PlaylistStatus.ok) throw _Refused(c.status);
    return PlaylistDocument(name: doc.name, entries: c.entries);
  }

  @override
  Future<PlaylistStatus> renamePlaylist(PlaylistRef ref, String name) =>
      _changeNamed(ref, (doc, id) async {
        final others = await _allNamed()
          ..remove(id);
        final check = checkName(name, others.values.map((d) => d.name));
        if (check != PlaylistStatus.ok) throw _Refused(check);
        return PlaylistDocument(
          name: normaliseName(name),
          entries: doc.entries,
        );
      });

  @override
  Future<PlaylistStatus> addToPlaylist(PlaylistRef ref, List<Song> songs) =>
      _changeNamed(ref, (doc, _) async {
        final found = await _tracksOf(songs);
        if (found.any((f) => f.$2 == null)) throw _Refused(PlaylistStatus.bad);
        return _applied(
          doc,
          namedAdd(doc.entries, [for (final (_, t) in found) _entryOf(t!)]),
        );
      });

  @override
  Future<PlaylistStatus> removeFromPlaylist(PlaylistRef ref, int index) =>
      _changeNamed(
        ref,
        (doc, _) async => _applied(doc, namedRemove(doc.entries, index)),
      );

  @override
  Future<PlaylistStatus> moveInPlaylist(PlaylistRef ref, int from, int to) =>
      _changeNamed(
        ref,
        (doc, _) async => _applied(doc, namedMove(doc.entries, from, to)),
      );

  @override
  Future<PlaylistStatus> deletePlaylist(PlaylistRef ref) => _serial(() async {
    final id = ref.id;
    if (ref.kind != PlaylistKind.named || id == null) {
      return PlaylistStatus.notFound;
    }
    final bool gone;
    try {
      gone = await _store.deleteNamed(id);
    } on Object {
      return PlaylistStatus.error;
    }
    if (!gone) return PlaylistStatus.notFound;
    _changed();
    return PlaylistStatus.ok;
  });

  // ---- import and export -------------------------------------------------

  @override
  Future<PlaylistImport?> importPlaylist() async {
    final picked = await _dialogs.pickFile(maxBytes: playlistParseMaxBytes);
    if (picked == null) return null;
    return importFile(picked);
  }

  /// Makes a named playlist of [picked] (what [importPlaylist] does once the
  /// file is read).
  ///
  /// The file's lines are read as the device reads a playlist on its card
  /// (`pl_m3u.c`), relative to the file's own folder: inside a library
  /// folder, its folder there (`/Playlists` for `Playlists/x.m3u8`);
  /// elsewhere, the top of the folder. Each entry is then looked for in the
  /// library ([TrackResolver]: the exact path in the file's own library
  /// folder first, then a match on the path's tail) and kept as the song it
  /// found, in that song's own folder. An entry nothing matches is kept as
  /// it was read, and greyed.
  Future<PlaylistImport> importFile(PickedPlaylistFile picked) =>
      _serial(() async {
        if (!isPlaylistName(picked.name)) {
          return const PlaylistImport(status: PlaylistStatus.bad);
        }
        final rel = picked.relPath;
        final slash = rel == null ? -1 : rel.lastIndexOf('/');
        final dir = slash > 0 ? '/${rel!.substring(0, slash)}' : '/';
        final read = readPlaylistBytes(picked.bytes, dir: dir);
        final resolver = TrackResolver(await _library.tracks());
        var unresolved = 0;
        final entries = <PlaylistEntry>[];
        for (final m in read.entries) {
          final e = PlaylistEntry.fromM3u(m, folder: picked.folder);
          final t = resolver.resolveEntry(e);
          // A song whose path a playlist file cannot keep stays as read.
          if (t == null || !keepablePath(_entryOf(t))) {
            unresolved++;
            entries.add(e);
            continue;
          }
          entries.add(
            PlaylistEntry(
              path: t.path,
              folder: t.folder,
              title: e.title.isNotEmpty ? e.title : t.title,
              artist: e.artist.isNotEmpty || e.title.isNotEmpty
                  ? e.artist
                  : t.artist,
              secs: e.secs != 0 ? e.secs : t.durationMs ~/ 1000,
            ),
          );
        }
        final Map<String, PlaylistDocument> all;
        try {
          all = await _allNamed();
        } on Object {
          return const PlaylistImport(status: PlaylistStatus.error);
        }
        final name = freeName(
          importedName(picked.name),
          all.values.map((d) => d.name),
        );
        final created = await _create(name, entries);
        return PlaylistImport(
          status: created.status,
          ref: created.ref,
          name: name,
          entries: entries.length,
          unresolved: unresolved,
          cut: read.cut || picked.cut,
        );
      });

  @override
  Future<PlaylistStatus?> exportPlaylist(PlaylistRef ref) async {
    final (String, List<PlaylistEntry>) doc;
    try {
      doc = await _exportable(ref);
    } on Object {
      return PlaylistStatus.error;
    }
    final resolver = TrackResolver(await _library.tracks());
    final bytes = encodeExportedPlaylist(doc.$1, doc.$2, [
      for (final e in doc.$2) resolver.resolveEntry(e),
    ]);
    final saved = await _dialogs.exportFile(exportFileName(doc.$1), bytes);
    return saved ? PlaylistStatus.ok : null;
  }

  /// The name and entries an export writes: a kept playlist's own, or a
  /// smart list's songs as they are now.
  Future<(String, List<PlaylistEntry>)> _exportable(PlaylistRef ref) async {
    switch (ref.kind) {
      case PlaylistKind.onTheGo:
        return (PlaylistKind.onTheGo.title, (await _readOnTheGo()).entries);
      case PlaylistKind.named:
        final doc = await _readNamed(ref.id!);
        if (doc == null) throw StateError('no playlist ${ref.id}');
        return (doc.name, doc.entries);
      case PlaylistKind.recentlyAdded ||
          PlaylistKind.mostPlayed ||
          PlaylistKind.topRated ||
          PlaylistKind.unplayed:
        final open = await this.open(ref);
        final byId = {for (final t in await _library.tracks()) t.id: t};
        return (
          ref.kind.title,
          [
            for (final i in open.items)
              if (byId[i.song?.id] case final t?) _entryOf(t),
          ],
        );
    }
  }
}

/// A change the rules refused, with why.
final class _Refused implements Exception {
  const _Refused(this.status);
  final PlaylistStatus status;
}
