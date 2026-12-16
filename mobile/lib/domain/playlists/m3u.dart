// SPDX-License-Identifier: MPL-2.0

/// The `.m3u` / `.m3u8` reader and writer: an exact port of the firmware's
/// `app/playlist/pl_m3u.c` (`pl_m3u.h`), checked against the vectors of
/// `tests/test_playlists.c` (`test/domain/playlists/m3u_test.dart`).
///
/// Accepts what players write in practice: an optional UTF-8 byte-order mark
/// and `#EXTM3U` header, `#EXTINF:seconds,Artist - Title` lines (the next
/// entry's title and artist; every other `#` line is a comment), blank lines,
/// LF / CRLF / CR line ends, absolute paths (`/Music/a.flac`), paths relative
/// to the playlist's own folder (`../Other/b.mp3`, `c.wav`), Windows
/// separators, a drive letter (`C:\Music\a.flac`: the drive is dropped and the
/// rest is read from the root) and `file://` URLs (percent escapes decoded). A
/// line that is valid UTF-8 is kept as it is; any other line is read as
/// Latin-1, so accents survive either way. A path that cannot name a file
/// (another URL scheme, one that climbs above the root, one that is too long)
/// is still an entry, marked unresolvable: the list greys it instead of
/// hiding it.
///
/// The firmware works on bytes, and so does this port: lengths and limits are
/// in UTF-8 bytes, as in the C.
///
/// Two additions, neither of which changes what the firmware's reader gives:
/// [M3uEntry.line] (the path line as read, so a kept unresolvable entry can be
/// written back) and [M3uParser.onComment] (the app's own comment lines,
/// `playlist_file.dart`).
library;

import 'dart:convert';

/// A resolved path's longest length, its terminating NUL included
/// (`PL_PATH_MAX`, the file system's own limit).
const int playlistPathMax = 256;

/// The longest line kept, NUL included (`PL_LINE_MAX`); a longer one is an
/// unresolvable entry (or a cut comment).
const int playlistLineMax = 384;

/// The longest `#EXTINF` title kept, NUL included (`PL_TITLE_MAX`).
const int playlistTitleMax = 48;

/// The longest `#EXTINF` artist kept, NUL included (`PL_ARTIST_MAX`).
const int playlistArtistMax = 32;

/// How much of a playlist file the firmware reads (`PARSE_MAX_BYTES` in
/// `playlist_service.c`); the rest is cut and the list marked cut.
const int playlistParseMaxBytes = 256 * 1024;

/// The header of every playlist file the firmware writes (`pl_m3u_header`).
const String m3uHeader = '#EXTM3U\n';

/// One entry of a playlist file (`pl_entry_t`).
final class M3uEntry {
  const M3uEntry({
    required this.path,
    required this.title,
    required this.artist,
    required this.secs,
    required this.resolvable,
    required this.line,
  });

  /// Absolute and normalised (`/Music/a.flac`); '' when unresolvable.
  final String path;

  /// From `#EXTINF`; '' means "derive it from the file name". For an
  /// unresolvable line with no `#EXTINF` title, what the line said.
  final String title;

  /// From `#EXTINF` (`Artist - Title`); '' when none.
  final String artist;

  /// From `#EXTINF`; 0 when unknown.
  final int secs;

  /// The line names a place (not that a file exists there: the caller checks).
  final bool resolvable;

  /// The path line as read: trimmed, Latin-1 read as such, at most
  /// [playlistLineMax] - 1 bytes. Not in the firmware's entry.
  final String line;

  @override
  String toString() =>
      'M3uEntry($path, "$title", "$artist", $secs, '
      '${resolvable ? 'resolvable' : 'unresolvable'})';
}

const int _lf = 0x0A, _cr = 0x0D, _space = 0x20, _tab = 0x09, _hash = 0x23;
const int _slash = 0x2F, _backslash = 0x5C, _percent = 0x25, _colon = 0x3A;
const int _dot = 0x2E;

/// The byte-fed parser (`pl_m3u_t`): [feed] bytes as they come, then [end].
/// Entries are handed to the callback as their lines complete.
final class M3uParser {
  /// A parse of a playlist that lives in folder [dir] (`/` or `/a/b`;
  /// `pl_m3u_init`).
  M3uParser(String dir, {this.onComment})
    : _dir = _copyCut(utf8.encode(dir.isEmpty ? '/' : dir), playlistPathMax);

  /// Called with every comment line other than `#EXTINF` (whole, not cut),
  /// in order with the entries. Not in the firmware.
  final void Function(String line)? onComment;

