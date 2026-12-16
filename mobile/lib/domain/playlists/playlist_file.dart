// SPDX-License-Identifier: MPL-2.0

/// The text of the playlist files: the ones the app keeps (On-The-Go and the
/// named playlists) and the ones it exports.
///
/// **Kept files** are ordinary UTF-8 playlists as the device writes its
/// On-The-Go (`otg_save` in `playlist_service.c`, docs/storage.md): the
/// `#EXTM3U` header, one `#EXTINF:secs,Artist - Title` line and one path per
/// song (`pl_format_entry`), and a last `# end` line that marks the file as
/// whole. Paths are the device's form, `/` and the path in the library
/// folder. Two comment lines are the app's own, and every reader that follows
/// the format (the device's included) skips them:
///
/// - `#PLAYLIST:<name>`, a named playlist's name (the extended M3U
///   directive);
/// - `#NEUPOD-FOLDER:<id>` before a song: the library folder it is in
///   ([PlaylistEntry.folder]).
///
/// **Exported files** are what a neuPod reads from its card: `#EXTM3U`,
/// `#PLAYLIST:<name>`, then each song's `#EXTINF` line and its path relative
/// to the library folder that holds it, with no leading `/` (`A/b.flac`).
/// Put at the top of that folder (a card's `/Music`), the device resolves
/// each line against the playlist's own folder and finds the song.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:neupod/domain/playlists/m3u.dart';
import 'package:neupod/domain/playlists/playlist.dart';
import 'package:neupod/domain/playlists/playlist_ports.dart';

/// The comment that names a library folder for the next song.
const String folderDirective = '#NEUPOD-FOLDER:';

/// The comment that names a playlist.
const String nameDirective = '#PLAYLIST:';

/// The last line of a whole kept file (`otg_save`).
const String endMarker = '# end\n';

/// A kept playlist's file.
Uint8List encodeKeptPlaylist(PlaylistDocument doc, {bool named = true}) {
  final b = StringBuffer(m3uHeader);
  if (named) b.write('$nameDirective${_oneLine(doc.name)}\n');
  for (final e in doc.entries) {
    if (e.folder != null) b.write('$folderDirective${_oneLine(e.folder!)}\n');
    b.write(
      formatPlaylistEntry(
        e.resolvable ? e.path : e.line,
        e.title,
        e.artist,
        e.secs,
      ),
    );
  }
  b.write(endMarker);
  return Uint8List.fromList(utf8.encode(b.toString()));
}

/// A kept playlist read back: its name ([fallbackName] when the file has
/// none) and its entries.
PlaylistDocument decodeKeptPlaylist(
  Uint8List bytes, {
  String fallbackName = '',
}) {
  String? name;
  String? folder;
  final entries = <PlaylistEntry>[];
  final p = M3uParser(
    '/',
    onComment: (line) {
      if (line.startsWith(nameDirective)) {
        name ??= line.substring(nameDirective.length).trim();
      } else if (line.startsWith(folderDirective)) {
        final f = line.substring(folderDirective.length).trim();
        folder = f.isEmpty ? null : f;
      }
    },
  );
  void add(M3uEntry e) {
    entries.add(PlaylistEntry.fromM3u(e, folder: folder));
    folder = null;
  }

  p
    ..feed(bytes, add)
    ..end(add);
  final n = name;
  return PlaylistDocument(
    name: n == null || n.isEmpty ? fallbackName : n,
    entries: entries,
  );
}

/// Whether [bytes] end with the whole-file marker (`otg_read_path`: a temp
/// file without it was cut mid-write and is not a list).
bool isWholeKeptFile(Uint8List bytes) {
  final m = utf8.encode(endMarker);
  if (bytes.length < m.length) return false;
  for (var i = 0; i < m.length; i++) {
    if (bytes[bytes.length - m.length + i] != m[i]) return false;
  }
  return true;
}

/// An exported playlist: each song's path relative to its library folder.
/// [tracks] holds each entry's library track (null for one the library does
/// not have: its kept path is written, without the leading `/`, or for a line
/// that names no place, the line as it was).
Uint8List encodeExportedPlaylist(
  String name,
  List<PlaylistEntry> entries,
  List<LibraryTrack?> tracks,
) {
  final b = StringBuffer(m3uHeader)..write('$nameDirective${_oneLine(name)}\n');
  for (var i = 0; i < entries.length; i++) {
    final e = entries[i];
    final t = tracks[i];
    if (t != null) {
      b.write(
        formatPlaylistEntry(
          exportLine(t.relPath),
          t.title.isNotEmpty ? t.title : e.title,
          t.artist.isNotEmpty ? t.artist : e.artist,
          t.durationMs > 0 ? t.durationMs ~/ 1000 : e.secs,
        ),
      );
    } else if (e.resolvable) {
      b.write(
        formatPlaylistEntry(
          exportLine(_relative(e.path)),
          e.title,
          e.artist,
          e.secs,
        ),
      );
    } else {
      b.write(formatPlaylistEntry(e.line, e.title, e.artist, e.secs));
    }
  }
  return Uint8List.fromList(utf8.encode(b.toString()));
}

/// The line an export writes for [rel], a path relative to the playlist's
/// folder: [rel] itself when the device's reader reads it back as that path,
/// else `./` and [rel] when that reads back right (a name starting with `#`
/// or a space, or a first name like `C:` that reads as a drive). A path
/// neither form keeps (a name with `://`, a backslash or a control character
/// in it, or one ending in a space) is written as it is: no line the reader
/// takes can name it.
String exportLine(String rel) {
  if (_readsBack(rel, rel)) return rel;
  final dotted = './$rel';
  return _readsBack(dotted, rel) ? dotted : rel;
}

bool _readsBack(String line, String rel) {
  final read = readPlaylistBytes(utf8.encode('$line\n'), dir: '/d').entries;
  return read.length == 1 &&
      read.single.resolvable &&
      read.single.path == '/d/$rel';
}

/// The file name an export offers: the playlist's name with the characters
/// file systems refuse made `_`, then `.m3u8`.
String exportFileName(String name) {
  final safe = name
      .replaceAll(RegExp(r'[\x00-\x1F/\\:*?"<>|]'), '_')
      .trim()
      .replaceAll(RegExp(r'^\.+'), '');
  return '${safe.isEmpty ? 'Playlist' : safe}.m3u8';
}

/// The name of a playlist imported from a file named [fileName]: the name
/// without its `.m3u` / `.m3u8`.
String importedName(String fileName) {
  final lower = fileName.toLowerCase();
  for (final ext in ['.m3u8', '.m3u']) {
    if (lower.endsWith(ext) && fileName.length > ext.length) {
      return fileName.substring(0, fileName.length - ext.length).trim();
    }
  }
  return fileName.trim();
}

String _relative(String path) =>
    path.startsWith('/') ? path.substring(1) : path;

String _oneLine(String s) => s.replaceAll(RegExp('[\r\n]'), ' ');
