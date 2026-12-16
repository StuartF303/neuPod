// SPDX-License-Identifier: MPL-2.0

/// Named playlists' rules (README "Playlists": create, rename, reorder,
/// delete). The device has no editor for its playlist files (it only reads
/// them); these are the app's own, kept to what the spec asks:
///
/// - a name is trimmed, line ends become spaces, and it must not be empty
///   ([PlaylistStatus.emptyName]);
/// - two named playlists cannot have the same name, ignoring ASCII case, as
///   two files in one folder of a card cannot ([PlaylistStatus.nameTaken]);
/// - a named playlist has no song limit and may hold a song twice; entries
///   that name no place are kept (greyed), unlike On-The-Go's.
library;

import 'package:neupod/domain/playlists/on_the_go.dart';
import 'package:neupod/domain/playlists/playlist.dart';
import 'package:neupod/domain/playlists/track_resolver.dart';

/// [name] as kept: trimmed, one line.
String normaliseName(String name) =>
    name.replaceAll(RegExp('[\r\n]+'), ' ').trim();

/// Whether [name] can name a playlist, given the names [taken] by the
/// others.
PlaylistStatus checkName(String name, Iterable<String> taken) {
  final n = normaliseName(name);
  if (n.isEmpty) return PlaylistStatus.emptyName;
  final key = asciiLower(n);
  if (taken.any((t) => asciiLower(normaliseName(t)) == key)) {
    return PlaylistStatus.nameTaken;
  }
  return PlaylistStatus.ok;
}

/// [name], or with ` 2`, ` 3`, ... after it, whichever is first free among
/// [taken] (an imported file's name, when a playlist already has it).
String freeName(String name, Iterable<String> taken) {
  final base = normaliseName(name).isEmpty ? 'Playlist' : normaliseName(name);
  if (checkName(base, taken) == PlaylistStatus.ok) return base;
  for (var i = 2; ; i++) {
    final n = '$base $i';
    if (checkName(n, taken) == PlaylistStatus.ok) return n;
  }
}

/// [list] with [songs] added at the end.
ListChange namedAdd(List<PlaylistEntry> list, List<PlaylistEntry> songs) =>
    songs.any((s) => !s.resolvable || s.path.isEmpty)
    ? ListChange(PlaylistStatus.bad, list)
    : ListChange(PlaylistStatus.ok, [...list, ...songs]);

/// [list] without the entry at [index].
ListChange namedRemove(List<PlaylistEntry> list, int index) =>
    index < 0 || index >= list.length
    ? ListChange(PlaylistStatus.bad, list)
    : ListChange(PlaylistStatus.ok, [...list]..removeAt(index));

/// [list] with the entry at [from] moved to [to].
ListChange namedMove(List<PlaylistEntry> list, int from, int to) =>
    moveEntry(list, from, to);