  final List<int> _dir;
  final List<int> _line = [];
  bool _over = false;
  bool _started = false;
  _Inf? _inf;

  /// Entries found so far.
  int entries = 0;

  /// Feeds [data]; [fn] gets every entry those bytes complete
  /// (`pl_m3u_feed`).
  void feed(List<int> data, void Function(M3uEntry e) fn) {
    final n = data.length;
    for (var i = 0; i < n; i++) {
      final c = data[i];
      if (!_started) {
        _started = true;
        // A byte-order mark, only at the very start and only whole in this
        // piece, as in the C.
        if (c == 0xEF &&
            n - i >= 3 &&
            data[i + 1] == 0xBB &&
            data[i + 2] == 0xBF) {
          i += 2;
          continue;
        }
      }
      if (c == _lf || c == _cr) {
        _lineDone(fn); // CRLF: the LF ends an empty line, which is skipped
        continue;
      }
      if (c == 0) continue;
      if (_line.length + 1 < playlistLineMax) {
        _line.add(c);
      } else {
        _over = true;
      }
    }
  }

  /// The file ended: a last line without a line end counts (`pl_m3u_end`).
  void end(void Function(M3uEntry e) fn) => _lineDone(fn);

  void _lineDone(void Function(M3uEntry e) fn) {
    final over = _over;
    var l = List<int>.of(_line);
    _line.clear();
    _over = false;
    var a = 0;
    while (a < l.length && (l[a] == _space || l[a] == _tab)) {
      a++;
    }
    var b = l.length;
    while (b > a && (l[b - 1] == _space || l[b - 1] == _tab)) {
      b--;
    }
    l = l.sublist(a, b);
    if (l.isEmpty && !over) return;
    if (!_validUtf8(l)) l = _latin1ToUtf8(l) ?? const [];
    if (l.isNotEmpty && l[0] == _hash) {
      if (!over && _startsWith(l, _extinf)) {
        _inf = _takeExtinf(l.sublist(_extinf.length));
      } else if (!over) {
        onComment?.call(_decode(l));
      }
      return; // #EXTM3U, #EXTALB, #PLAYLIST ... are comments here
    }
    final inf = _inf;
    _inf = null;
    final path = over ? null : _resolve(_dir, l);
    var title = inf?.title ?? const <int>[];
    if (path == null && title.isEmpty) {
      title = _copyCut(l, playlistTitleMax); // what the line said
    }
    entries++;
    fn(
      M3uEntry(
        path: path == null ? '' : _decode(path),
        title: _decode(title),
        artist: _decode(inf?.artist ?? const []),
        secs: inf?.secs ?? 0,
        resolvable: path != null,
        line: _decode(l),
      ),
    );
  }
}

final class _Inf {
  _Inf(this.secs, this.title, this.artist);
  final int secs;
  final List<int> title;
  final List<int> artist;
}

final List<int> _extinf = ascii.encode('#EXTINF:');
final List<int> _fileScheme = ascii.encode('file://');
final List<int> _localhost = ascii.encode('localhost/');
final List<int> _schemeSep = ascii.encode('://');
final List<int> _dashSep = ascii.encode(' - ');

// "#EXTINF:123,Artist - Title" (`take_extinf`).
_Inf _takeExtinf(List<int> rest) {
  var secs = 0;
  var i = 0;
  var neg = false;
  if (i < rest.length && rest[i] == 0x2D) {
    neg = true;
    i++;
  }
  while (i < rest.length && rest[i] >= 0x30 && rest[i] <= 0x39) {
    if (secs < 10000000) secs = secs * 10 + (rest[i] - 0x30);
    i++;
  }
  // Attributes of the extended form ("123 tvg-id=...") are not read.
  while (i < rest.length && rest[i] != 0x2C) {
    i++;
  }
  if (neg) secs = 0;
  if (i < rest.length && rest[i] == 0x2C) i++;
  while (i < rest.length && rest[i] == _space) {
    i++;
  }
  final s = rest.sublist(i);
  final sep = _indexOf(s, _dashSep);
  if (sep > 0 && sep + 3 < s.length) {
    var al = sep;
    if (al >= playlistLineMax) al = playlistLineMax - 1;
    return _Inf(
      secs,
      _copyCut(s.sublist(sep + 3), playlistTitleMax),
      _copyCut(s.sublist(0, al), playlistArtistMax),
    );
  }
  return _Inf(secs, _copyCut(s, playlistTitleMax), const []);
}

