// SPDX-License-Identifier: MPL-2.0

// Finding a playlist entry's song in the app's library folders: the exact
// folder and path first, then a match on the path's tail.

import 'package:flutter_test/flutter_test.dart';
import 'package:neupod/domain/playlists/playlist.dart';
import 'package:neupod/domain/playlists/playlist_ports.dart';
import 'package:neupod/domain/playlists/track_resolver.dart';

LibraryTrack t(String id, String folder, int order, String relPath) =>
    LibraryTrack(
      id: id,
      folder: folder,
      folderOrder: order,
      relPath: relPath,
      size: 1,
      mtime: 1,
    );

void main() {
  // "music" is a folder picked at a card's /Music; "card" one picked at the
  // root of another card; "docs" the phone's own folder, added first.
  final tracks = [
    t('1', 'docs', 1, 'Aurora Lane/First Light/01 Dawn.flac'),
    t('2', 'music', 2, 'Aurora Lane/First Light/01 Dawn.flac'),
    t('3', 'music', 2, 'Other/01 Dawn.flac'),
    t('4', 'card', 3, 'Music/Solo/x.flac'),
    t('5', 'music', 2, 'Café/Zürich.mp3'),
    t('6', 'music', 2, 'Mixed/Case.FLAC'),
  ];
  final r = TrackResolver(tracks);

  test('the exact path in the folder the entry names comes first', () {
    expect(
      r.resolve('/Aurora Lane/First Light/01 Dawn.flac', folder: 'music')?.id,
      '2',
    );
    expect(
      r.resolve('/Aurora Lane/First Light/01 Dawn.flac', folder: 'docs')?.id,
      '1',
    );
  });

  test('with no folder named, the same path in the folder added first', () {
    expect(r.resolve('/Aurora Lane/First Light/01 Dawn.flac')?.id, '1');
    // A folder the app no longer has: the same.
    expect(
      r.resolve('/Aurora Lane/First Light/01 Dawn.flac', folder: 'gone')?.id,
      '1',
    );
  });

  test(
    "a card's /Music/... path finds the song in a folder picked at Music",
    () {
      expect(r.resolve('/Music/Café/Zürich.mp3')?.id, '5');
      expect(
        r
            .resolve(
              '/Music/Aurora Lane/First Light/01 Dawn.flac',
              folder: 'music',
            )
            ?.id,
        '2',
      );
    },
  );

  test('a path relative to /Music finds it in a folder picked at the root', () {
    expect(r.resolve('/Solo/x.flac')?.id, '4');
  });

  test('the song matching the most names wins', () {
    expect(r.resolve('/Music/Other/01 Dawn.flac')?.id, '3');
    final nested = TrackResolver([
      t('a', 'f', 1, 'c.flac'),
      t('b', 'g', 2, 'b/c.flac'),
      t('c', 'h', 3, 'x/a/b/c.flac'),
    ]);
    // 'b/c.flac' matches two names, 'c.flac' one; 'x/a/b/c.flac' matches
    // all three of the entry's.
    expect(nested.resolve('/a/b/c.flac')?.id, 'c');
    expect(nested.resolve('/z/b/c.flac')?.id, 'b');
    // One name only: not enough, unless both are bare names or the track is
    // in the folder the entry names.
    expect(nested.resolve('/z/c.flac'), isNull);
    expect(nested.resolve('/c.flac')?.id, 'a');
    expect(nested.resolve('/z/c.flac', folder: 'f')?.id, 'a');
  });

  test(
    'the shorter path must match whole: a file name alone is not enough',
    () {
      expect(r.resolve('/Elsewhere/01 Dawn.flac'), isNull);
    },
  );

  test('case is ignored only when nothing matches exactly', () {
    expect(r.resolve('/mixed/case.flac')?.id, '6');
    final both = TrackResolver([
      t('a', 'f', 1, 'X/song.flac'),
      t('b', 'f', 1, 'x/Song.flac'),
    ]);
    expect(both.resolve('/x/Song.flac')?.id, 'b');
    expect(both.resolve('/X/SONG.flac')?.id, 'a');
  });

  test('nothing matches: null, and an unresolvable entry never matches', () {
    expect(r.resolve('/Nope/none.flac'), isNull);
    expect(r.resolve('/'), isNull);
    expect(
      r.resolveEntry(
        const PlaylistEntry(
          path: '',
          resolvable: false,
          line: 'http://x/x.flac',
        ),
      ),
      isNull,
    );
  });

  test('names are whole: a name that only ends the same is not a match', () {
    expect(r.resolve('/Light/01 Dawn.flac', folder: 'music'), isNull);
    expect(
      r.resolve('/x/ght/First Light/01 Dawn.flac', folder: 'music'),
      isNull,
    );
    final one = TrackResolver([t('z', 'f', 1, 'Big Album/01.flac')]);
    expect(one.resolve('/Album/01.flac'), isNull);
  });

  test(
    'bare file names from a playlist outside the folders stay unresolved',
    () {
      final albums = TrackResolver([
        t('1', 'music', 1, 'Aurora Lane/First Light/01 Intro.mp3'),
        t('2', 'music', 1, 'Other Band/Second/01 Intro.mp3'),
      ]);
      // A playlist read from outside the held folders: its bare lines resolve
      // against "/", and must not land on some album's 01 Intro.mp3.
      expect(albums.resolve('/01 Intro.mp3'), isNull);
      expect(albums.resolve('/02 Song.mp3'), isNull);
    },
  );
}
