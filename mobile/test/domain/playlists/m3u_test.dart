// SPDX-License-Identifier: MPL-2.0

// The firmware's playlist reader and writer (`app/playlist/pl_m3u.c`), checked
// with the vectors of its own tests: each test here is the test of the same
// name in `tests/test_playlists.c`, with the same inputs and the same
// expected results. Byte strings are written as in the C (`\xE9` is the byte
// 0xE9), so a Latin-1 input is the same bytes.

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:neupod/domain/playlists/m3u.dart';

/// The bytes of a C string literal: each char code is one byte.
List<int> c(String s) => [for (final u in s.codeUnits) u & 0xFF];

/// The text of UTF-8 bytes written as a C string literal.
String u(String s) => utf8.decode(c(s));

List<M3uEntry> parse(String dir, List<int> text) {
  final out = <M3uEntry>[];
  final p = M3uParser(dir)
    ..feed(text, out.add)
    ..end(out.add);
  expect(p.entries, out.length);
  return out;
}

void main() {
  test('extinf gives title, artist and length, and paths resolve against '
      "the playlist's folder", () {
    final t = c(
      '#EXTM3U\n#EXTINF:215,Aurora Lane - First Light\n'
      '../Music/Aurora Lane/First Light/01.flac\n'
      '#EXTINF:99,Just A Title\n/Music/b.mp3\n\n#PLAYLIST:ignored\nc.wav\n',
    );
    final g = parse('/Playlists', t);
    expect(g, hasLength(3));
    expect(g[0].path, '/Music/Aurora Lane/First Light/01.flac');
    expect(g[0].artist, 'Aurora Lane');
    expect(g[0].title, 'First Light');
    expect(g[0].secs, 215);
    expect(g[0].resolvable, isTrue);
    expect(g[1].path, '/Music/b.mp3');
    expect(g[1].title, 'Just A Title');
    expect(g[1].artist, '');
    expect(g[2].path, '/Playlists/c.wav');
    expect(g[2].title, ''); // no EXTINF: the caller derives the title
  });

  test('line ends, a byte-order mark and a missing final newline', () {
    var g = parse(
      '/',
      c('\xEF\xBB\xBF#EXTM3U\r\n/a.flac\r\n/b.flac\r\n/c.flac'),
    );
    expect(g, hasLength(3));
    expect(g[0].path, '/a.flac');
    expect(g[2].path, '/c.flac');
    g = parse('/', c('/a.flac\r/b.flac\r'));
    expect(g, hasLength(2));
  });

  test('a feed in small pieces gives the same entries', () {
    final t = c('#EXTM3U\n#EXTINF:1,A - B\n/x/y.flac\n/z.mp3\n');
    final g = <M3uEntry>[];
    final p = M3uParser('/');
    for (var i = 0; i < t.length; i++) {
      p.feed(t.sublist(i, i + 1), g.add);
    }
    p.end(g.add);
    expect(g, hasLength(2));
    expect(g[0].path, '/x/y.flac');
    expect(g[0].artist, 'A');
  });

  test('windows paths, drive letters and file urls', () {
    expect(
      resolvePlaylistPath('/Playlists', r'..\Music\a b.flac'),
      '/Music/a b.flac',
    );
    // The drive is dropped.
    expect(resolvePlaylistPath('/', r'C:\Music\x.flac'), '/Music/x.flac');
    expect(
      resolvePlaylistPath('/p', 'file:///Music/Caf%C3%A9/t%201.flac'),
      u('/Music/Caf\xC3\xA9/t 1.flac'),
    );
    expect(resolvePlaylistPath('/a/b', './c/../d.mp3'), '/a/b/d.mp3');
    expect(resolvePlaylistPath('/a/b', '/x//y/./z.wav'), '/x/y/z.wav');
  });

  test('paths that cannot name a place stay entries but are unresolvable', () {
    expect(resolvePlaylistPath('/p', '../../x.flac'), isNull); // above the root
    expect(resolvePlaylistPath('/p', 'http://host/a.mp3'), isNull);
    expect(resolvePlaylistPath('/p', 'C:song.mp3'), isNull);
    expect(resolvePlaylistPath('/p', '/'), isNull);
    final g = parse(
      '/p',
      c('#EXTINF:5,T\nhttp://host/a.mp3\n../../up.flac\n/ok.flac\n'),
    );
    expect(g, hasLength(3));
    expect(g[0].resolvable, isFalse);
    // The title from #EXTINF still shows on the greyed row.
    expect(g[0].title, 'T');
    expect(g[1].resolvable, isFalse);
    expect(g[1].title, '../../up.flac'); // otherwise what the line said
    expect(g[2].resolvable, isTrue);
  });

  test('a line that is not UTF-8 is read as Latin-1', () {
    var g = parse(
      '/',
      c('/Music/Caf\xE9/Z\xFCrich.flac\n#EXTINF:1,B\xE9ni\n/Music/b.flac\n'),
    );
    expect(g, hasLength(2));
    expect(g[0].path, u('/Music/Caf\xC3\xA9/Z\xC3\xBCrich.flac'));
    expect(g[1].title, u('B\xC3\xA9ni'));
    // Valid UTF-8 stays as it is.
    g = parse('/', c('/Music/Caf\xC3\xA9.flac\n'));
    expect(g[0].path, u('/Music/Caf\xC3\xA9.flac'));
  });

  test('a very long line is an unresolvable entry, not a crash', () {
    final big = List<int>.filled(1200, 0x61);
    big[0] = 0x2F;
    big[big.length - 1] = 0x0A;
    final g = parse('/', big);
    expect(g, hasLength(1));
    expect(g[0].resolvable, isFalse);
  });

  test('playlist file names', () {
    expect(isPlaylistName('a.m3u'), isTrue);
    expect(isPlaylistName('Night drive.M3U8'), isTrue);
    expect(isPlaylistName('x.m3u8'), isTrue);
    expect(isPlaylistName('a.mp3'), isFalse);
    expect(isPlaylistName('m3u'), isFalse);
    expect(isPlaylistName('.m3u9'), isFalse);
    expect(isPlaylistName('a.m3'), isFalse);
    expect(isPlaylistName('a.m3u8x'), isFalse);
  });

  test("On-The-Go's text round-trips through the reader", () {
    final text =
        m3uHeader +
        formatPlaylistEntry('/Music/A/b.flac', 'Song', 'Artist', 183) +
        formatPlaylistEntry('/Music/C/d.mp3', 'Only title', '', 0) +
        // A line end cannot split an entry.
        formatPlaylistEntry('/Music/E/f.wav', 'Two\nlines', 'Ar\rtist', 7);
    final g = parse('/.neupod', utf8.encode(text));
    expect(g, hasLength(3));
    expect(g[0].path, '/Music/A/b.flac');
    expect(g[0].title, 'Song');
    expect(g[0].artist, 'Artist');
    expect(g[0].secs, 183);
    expect(g[1].title, 'Only title');
    expect(g[1].artist, '');
    expect(g[2].path, '/Music/E/f.wav');
    expect(g[2].title, 'Two lines');
    // char tiny[8]: it does not fit.
    expect(
      formatPlaylistEntry('/Music/A/b.flac', 'Song', 'Artist', 1, capacity: 8),
      '',
    );
  });

  // Beyond the C's tests: the port's own edges, each as the C behaves
  // (checked against the compiled pl_m3u.c with 90,000 random inputs while
  // porting; see the PR).
  group('port details', () {
    test('a byte-order mark is skipped only as the first bytes fed', () {
      final g = <M3uEntry>[];
      final p = M3uParser('/');
      for (final b in c('\xEF\xBB\xBF/a.flac\n')) {
        p.feed([b], g.add);
      }
      p.end(g.add);
      // Fed a byte at a time the mark is not whole in one piece: kept, as in
      // the C, so the line is not the path /a.flac.
      expect(g.single.path, isNot('/a.flac'));
      expect(parse('/', c('\xEF\xBB\xBF/a.flac\n')).single.path, '/a.flac');
    });

    test('titles and artists are cut on a character, in bytes', () {
      final long = 'é' * 40; // 80 bytes
      final g = parse('/', utf8.encode('#EXTINF:3,$long - $long\n/a.flac\n'));
      expect(utf8.encode(g.single.title).length, 46); // 47 bytes, whole chars
      expect(utf8.encode(g.single.artist).length, 30); // 31
      expect(g.single.title, 'é' * 23);
    });

    test('#EXTINF lengths: negative is 0, attributes are skipped', () {
      final g = parse(
        '/',
        c('#EXTINF:-1,A - B\n/a.flac\n#EXTINF:12 tvg-id="x",C\n/b.flac\n'),
      );
      expect(g[0].secs, 0);
      expect(g[1].secs, 12);
      expect(g[1].title, 'C');
    });

    test(
      'the first " - " after the skipped spaces splits artist and title',
      () {
        final g = parse('/', c('#EXTINF:1, - Only - Two\n/a.flac\n'));
        // The spaces after the comma are skipped, so the first " - " is the
        // second one.
        expect(g.single.artist, '- Only');
        expect(g.single.title, 'Two');
        final h = parse('/', c('#EXTINF:1,Solo - \n/a.flac\n'));
        // The line is trimmed first, so its " - " is gone: no artist.
        expect(h.single.artist, '');
        expect(h.single.title, 'Solo -');
      },
    );

    test('an #EXTINF applies to the next path only', () {
      final g = parse('/', c('#EXTINF:1,A - B\n#comment\n/a.flac\n/b.flac\n'));
      expect(g[0].title, 'B');
      expect(g[1].title, '');
    });

    test('file://localhost and a percent escape that is not one', () {
      expect(
        resolvePlaylistPath('/', 'file://localhost/a/b.flac'),
        '/a/b.flac',
      );
      expect(resolvePlaylistPath('/', 'file:///a%2/b.flac'), '/a%2/b.flac');
      expect(resolvePlaylistPath('/', 'file://a.flac'), isNull);
      // %00 decodes to a control character: not a path.
      expect(resolvePlaylistPath('/', 'file:///a%00.flac'), isNull);
      // Escapes are read only in a URL.
      expect(resolvePlaylistPath('/', '/a%20b.flac'), '/a%20b.flac');
    });

    test('a resolved path longer than 255 bytes is not a path', () {
      final name = 'n' * 250;
      expect(resolvePlaylistPath('/', '/abcd/$name'), isNull); // 256 bytes
      expect(resolvePlaylistPath('/', '/abc/$name'), '/abc/$name'); // 255
    });

    test('more than 64 folders deep is not a path', () {
      expect(resolvePlaylistPath('/', '/a' * 64), '/a' * 64);
      expect(resolvePlaylistPath('/', '/a' * 65), isNull);
    });

    test('a file the device would cut is read as the device reads it', () {
      final line = utf8.encode('/Music/a.flac\n');
      final bytes = [
        for (var i = 0; i < (playlistParseMaxBytes ~/ line.length) + 1; i++)
          ...line,
      ];
      final read = readPlaylistBytes(bytes);
      expect(read.cut, isTrue);
      expect(read.entries.length, playlistParseMaxBytes ~/ line.length);
      final whole = readPlaylistBytes(line);
      expect(whole.cut, isFalse);
      expect(whole.entries.single.path, '/Music/a.flac');
    });

    test('other comments reach onComment whole, in order', () {
      final seen = <String>[];
      final p = M3uParser('/', onComment: seen.add);
      final out = <M3uEntry>[];
      p
        ..feed(
          c('#EXTM3U\n#PLAYLIST:Night\n#EXTINF:1,X\n/a.flac\n# end\n'),
          out.add,
        )
        ..end(out.add);
      expect(seen, ['#EXTM3U', '#PLAYLIST:Night', '# end']);
      expect(out.single.title, 'X');
    });
  });
}
