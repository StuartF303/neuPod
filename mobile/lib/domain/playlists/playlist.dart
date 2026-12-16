// SPDX-License-Identifier: MPL-2.0

/// The playlists' models: what a kept playlist holds, the list of lists, and
/// one list's rows as the screens show them. The device's rules are in
/// `app/runtime/playlist_service.c` and `app/ui/ui_playlists.c`; where they
/// are ported is said on each.
library;

import 'package:neupod/domain/library_view/library_view.dart';
import 'package:neupod/domain/playlists/m3u.dart';

/// The most songs On-The-Go holds (`PLS_OTG_MAX`).
const int onTheGoMax = 100;

/// Recently added: the newest files (`PLS_RECENT_N`).
const int recentlyAddedCount = 50;

/// Most played: the most played songs (`PLS_MOST_N`).
const int mostPlayedCount = 25;

/// Top rated takes songs with this many stars or more (`open_plays`).
const int topRatedFromStars = 4;

/// The most rows a smart list holds (`PLS_ENTRIES_MAX`): Top rated and
/// Unplayed stop here.
const int smartListMax = 128;

/// One song of a kept playlist (On-The-Go or a named one), as its file holds
/// it.
///
/// [path] is the song's place in its library folder in the device's form:
/// `/` and the path relative to the folder, as a card's root gives it and as
/// the ratings and play counts are keyed (`'/' + tracks.rel_path`, decision
/// 0011). [folder] says which of the app's library folders it was in, when
/// that is known, so two folders holding the same path are told apart.
final class PlaylistEntry {
  const PlaylistEntry({
    required this.path,
    this.folder,
    this.title = '',
    this.artist = '',
    this.secs = 0,
    this.resolvable = true,
    this.line = '',
  });

  /// The entry a parsed line gives ([M3uEntry]), in [folder] when known.
  factory PlaylistEntry.fromM3u(M3uEntry e, {String? folder}) => PlaylistEntry(
    path: e.path,
    folder: e.resolvable ? folder : null,
    title: e.title,
    artist: e.artist,
    secs: e.secs,
    resolvable: e.resolvable,
    line: e.resolvable ? '' : e.line,
  );

  /// `/Artist/Album/01 Song.flac`; '' when the line named no place
  /// ([resolvable] false).
  final String path;

  /// The library folder's id (neupod_storage's root id, `sources
  /// .uri_or_bookmark`), or null when not known (an entry imported from a
  /// file outside the app's folders, or one never matched).
  final String? folder;

  /// From `#EXTINF`, '' for none: shown when the song is not in the library.
  final String title;
  final String artist;

  /// The length from `#EXTINF`, 0 when unknown.
  final int secs;

  /// False for a line that cannot name a file (`http://...`, one that climbs
  /// above the root): kept in a named playlist and greyed; On-The-Go drops
  /// such lines when it is next written, as the device does (`rw_cb`).
  final bool resolvable;

  /// For an unresolvable entry, the line as it was read, so it is written
  /// back unchanged; '' otherwise.
  final String line;

  PlaylistEntry withFolder(String? f) => PlaylistEntry(
    path: path,
    folder: f,
    title: title,
    artist: artist,
    secs: secs,
    resolvable: resolvable,
    line: line,
  );

  @override
  bool operator ==(Object other) =>
      other is PlaylistEntry &&
      other.path == path &&
      other.folder == folder &&
      other.title == title &&
      other.artist == artist &&
      other.secs == secs &&
      other.resolvable == resolvable &&
      other.line == line;

  @override
  int get hashCode =>
      Object.hash(path, folder, title, artist, secs, resolvable, line);

  @override
  String toString() =>
      'PlaylistEntry(${resolvable ? path : '!$line'}'
      '${folder == null ? '' : ' in $folder'}, "$title", "$artist", $secs)';
}

/// A kept playlist: On-The-Go or a named one.
final class PlaylistDocument {
  const PlaylistDocument({required this.name, required this.entries});

  /// The name shown in the list of lists.
  final String name;
  final List<PlaylistEntry> entries;
}

/// The lists of Music > Playlists, in the device's order (`pls_kind_t`).
enum PlaylistKind {
  onTheGo('On-The-Go'),
  recentlyAdded('Recently added'),
  mostPlayed('Most played'),
  topRated('Top rated'),
  unplayed('Unplayed'),

  /// A playlist the owner made, saved or imported (the device's playlist
  /// files, `PLS_FILE`).
  named('');

  const PlaylistKind(this.title);

  /// The name the device gives a smart list (`do_catalog`); '' for [named].
  final String title;

  bool get isSmart => this != onTheGo && this != named;
}

/// Which list: a smart one by its kind, or a named one by its id.
final class PlaylistRef {
  const PlaylistRef(this.kind) : id = null;
  const PlaylistRef.named(String this.id) : kind = PlaylistKind.named;

  static const onTheGo = PlaylistRef(PlaylistKind.onTheGo);

  final PlaylistKind kind;

  /// The named playlist's id (its file's name), null for the others.
  final String? id;

  @override
  bool operator ==(Object other) =>
      other is PlaylistRef && other.kind == kind && other.id == id;

  @override
  int get hashCode => Object.hash(kind, id);

  @override
  String toString() => id == null ? 'PlaylistRef($kind)' : 'PlaylistRef($id)';
}