/// Resolves [raw] (one playlist line) against [dir] (`/` or `/a/b`) into an
/// absolute, normalised path with no trailing `/` (`pl_resolve`). Null when it
/// cannot name a place.
String? resolvePlaylistPath(String dir, String raw) {
  final out = _resolve(utf8.encode(dir), utf8.encode(raw));
  return out == null ? null : _decode(out);
}

List<int>? _resolve(List<int> dir, List<int> rawIn) {
  var raw = rawIn;
  var url = false;
  // file:// URL: drop the scheme (and an empty or "localhost" host), decode %XX.
  if (_startsWith(raw, _fileScheme)) {
    raw = raw.sublist(7);
    if (_startsWith(raw, _localhost)) raw = raw.sublist(9);
    url = true;
  } else if (_indexOf(raw, _schemeSep) >= 0) {
    return null; // http:, rtsp: ... not a file
  }
  final tmp = <int>[];
  for (var s = 0; s < raw.length; s++) {
    var c = raw[s];
    if (url &&
        c == _percent &&
        s + 2 < raw.length &&
        _hexv(raw[s + 1]) >= 0 &&
        _hexv(raw[s + 2]) >= 0) {
      c = _hexv(raw[s + 1]) * 16 + _hexv(raw[s + 2]);
      s += 2;
    }
    if (c == _backslash) c = _slash;
    if (c < 0x20) return null;
    if (tmp.length + 1 >= playlistLineMax) return null;
    tmp.add(c);
  }
  var rel = tmp;
  // A drive letter ("C:/Music/a.flac"; "C:a.flac" is not a path we can
  // read): the rest is read from the root.
  if (tmp.length >= 2 &&
      (tmp[0] | 32) >= 0x61 &&
      (tmp[0] | 32) <= 0x7A &&
      tmp[1] == _colon) {
    rel = tmp.sublist(2);
    if (rel.isEmpty || rel[0] != _slash) return null;
  }
  if (url && (rel.isEmpty || rel[0] != _slash)) return null;
  final full = rel.isNotEmpty && rel[0] == _slash
      ? rel
      : [...dir, _slash, ...rel];
  // Normalise: collapse separators, drop ".", resolve "..".
  final comp = <List<int>>[];
  var p = 0;
  while (p < full.length) {
    while (p < full.length && full[p] == _slash) {
      p++;
    }
    if (p >= full.length) break;
    final start = p;
    while (p < full.length && full[p] != _slash) {
      p++;
    }
    final part = full.sublist(start, p);
    if (part.length == 1 && part[0] == _dot) continue;
    if (part.length == 2 && part[0] == _dot && part[1] == _dot) {
      if (comp.isEmpty) return null; // climbs above the root
      comp.removeLast();
      continue;
    }
    if (comp.length >= 64) return null;
    comp.add(part);
  }
  if (comp.isEmpty) return null; // the root is not a file
  final out = <int>[];
  for (final c in comp) {
    if (out.length + 1 + c.length + 1 > playlistPathMax) return null;
    out
      ..add(_slash)
      ..addAll(c);
  }
  return out;
}

/// True for a name ending in `.m3u` or `.m3u8`, any case
/// (`pl_is_playlist_name`).
bool isPlaylistName(String name) {
  final b = utf8.encode(name);
  var n = b.length;
  if (n >= 5 && b[n - 1] == 0x38) n--; // .m3u8
  return n >= 5 &&
      b[n - 4] == _dot &&
      (b[n - 3] | 32) == 0x6D &&
      b[n - 2] == 0x33 &&
      (b[n - 1] | 32) == 0x75;
}

/// One entry as playlist text (`pl_format_entry`):
/// `#EXTINF:secs,Artist - Title\n<path>\n`. The title is cut to
/// [playlistTitleMax] - 1 bytes and the artist to [playlistArtistMax] - 1, and
/// a line end inside either becomes a space, so it cannot split the entry.
///
/// With [capacity] (the C's output buffer, NUL included), '' when the text
/// does not fit, as the C returns 0.
String formatPlaylistEntry(
  String path,
  String title,
  String artist,
  int secs, {
  int? capacity,
}) {
  List<int> oneLine(List<int> s) => [
    for (final c in s) c == _lf || c == _cr ? _space : c,
  ];
  final t = _decode(oneLine(_copyCut(utf8.encode(title), playlistTitleMax)));
  final a = _decode(oneLine(_copyCut(utf8.encode(artist), playlistArtistMax)));
  final s = secs & 0xFFFFFFFF;
  final text = a.isNotEmpty && t.isNotEmpty
      ? '#EXTINF:$s,$a - $t\n$path\n'
      : '#EXTINF:$s,${t.isNotEmpty ? t : a}\n$path\n';
  if (capacity != null && utf8.encode(text).length >= capacity) return '';
  return text;
}

