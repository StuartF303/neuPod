// SPDX-License-Identifier: MPL-2.0

/// On-The-Go's rules: a port of the device's rewrite of its On-The-Go file
/// (`otg_save` and `rw_cb` in `app/runtime/playlist_service.c`, the gestures
/// in `app/ui/ui_playlists.c`), plus the spec's reorder (README "Playlists").
///
/// Every change rewrites the whole list, as the device rewrites the file:
///
/// - entries whose line names no place are dropped by the rewrite (`rw_cb`
///   skips them), and nothing else is;
/// - an add of a song already in the list changes nothing and answers
///   [PlaylistStatus.duplicate] (`PLS_DUPLICATE`, "Already in On-The-Go"):
///   the paths are compared ignoring ASCII case, as `cmp_nocase` does;
/// - an add of a song whose path the file cannot keep (over 255 bytes, a
///   line end) answers [PlaylistStatus.bad] (`pls_otg_add`, `PL_PATH_MAX`);
/// - an add to a list holding [onTheGoMax] songs changes nothing and answers
///   [PlaylistStatus.full] (`PLS_FULL`);
/// - remove takes an index among all the list's entries, as the rows show
///   them; an index past the end answers [PlaylistStatus.bad];
/// - clear empties it.
///
/// On-The-Go is a playlist apart from the play queue: nothing here touches
/// the queue (owner decision 22).
library;

import 'package:neupod/domain/playlists/m3u.dart';
import 'package:neupod/domain/playlists/playlist.dart';
import 'package:neupod/domain/playlists/track_resolver.dart';

/// A list after a change, and what the change answered. On anything but
/// [PlaylistStatus.ok] the list is the one before.
final class ListChange {
  const ListChange(this.status, this.entries);

  final PlaylistStatus status;
  final List<PlaylistEntry> entries;
}

/// Whether [a] and [b] are the same song for On-The-Go: the same path,
/// ignoring ASCII case (`cmp_nocase`), in the same library folder (or one of
/// them names none).
bool sameOnTheGoSong(PlaylistEntry a, PlaylistEntry b) =>
    a.resolvable &&
    b.resolvable &&
    asciiLower(a.path) == asciiLower(b.path) &&
    (a.folder == null || b.folder == null || a.folder == b.folder);

/// Whether [song]'s path can be kept in a playlist file and read back the
/// same: `pls_otg_add` refuses a path of [playlistPathMax] bytes or more, and
/// a path the reader would read as another (one with a line end or a
/// control character, a `\`, a `://`) would not be the song when read back.
bool keepablePath(PlaylistEntry song) =>
    song.resolvable &&
    song.path.isNotEmpty &&
    resolvePlaylistPath('/', song.path) == song.path;

/// The entries a rewrite keeps (`rw_cb`).
List<PlaylistEntry> _kept(List<PlaylistEntry> list) => [
  for (final e in list)
    if (e.resolvable) e,
];

/// Adds [song] at the end (`OP_OTG_ADD`).
ListChange onTheGoAdd(List<PlaylistEntry> list, PlaylistEntry song) {
  if (!keepablePath(song)) return ListChange(PlaylistStatus.bad, list);
  final kept = _kept(list);
  if (kept.any((e) => sameOnTheGoSong(e, song))) {
    return ListChange(PlaylistStatus.duplicate, list);
  }
  if (kept.length >= onTheGoMax) return ListChange(PlaylistStatus.full, list);
  return ListChange(PlaylistStatus.ok, [...kept, song]);
}

/// Adds [songs] one after the other, as that many adds would: a song
/// already there is passed over, and the adds stop when the list is full.
/// One rewrite for all of them.
(OnTheGoAdd, List<PlaylistEntry>) onTheGoAddAll(
  List<PlaylistEntry> list,
  List<PlaylistEntry> songs,
) {
  var now = list;
  var added = 0, duplicates = 0, leftOut = 0;
  for (final (i, s) in songs.indexed) {
    final c = onTheGoAdd(now, s);
    switch (c.status) {
      case PlaylistStatus.ok:
        added++;
        now = c.entries;
      case PlaylistStatus.duplicate:
        duplicates++;
      case PlaylistStatus.full:
        leftOut = songs.length - i;
      default:
        break; // not a song: passed over
    }
    if (c.status == PlaylistStatus.full) break;
  }
  final status = added > 0
      ? PlaylistStatus.ok
      : leftOut > 0
      ? PlaylistStatus.full
      : duplicates > 0
      ? PlaylistStatus.duplicate
      : PlaylistStatus.bad;
  return (
    OnTheGoAdd(
      status: status,
      added: added,
      duplicates: duplicates,
      leftOut: leftOut,
    ),
    added > 0 ? now : list,
  );
}

/// Takes the entry at [index] off (`OP_OTG_REMOVE`).
ListChange onTheGoRemove(List<PlaylistEntry> list, int index) {
  if (index < 0 || index >= list.length) {
    return ListChange(PlaylistStatus.bad, list);
  }
  return ListChange(PlaylistStatus.ok, _kept([...list]..removeAt(index)));
}

/// Empties the list (`OP_OTG_CLEAR`).
ListChange onTheGoClear(List<PlaylistEntry> list) =>
    const ListChange(PlaylistStatus.ok, []);

/// Moves the entry at [from] to [to] (the spec's reorder; the device has
/// none). Indexes are among all the list's entries.
ListChange onTheGoMove(List<PlaylistEntry> list, int from, int to) {
  final moved = moveEntry(list, from, to);
  return moved.status == PlaylistStatus.ok
      ? ListChange(PlaylistStatus.ok, _kept(moved.entries))
      : moved;
}

/// [list] with the entry at [from] moved to [to]: [PlaylistStatus.bad] when
/// either is out of range.
ListChange moveEntry(List<PlaylistEntry> list, int from, int to) {
  if (from < 0 || from >= list.length || to < 0 || to >= list.length) {
    return ListChange(PlaylistStatus.bad, list);
  }
  final out = [...list];
  final e = out.removeAt(from);
  out.insert(to, e);
  return ListChange(PlaylistStatus.ok, out);
}
