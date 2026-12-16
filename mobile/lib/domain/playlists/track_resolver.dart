// SPDX-License-Identifier: MPL-2.0

/// Finding a playlist entry's song in the app's library folders (lead call
/// for phase 6: a playlist's paths are relative to the library folder its
/// songs are in, README "Playlists").
///
/// The device reads a playlist's path as a place on its card and opens the
/// file there (`classify` in `playlist_service.c`). The app has no card: it
/// has one or more library folders, each the equivalent of the card's root
/// (the ratings key `'/' + rel_path`, decision 0011). An entry's path is
/// looked for, in this order:
///
/// 1. **Exact**: the folder the entry names ([PlaylistEntry.folder]) holds a
///    track whose path in it is the entry's path (`/A/b.flac` is
///    `A/b.flac`), byte for byte.
/// 2. **Tail**: a track whose path and the entry's path end the same way,
///    whole names compared from the file name back, the shorter of the two
///    matching entirely. So a card playlist's `/Music/A/b.flac` finds
///    `A/b.flac` in a folder picked at the card's `Music`, and `/A/b.flac`
///    finds `Music/A/b.flac` in a folder picked at the card's root. At least
///    two names must match (the file name and its folder), unless both paths
///    are a bare file name or the track is in the folder the entry names: a
///    bare `01 Intro.mp3` never finds another album's track. The
///    track matching the most names wins; then one in the folder the entry
///    names; then one whose path is exactly as long as the entry's; then the
///    folder added first; then the lowest library id. Names are compared
///    byte for byte first; only when nothing matches that way are they
///    compared again ignoring ASCII case (a card's FAT file system ignores
///    case, and `cmp_nocase` is what the device's On-The-Go compares paths
///    with).
///
/// An entry nothing matches is kept and greyed (`PLS_ENT_MISSING`).
library;

import 'package:neupod/domain/playlists/playlist.dart';
import 'package:neupod/domain/playlists/playlist_ports.dart';

/// Finds entries' songs among a library's tracks.
final class TrackResolver {
  TrackResolver(Iterable<LibraryTrack> tracks) {
    for (final t in tracks) {
      final parts = _parts(t.relPath);
      if (parts.isEmpty) continue;
      final c = _Candidate(t, parts);
      (_byName[asciiLower(parts.last)] ??= []).add(c);
      _exact['${t.folder}\u0000${parts.join('/')}'] ??= t;
    }
  }

  final _byName = <String, List<_Candidate>>{};
  final _exact = <String, LibraryTrack>{};

  /// The track for [path] (`/A/b.flac`), with [folder] the library folder
  /// the entry names, if any. Null when none matches.
  LibraryTrack? resolve(String path, {String? folder}) {
    final parts = _parts(path);
    if (parts.isEmpty) return null;
    if (folder != null) {
      final hit = _exact['$folder\u0000${parts.join('/')}'];
      if (hit != null) return hit;
    }
    final named = _byName[asciiLower(parts.last)];
    if (named == null) return null;
    return _best(named, parts, folder, caseless: false) ??
        _best(named, parts, folder, caseless: true);
  }

  /// The track of [entry], or null.
  LibraryTrack? resolveEntry(PlaylistEntry entry) =>
      entry.resolvable ? resolve(entry.path, folder: entry.folder) : null;

  static LibraryTrack? _best(
    List<_Candidate> named,
    List<String> parts,
    String? folder, {
    required bool caseless,
  }) {
    _Candidate? best;
    var bestM = 0;
    for (final c in named) {
      final m = _tail(c.parts, parts, caseless: caseless);
      if (m == 0) continue;
      // A file name alone is not enough: at least two names must match,
      // unless both paths are a bare name, or the track is in the folder
      // the entry names.
      final bare = c.parts.length == 1 && parts.length == 1;
      if (m < 2 && !bare && !(folder != null && c.track.folder == folder)) {
        continue;
      }
      if (best == null || _better(c, m, best, bestM, parts.length, folder)) {
        best = c;
        bestM = m;
      }
    }
    return best?.track;
  }

  /// Whether [a] matching [am] names beats [b] matching [bm].
  static bool _better(
    _Candidate a,
    int am,
    _Candidate b,
    int bm,
    int entryLength,
    String? folder,
  ) {
    if (am != bm) return am > bm;
    final ah = folder != null && a.track.folder == folder;
    final bh = folder != null && b.track.folder == folder;
    if (ah != bh) return ah;
    final ae = a.parts.length == entryLength;
    final be = b.parts.length == entryLength;
    if (ae != be) return ae;
    if (a.track.folderOrder != b.track.folderOrder) {
      return a.track.folderOrder < b.track.folderOrder;
    }
    return _compareIds(a.track.id, b.track.id) < 0;
  }

  /// How many names [a] and [b] share from the end, when the shorter one
  /// matches entirely; 0 otherwise.
  static int _tail(List<String> a, List<String> b, {required bool caseless}) {
    final n = a.length < b.length ? a.length : b.length;
    for (var i = 1; i <= n; i++) {
      final x = a[a.length - i];
      final y = b[b.length - i];
      if (caseless ? asciiLower(x) != asciiLower(y) : x != y) return 0;
    }
    return n;
  }
}

final class _Candidate {
  _Candidate(this.track, this.parts);
  final LibraryTrack track;
  final List<String> parts;
}

List<String> _parts(String path) => [
  for (final p in path.split('/'))
    if (p.isNotEmpty) p,
];

int _compareIds(String a, String b) {
  final x = int.tryParse(a);
  final y = int.tryParse(b);
  if (x != null && y != null) return x.compareTo(y);
  return a.compareTo(b);
}

/// [s] with ASCII capitals made small, nothing else changed (`cmp_nocase`).
String asciiLower(String s) {
  final units = s.codeUnits;
  var changed = false;
  final out = List<int>.of(units);
  for (var i = 0; i < out.length; i++) {
    final c = out[i];
    if (c >= 0x41 && c <= 0x5A) {
      out[i] = c + 32;
      changed = true;
    }
  }
  return changed ? String.fromCharCodes(out) : s;
}
