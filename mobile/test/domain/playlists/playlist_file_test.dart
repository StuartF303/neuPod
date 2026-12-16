// SPDX-License-Identifier: MPL-2.0

// The playlist files' text: the kept files (On-The-Go and named playlists)
// and the exported ones, each read back through the firmware's reader.

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:neupod/domain/playlists/m3u.dart';
import 'package:neupod/domain/playlists/playlist.dart';
import 'package:neupod/domain/playlists/playlist_file.dart';
import 'package:neupod/domain/playlists/playlist_ports.dart';

void main() {
  const a = PlaylistEntry(
    path: '/Aurora Lane/First Light/01 Dawn.flac',
    folder: 'content://tree/primary%3AMusic',
    title: 'Dawn',
    artist: 'Aurora Lane',
    secs: 215,
  );
  const b = PlaylistEntry(path: '/Café/Zürich.mp3', title: 'Zürich');
  const gone = PlaylistEntry(
    path: '',
    title: 'Stream',
    resolvable: false,
    line: 'http://host/a.mp3',
  );

  group('kept files', () {
    test('a named playlist round-trips through the reader', () {
      final bytes = encodeKeptPlaylist(
        const PlaylistDocument(name: 'Night drive', entries: [a, b, gone]),
      );
      final doc = decodeKeptPlaylist(bytes);
      expect(doc.name, 'Night drive');
      expect(doc.entries, [a, b, gone]);
    });

    test('the text is what the device writes, plus two comment lines', () {
      final text = utf8.decode(
        encodeKeptPlaylist(const PlaylistDocument(name: 'N', entries: [a, b])),
      );
      expect(
        text,
        '#EXTM3U\n'
        '#PLAYLIST:N\n'
        '#NEUPOD-FOLDER:content://tree/primary%3AMusic\n'
        '#EXTINF:215,Aurora Lane - Dawn\n'
        '/Aurora Lane/First Light/01 Dawn.flac\n'
        '#EXTINF:0,Zürich\n'
        '/Café/Zürich.mp3\n'
        '# end\n',
      );
      // The device's own reader (no comment hook) reads the same songs.
      final read = readPlaylistBytes(utf8.encode(text), dir: '/.neupod');
      expect(read.entries.map((e) => e.path), [a.path, b.path]);
      expect(read.entries.first.title, 'Dawn');
    });

    test('On-The-Go has no name line and ends whole', () {
      final bytes = encodeKeptPlaylist(
        const PlaylistDocument(name: 'On-The-Go', entries: [b]),
        named: false,
      );
      expect(utf8.decode(bytes), isNot(contains('#PLAYLIST')));
      expect(isWholeKeptFile(bytes), isTrue);
      expect(
        isWholeKeptFile(Uint8List.sublistView(bytes, 0, bytes.length - 1)),
        isFalse,
      );
      expect(
        decodeKeptPlaylist(bytes, fallbackName: 'On-The-Go').name,
        'On-The-Go',
      );
    });

    test('a folder line names only the next song', () {
      final doc = decodeKeptPlaylist(
        Uint8List.fromList(
          utf8.encode(
            '#EXTM3U\n#NEUPOD-FOLDER:f1\n/a.flac\n/b.flac\n'
            '#NEUPOD-FOLDER:f2\n#EXTINF:1,T\n/c.flac\n',
          ),
        ),
      );
      expect(doc.entries.map((e) => e.folder), ['f1', null, 'f2']);
      expect(doc.entries.last.title, 'T');
    });

    test('a name with a line end stays one line', () {
      final doc = decodeKeptPlaylist(
        encodeKeptPlaylist(
          const PlaylistDocument(name: 'Two\nlines', entries: []),
        ),
      );
      expect(doc.name, 'Two lines');
      expect(doc.entries, isEmpty);
    });
  });

  group('exported files', () {
    const track = LibraryTrack(
      id: '7',
      folder: 'content://tree/primary%3AMusic',
      folderOrder: 1,
      relPath: 'Aurora Lane/First Light/01 Dawn.flac',
      size: 10,
      mtime: 1,
      title: 'Dawn (tag)',
      artist: 'Aurora Lane',
      durationMs: 215900,
    );

    test('paths are relative to the library folder holding the songs', () {
      final text = utf8.decode(
        encodeExportedPlaylist(
          'Night drive',
          [a, b, gone],
          [track, null, null],
        ),
      );
      expect(
        text,
        '#EXTM3U\n'
        '#PLAYLIST:Night drive\n'
        '#EXTINF:215,Aurora Lane - Dawn (tag)\n'
        'Aurora Lane/First Light/01 Dawn.flac\n'
        '#EXTINF:0,Zürich\n'
        'Café/Zürich.mp3\n'
        '#EXTINF:0,Stream\n'
        'http://host/a.mp3\n',
      );
    });

    test("on a card's /Music the device finds every song in /Music", () {
      final bytes = encodeExportedPlaylist('N', [a, b], [track, null]);
      final read = readPlaylistBytes(bytes, dir: '/Music');
      expect(read.entries.map((e) => e.path), [
        '/Music/Aurora Lane/First Light/01 Dawn.flac',
        '/Music/Café/Zürich.mp3',
      ]);
    });

    test('file names', () {
      expect(exportFileName('Night drive'), 'Night drive.m3u8');
      expect(exportFileName('a/b: c?'), 'a_b_ c_.m3u8');
      expect(exportFileName('  '), 'Playlist.m3u8');
      expect(exportFileName('..hidden'), 'hidden.m3u8');
      expect(importedName('Night drive.M3U8'), 'Night drive');
      expect(importedName('old.m3u'), 'old');
      expect(importedName('.m3u'), '.m3u');
    });
  });

  test('an export read back gives every path it wrote, awkward names too', () {
    const rels = [
      'Plain/01 Song.flac',
      '#1 Record/01 Hash.flac', // would be a comment
      ' Lead space/01.flac', // would be trimmed
      'C:/01 Drive.flac', // would read as a drive letter
      'a:b/c.flac',
      'Deep/#x/ y/z.flac',
    ];
    final tracks = [
      for (final (i, r) in rels.indexed)
        LibraryTrack(
          id: '$i',
          folder: 'f',
          folderOrder: 1,
          relPath: r,
          size: 1,
          mtime: 1,
        ),
    ];
    final bytes = encodeExportedPlaylist('N', [
      for (final t in tracks) PlaylistEntry(path: t.path),
    ], tracks);
    for (final dir in ['/', '/Music', '/a/b']) {
      final read = readPlaylistBytes(bytes, dir: dir);
      final base = dir == '/' ? '' : dir;
      expect(read.entries.map((e) => e.path), [
        for (final r in rels) '$base/$r',
      ]);
    }
    final text = utf8.decode(bytes);
    expect(text, contains('\nPlain/01 Song.flac\n'));
    expect(text, contains('\n./#1 Record/01 Hash.flac\n'));
    expect(text, contains('\n./C:/01 Drive.flac\n'));
    expect(exportLine('a:b/c.flac'), './a:b/c.flac'); // reads as drive a:
    expect(exportLine('ab:c/d.flac'), 'ab:c/d.flac');
  });
}
