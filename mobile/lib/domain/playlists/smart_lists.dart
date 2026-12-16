// SPDX-License-Identifier: MPL-2.0

/// The smart lists, as on the device (ADR-0022; lead call for phase 6: in
/// R1, built from the library and the ratings and play counts). A port of
/// `open_recent`, `open_plays`, `open_unplayed` and the counts of
/// `do_catalog` in `app/runtime/playlist_service.c` (limits in
/// `playlist_service.h`, docs/ui.md "Playlists"):
///
/// - **Recently added**: the [recentlyAddedCount] newest files of the
///   library by their modified time, newest first; equal times keep the walk
///   order (`open_recent` inserts after an equal time and only a newer file
///   displaces the last); a file with no time is left out. A song that cannot
///   play is listed, greyed.
/// - **Most played**: the [mostPlayedCount] tracks with the most counted
///   plays; equal counts, the more recently played first.
/// - **Top rated**: every track with [topRatedFromStars] stars or more, at
///   most [smartListMax]; more stars first, then the more recently touched
///   (`stamp`).
/// - **Unplayed**: library songs with no counted play, in the Songs list's
///   (title) order, the first [smartListMax]; a song that cannot play is
///   left out.
///
/// Most played and Top rated come from the ratings and play counts, which
/// outlive the library's rows (decision 0011): a track they name that the
/// library no longer has is listed greyed, as the device lists a file that
/// is gone (`PLS_ENT_MISSING`), titled by its file name (`stem_of`).
///
/// Where the device's order leaves a tie (two rows of the plays store with
/// the same count and serial; it takes the first slot), the app orders by
/// path, then size. The app's serials are unique, so this does not happen in
/// practice.
library;

import 'dart:convert';

import 'package:neupod/domain/library_view/library_view.dart';
import 'package:neupod/domain/playlists/playlist.dart';
import 'package:neupod/domain/playlists/playlist_ports.dart';

/// Recently added.
List<PlaylistItem> recentlyAdded(
  List<LibraryTrack> tracksInWalkOrder,
  Map<String, Song> songById,
) {
  final dated =
      [
        for (final (i, t) in tracksInWalkOrder.indexed)
          if (t.mtime != 0) (i, t),
      ]..sort((a, b) {
        final c = b.$2.mtime.compareTo(a.$2.mtime);
        return c != 0 ? c : a.$1.compareTo(b.$1);
      });
  return [
    for (final (_, t) in dated.take(recentlyAddedCount))
      _itemOf(t, songById[t.id]),
  ];
}

/// Most played.
List<PlaylistItem> mostPlayed(
  List<TrackStat> stats,
  TrackKeys keys,
  Map<String, Song> songById,
) {
  final rows =
      [
        for (final s in stats)
          if (s.plays > 0) s,
      ]..sort((a, b) {
        var c = b.plays.compareTo(a.plays);
        if (c == 0) c = b.lastPlayed.compareTo(a.lastPlayed);
        return c != 0 ? c : _byKey(a, b);
      });
  return [
    for (final s in rows.take(mostPlayedCount))
      _statItem(s, keys, songById, plays: s.plays),
  ];
}

/// Top rated.
List<PlaylistItem> topRated(
  List<TrackStat> stats,
  TrackKeys keys,
  Map<String, Song> songById,
) {
  final rows =
      [
        for (final s in stats)
          if (s.stars >= topRatedFromStars) s,
      ]..sort((a, b) {
        var c = b.stars.compareTo(a.stars);
        if (c == 0) c = b.stamp.compareTo(a.stamp);
        return c != 0 ? c : _byKey(a, b);
      });
  return [
    for (final s in rows.take(smartListMax))
      _statItem(s, keys, songById, stars: s.stars > 5 ? 5 : s.stars),
  ];
}

/// Unplayed.
List<PlaylistItem> unplayed(
  List<Song> songsByTitle,
  Map<String, LibraryTrack> trackById,
  Map<(String, int), TrackStat> statByKey,
) {
  final out = <PlaylistItem>[];
  for (final song in songsByTitle) {
    if (out.length >= smartListMax) break;
    if (!song.playable) continue;
    final t = trackById[song.id];
    if (t == null) continue;
    if ((statByKey[(t.path, t.size)]?.plays ?? 0) != 0) continue;
    out.add(_itemOf(t, song));
  }
  return out;
}