/// Parses a whole playlist file the way the firmware reads one
/// (`parse_file` in `playlist_service.c`): at most [maxBytes]; a longer file
/// is cut there, its last part line dropped, and [M3uRead.cut] set.
M3uRead readPlaylistBytes(
  List<int> bytes, {
  String dir = '/',
  int maxBytes = playlistParseMaxBytes,
  void Function(String line)? onComment,
}) {
  final out = <M3uEntry>[];
  final p = M3uParser(dir, onComment: onComment);
  if (bytes.length >= maxBytes) {
    p.feed(bytes.sublist(0, maxBytes), out.add);
    return M3uRead(out, cut: true);
  }
  p
    ..feed(bytes, out.add)
    ..end(out.add);
  return M3uRead(out, cut: false);
}

/// What [readPlaylistBytes] read.
final class M3uRead {
  const M3uRead(this.entries, {required this.cut});

  final List<M3uEntry> entries;

  /// The file was longer than the firmware reads: the list is cut.
  final bool cut;
}

// ---- helpers -------------------------------------------------------------

/// UTF-8 bytes to text. Dart's decoder drops a leading byte-order mark; the
/// C keeps one that is not at the start of the file, so it is kept here too.
String _decode(List<int> b) {
  if (b.length >= 3 && b[0] == 0xEF && b[1] == 0xBB && b[2] == 0xBF) {
    return '﻿${_decode(b.sublist(3))}';
  }
  return utf8.decode(b, allowMalformed: true);
}

bool _startsWith(List<int> s, List<int> prefix) {
  if (s.length < prefix.length) return false;
  for (var i = 0; i < prefix.length; i++) {
    if (s[i] != prefix[i]) return false;
  }
  return true;
}

int _indexOf(List<int> s, List<int> needle) {
  for (var i = 0; i + needle.length <= s.length; i++) {
    var ok = true;
    for (var j = 0; j < needle.length; j++) {
      if (s[i + j] != needle[j]) {
        ok = false;
        break;
      }
    }
    if (ok) return i;
  }
  return -1;
}

int _hexv(int c) {
  if (c >= 0x30 && c <= 0x39) return c - 0x30;
  final l = c | 32;
  return l >= 0x61 && l <= 0x66 ? l - 0x61 + 10 : -1;
}

/// [src] cut to at most [cap] - 1 bytes, never inside a UTF-8 sequence
/// (`copy_cut`).
List<int> _copyCut(List<int> src, int cap) {
  var n = src.length;
  if (n >= cap) {
    n = cap - 1;
    while (n > 0 && (src[n] & 0xC0) == 0x80) {
      n--;
    }
  }
  return src.sublist(0, n);
}

/// `copy_cut` on text: [s] cut to at most [cap] - 1 UTF-8 bytes.
String copyCutText(String s, int cap) => _decode(_copyCut(utf8.encode(s), cap));

/// The C's lax check (`valid_utf8`): lead bytes and continuation bytes only.
bool _validUtf8(List<int> s) {
  var i = 0;
  while (i < s.length) {
    final c = s[i++];
    final int more;
    if (c < 0x80) {
      more = 0;
    } else if ((c & 0xE0) == 0xC0 && c >= 0xC2) {
      more = 1;
    } else if ((c & 0xF0) == 0xE0) {
      more = 2;
    } else if ((c & 0xF8) == 0xF0 && c <= 0xF4) {
      more = 3;
    } else {
      return false;
    }
    for (var k = 0; k < more; k++) {
      if (i >= s.length || (s[i] & 0xC0) != 0x80) return false;
      i++;
    }
  }
  return true;
}

/// Latin-1 to UTF-8 (`latin1_to_utf8`, into the C's `PL_LINE_MAX * 2`
/// buffer); null when it would not fit.
List<int>? _latin1ToUtf8(List<int> s) {
  const cap = playlistLineMax * 2;
  final out = <int>[];
  for (final c in s) {
    final need = c < 0x80 ? 1 : 2;
    if (out.length + need + 1 > cap) return null;
    if (c < 0x80) {
      out.add(c);
    } else {
      out
        ..add(0xC0 | (c >> 6))
        ..add(0x80 | (c & 0x3F));
    }
  }
  return out;
}