/// One row of the list of lists (`pls_item_t`).
final class PlaylistSummary {
  const PlaylistSummary({
    required this.ref,
    required this.name,
    required this.count,
    this.countKnown = true,
    this.countCapped = false,
  });

  final PlaylistRef ref;
  final String name;

  /// The count at the right of the row.
  final int count;

  /// False: the library or the file could not say (the row shows no count).
  final bool countKnown;

  /// The count is a floor (`128+`).
  final bool countCapped;

  @override
  String toString() =>
      'PlaylistSummary($name, ${countKnown ? '$count${countCapped ? '+' : ''}' : '?'})';
}

/// How a row of an open list stands (`pls_ent_state_t`). Anything but [ok]
/// is greyed and left out when the list is played.
enum PlaylistEntryState {
  ok,

  /// The line names no place (`PLS_ENT_UNRESOLVABLE`).
  unresolvable,

  /// No song of the library is at its path (`PLS_ENT_MISSING`).
  missing,

  /// The song is in the library but cannot be played (`PLS_ENT_CANT_PLAY`;
  /// the reason is the song's own, owner decision 19).
  cantPlay,
}

/// One row of an open list (`pls_entry_view_t`).
final class PlaylistItem {
  const PlaylistItem({
    required this.title,
    required this.state,
    this.song,
    this.artist = '',
    this.folder = '',
    this.stars = 0,
    this.plays = 0,
    this.entry,
  });

  /// The library's song, when the row is one.
  final Song? song;

  /// Never empty: the song's title, the `#EXTINF` title, the file name
  /// without its extension (`stem_of`), or what the line said.
  final String title;

  /// The song's artist, or the `#EXTINF` artist; '' when none.
  final String artist;

  /// The name of the folder that holds the file (`folder_of`): the second
  /// line of a row with no artist.
  final String folder;

  final PlaylistEntryState state;

  /// Top rated: the song's rating (stars on the row); 0 in the other lists.
  final int stars;

  /// Most played: the song's counted plays; 0 in the other lists.
  final int plays;

  /// On-The-Go and named playlists: the kept entry behind the row.
  final PlaylistEntry? entry;

  bool get playable => state == PlaylistEntryState.ok;

  @override
  String toString() => 'PlaylistItem($title, $state)';
}

/// An open list.
final class PlaylistContents {
  const PlaylistContents({
    required this.ref,
    required this.name,
    required this.items,
    this.cut = false,
  });

  final PlaylistRef ref;
  final String name;
  final List<PlaylistItem> items;

  /// The list was cut at a limit (`pls_entry_truncated`): its count shows
  /// as a floor.
  final bool cut;

  /// The songs Select plays from (`play_from`: greyed rows left out).
  List<Song> get playableSongs => [
    for (final i in items)
      if (i.playable && i.song != null) i.song!,
  ];
}

/// What a playlist request answered (`pls_status_t`, plus the app's own
/// outcomes for named playlists).
enum PlaylistStatus {
  ok,

  /// On-The-Go holds [onTheGoMax] songs (`PLS_FULL`).
  full,

  /// Already in On-The-Go (`PLS_DUPLICATE`).
  duplicate,

  /// Nothing to act on: an index out of range, a song the library does not
  /// have (`PLS_BAD`).
  bad,

  /// A read or write failed (`PLS_ERROR`).
  error,

  /// No such named playlist.
  notFound,

  /// A name that is empty once trimmed.
  emptyName,

  /// Another named playlist has this name (any case).
  nameTaken;

  /// The device's words for it (`pls_status_text`); the app's own for the
  /// statuses the device has not.
  String get text => switch (this) {
    ok => '',
    full => 'On-The-Go is full',
    duplicate => 'Already in On-The-Go',
    bad => "Can't add this",
    error => "Can't save the playlist",
    notFound => 'No such playlist',
    emptyName => 'Give the playlist a name',
    nameTaken => 'A playlist has that name',
  };
}

/// What adding songs to On-The-Go did.
final class OnTheGoAdd {
  const OnTheGoAdd({
    required this.status,
    this.added = 0,
    this.duplicates = 0,
    this.leftOut = 0,
  });

  /// [PlaylistStatus.ok] when at least one song was added; otherwise why
  /// none was ([PlaylistStatus.duplicate], [PlaylistStatus.full],
  /// [PlaylistStatus.bad], [PlaylistStatus.error]).
  final PlaylistStatus status;

  /// Songs added.
  final int added;

  /// Songs already in On-The-Go, so not added again.
  final int duplicates;

  /// Songs not added because On-The-Go was full.
  final int leftOut;

  @override
  String toString() =>
      'OnTheGoAdd($status, added $added, duplicates $duplicates, '
      'left out $leftOut)';
}

/// What an import made.
final class PlaylistImport {
  const PlaylistImport({
    required this.status,
    this.ref,
    this.name = '',
    this.entries = 0,
    this.unresolved = 0,
    this.cut = false,
  });

  final PlaylistStatus status;

  /// The new named playlist.
  final PlaylistRef? ref;
  final String name;

  /// Entries read from the file.
  final int entries;

  /// Entries no song of the library matched; kept, and greyed.
  final int unresolved;

  /// The file was longer than the device reads ([playlistParseMaxBytes]).
  final bool cut;
}
