// SPDX-License-Identifier: MPL-2.0

/// The playlist screens' words: the device's where it has them
/// (`app/ui/ui_playlists.c`, `app/runtime/playlist_service.c`), and the
/// app's own for what the device does not do (saving, naming, exporting and
/// importing a playlist), each said so below.
library;

import 'package:neupod/domain/playlists/playlist.dart';
import 'package:neupod/ui/screens/browse/browse_common.dart' show groupedCount;

/// A count as the device shows it (`fmt_count`): `1,204`, `128+` when it is
/// a floor.
String playlistCount(int n, {bool capped = false}) =>
    '${groupedCount(n)}${capped ? '+' : ''}';

/// The heading of an empty list (`empty_heading`).
String emptyHeading(PlaylistKind kind) => switch (kind) {
  PlaylistKind.onTheGo => 'On-The-Go is empty',
  PlaylistKind.mostPlayed => 'Nothing played yet',
  PlaylistKind.topRated => 'No rated songs yet',
  PlaylistKind.recentlyAdded => 'Nothing new',
  PlaylistKind.unplayed => 'Everything is played',
  PlaylistKind.named => 'This playlist is empty',
};

/// The two lines under it (`pv_pane`), or none.
List<String> emptyLines(PlaylistKind kind) => switch (kind) {
  PlaylistKind.onTheGo => const [
    'On Now Playing, press Select and',
    'choose Add to On-The-Go.',
  ],
  PlaylistKind.topRated => const [
    'Rate songs on the Now Playing page:',
    'four stars or more are listed here.',
  ],
  PlaylistKind.mostPlayed => const [
    'Songs you play appear here,',
    'most played first.',
  ],
  _ => const [],
};

/// The keys line of an empty list's pane (`pv_pane`).
const String emptyKeys = 'Menu: back';

/// The last row of On-The-Go (`pv_get`), and its question (`pv_select`).
const String clearOnTheGoRow = 'Clear On-The-Go';
const String clearOnTheGoHead = 'Clear On-The-Go?';

/// `"%u %s come off the list."`, grammar as the C has it.
String clearOnTheGoSub(int n) =>
    '$n ${n == 1 ? 'song' : 'songs'} come off the list.';

/// The reason at the right of a greyed row. The device puts it on the
/// second line (`add_classified`); the app's greyed rows carry it at the
/// right (owner decision 19). A song that cannot play gives its own reason;
/// a song the library does not have says `Not in the library` (the UI
/// styles design's reason for it; the device says `Not on the card`); a
/// line that names no place says the device's `Can't find this file`
/// (`pv_select`'s toast for it; its second line says `Not a path on the
/// card`).
String playlistReason(PlaylistItem item) => switch (item.state) {
  PlaylistEntryState.ok => '',
  PlaylistEntryState.cantPlay =>
    item.song?.unplayableReason ?? "Can't play this",
  PlaylistEntryState.missing => 'Not in the library',
  PlaylistEntryState.unresolvable => "Can't find this file",
};

/// A row's second line (`add_classified`, `sub_with`): the artist, or the
/// folder when there is none; in Most played, `Artist · 12 plays`.
String playlistSubtitle(PlaylistKind kind, PlaylistItem item) {
  final base = item.artist.isNotEmpty ? item.artist : item.folder;
  if (kind != PlaylistKind.mostPlayed) return base;
  final tail = '${item.plays} ${item.plays == 1 ? 'play' : 'plays'}';
  return item.artist.isEmpty ? tail : '${item.artist} · $tail';
}

// ---- the app's own (the device has no editor for its playlist files) ----

/// On-The-Go's row that saves it as a named playlist.
const String saveAsRow = 'Save as Playlist';

/// A named playlist's rows.
const String renameRow = 'Rename Playlist';
const String deleteRow = 'Delete Playlist';

/// Every list's row that offers it as a `.m3u8` file.
const String exportRow = 'Export Playlist';

/// The Playlists screen's last row.
const String importRow = 'Import Playlist';

/// The Delete question (as Clear On-The-Go's: Select = Delete, Menu =
/// Keep).
const String deleteHead = 'Delete Playlist?';
String deleteSub(String name) => '$name goes. The songs stay.';

/// The name entry's titles.
const String saveAsTitle = 'Save as';
const String renameTitle = 'Rename';

/// The status bar after an import that left lines unmatched (kept, greyed):
/// `3 of 20 not found`.
String importUnmatched(int unresolved, int entries) =>
    '$unresolved of $entries not found';

/// The panels of import and export.
const String importFailedTitle = "Can't import";
const String importNotPlaylist = 'Choose an .m3u or .m3u8 file.';
const String importCutTitle = 'Playlist cut short';
const String importCutMessage =
    'The file is longer than neuPod reads. Only its first part was imported.';
const String exportFailedTitle = "Can't export";
const String exportFailedMessage = "The playlist couldn't be written.";
const String openFailedTitle = "Can't open";
const String openFailedMessage = "The playlist couldn't be read.";
const String saveFailedTitle = "Can't save";