/// The smart lists' rows of the list of lists (`do_catalog`): the counts
/// the device shows, worked out as it works them out (a count, not the
/// list: the library's track count less the tracks played).
List<PlaylistSummary> smartSummaries({
  required int trackCount,
  required List<TrackStat> stats,
}) {
  final played = stats.where((s) => s.plays > 0).length;
  final top = stats.where((s) => s.stars >= topRatedFromStars).length;
  final unplayedN = trackCount > played ? trackCount - played : 0;
  return [
    PlaylistSummary(
      ref: const PlaylistRef(PlaylistKind.recentlyAdded),
      name: PlaylistKind.recentlyAdded.title,
      count: trackCount < recentlyAddedCount ? trackCount : recentlyAddedCount,
    ),
    PlaylistSummary(
      ref: const PlaylistRef(PlaylistKind.mostPlayed),
      name: PlaylistKind.mostPlayed.title,
      count: played < mostPlayedCount ? played : mostPlayedCount,
      countCapped: played > mostPlayedCount,
    ),
    PlaylistSummary(
      ref: const PlaylistRef(PlaylistKind.topRated),
      name: PlaylistKind.topRated.title,
      count: top,
    ),
    PlaylistSummary(
      ref: const PlaylistRef(PlaylistKind.unplayed),
      name: PlaylistKind.unplayed.title,
      count: unplayedN < smartListMax ? unplayedN : smartListMax,
      countCapped: unplayedN > smartListMax,
    ),
  ];
}

/// The library's tracks by their ratings key (`'/' + rel_path`, size).
final class TrackKeys {
  TrackKeys(Iterable<LibraryTrack> tracks) {
    for (final t in tracks) {
      (_byPath[t.path] ??= []).add(t);
    }
    for (final l in _byPath.values) {
      l.sort((a, b) => a.folderOrder.compareTo(b.folderOrder));
    }
  }

  final _byPath = <String, List<LibraryTrack>>{};

  /// The track at [path]: of [size] bytes if one is, else the first folder's
  /// (the device opens the path whatever its size). Null when none is.
  LibraryTrack? find(String path, int size) {
    final l = _byPath[path];
    if (l == null) return null;
    for (final t in l) {
      if (t.size == size) return t;
    }
    return l.first;
  }
}

PlaylistItem _statItem(
  TrackStat s,
  TrackKeys keys,
  Map<String, Song> songById, {
  int stars = 0,
  int plays = 0,
}) {
  final t = keys.find(s.path, s.size);
  final song = t == null ? null : songById[t.id];
  if (t == null || song == null) {
    return PlaylistItem(
      title: stemOf(s.path),
      folder: folderOf(s.path),
      state: PlaylistEntryState.missing,
      stars: stars,
      plays: plays,
    );
  }
  return _itemOf(t, song, stars: stars, plays: plays);
}

PlaylistItem _itemOf(
  LibraryTrack t,
  Song? song, {
  int stars = 0,
  int plays = 0,
}) => PlaylistItem(
  song: song,
  title: song?.title ?? stemOf(t.path),
  artist: song?.artist ?? '',
  folder: folderOf(t.path),
  state: song == null
      ? PlaylistEntryState.missing
      : song.playable
      ? PlaylistEntryState.ok
      : PlaylistEntryState.cantPlay,
  stars: stars,
  plays: plays,
);

int _byKey(TrackStat a, TrackStat b) {
  final c = a.path.compareTo(b.path);
  return c != 0 ? c : a.size.compareTo(b.size);
}

/// A file's name without its extension (`stem_of`): `/Music/A/01 Song.flac`
/// gives `01 Song`. An extension is a last dot that is not the first
/// byte, with at most four bytes after it.
String stemOf(String path) {
  final slash = path.lastIndexOf('/');
  final name = slash >= 0 ? path.substring(slash + 1) : path;
  final dot = name.lastIndexOf('.');
  if (dot > 0 && utf8.encode(name.substring(dot)).length <= 5) {
    return name.substring(0, dot);
  }
  return name;
}

/// The name of the folder holding a file (`folder_of`): `/Music/A/01.flac`
/// gives `A`; '' for a file at the root.
String folderOf(String path) {
  final slash = path.lastIndexOf('/');
  if (slash <= 0) return '';
  final start = path.lastIndexOf('/', slash - 1) + 1;
  return path.substring(start, slash);
}
