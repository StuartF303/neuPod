// SPDX-License-Identifier: MPL-2.0

// The smart lists, as `open_recent`, `open_plays`, `open_unplayed` and
// `do_catalog` build them.

import 'package:flutter_test/flutter_test.dart';
import 'package:neupod/domain/library_view/library_view.dart';
import 'package:neupod/domain/playlists/playlist.dart';
import 'package:neupod/domain/playlists/playlist_ports.dart';
import 'package:neupod/domain/playlists/smart_lists.dart';

LibraryTrack track(int id, {int mtime = 1, int size = 10, String? rel}) =>
    LibraryTrack(
      id: '$id',
      folder: 'f',
      folderOrder: 1,
      relPath: rel ?? 'A/$id.flac',
      size: size,
      mtime: mtime,
    );

Song song(int id, {String? reason}) => Song(
  id: '$id',
  title: 'Song $id',
  artist: 'Artist $id',
  album: 'Album',
  albumId: 'al',
  uri: 'file:///$id',
  unplayableReason: reason,
);

void main() {
  test(
    'Recently added: the 50 newest by modified time, ties in walk order',
    () {
      final tracks = [
        for (var i = 0; i < 60; i++) track(i, mtime: 1000 + i ~/ 2),
        track(99, mtime: 0), // no time: left out
      ];
      final songs = {for (var i = 0; i < 100; i++) '$i': song(i)};
      final got = recentlyAdded(tracks, songs);
      expect(got, hasLength(recentlyAddedCount));
      expect(got.map((i) => i.song!.id).take(4), ['58', '59', '56', '57']);
      expect(got.last.song!.id, '11'); // 10 and 11 share a time; 10 is out
      expect(got.any((i) => i.song!.id == '99'), isFalse);
    },
  );

  test('Recently added lists a song that cannot play, greyed', () {
    final got = recentlyAdded(
      [track(1, mtime: 5)],
      {'1': song(1, reason: 'Damaged file')},
    );
    expect(got.single.state, PlaylistEntryState.cantPlay);
    expect(got.single.song!.unplayableReason, 'Damaged file');
  });

  test('Most played: the 25 most played, then the more recently played', () {
    final stats = [
      for (var i = 0; i < 30; i++)
        TrackStat(
          path: '/A/$i.flac',
          size: 10,
          plays: 1 + i % 5,
          lastPlayed: i,
          stamp: i,
        ),
      const TrackStat(
        path: '/A/77.flac',
        size: 10,
        stars: 5,
        stamp: 99,
      ), // rated, unplayed
    ];
    final tracks = [for (var i = 0; i < 30; i++) track(i)];
    final songs = {for (var i = 0; i < 30; i++) '$i': song(i)};
    final got = mostPlayed(stats, TrackKeys(tracks), songs);
    expect(got, hasLength(mostPlayedCount));
    // 5 plays: 29, 24, 19, 14, 9, 4 (most recent first).
    expect(got.take(6).map((i) => i.song!.id), [
      '29',
      '24',
      '19',
      '14',
      '9',
      '4',
    ]);
    expect(got.first.plays, 5);
    expect(got.any((i) => i.song?.id == '77'), isFalse);
  });

  test('Most played lists a track the library no longer has, greyed', () {
    final got = mostPlayed(
      [
        const TrackStat(
          path: '/Gone/01 Song.flac',
          size: 3,
          plays: 4,
          lastPlayed: 1,
        ),
      ],
      TrackKeys([]),
      {},
    );
    expect(got.single.state, PlaylistEntryState.missing);
    expect(got.single.title, '01 Song');
    expect(got.single.folder, 'Gone');
    expect(got.single.plays, 4);
  });

  test('Top rated: four stars and up, more stars first, then the latest', () {
    final stats = [
      const TrackStat(path: '/A/1.flac', size: 10, stars: 4, stamp: 9),
      const TrackStat(path: '/A/2.flac', size: 10, stars: 5, stamp: 1),
      const TrackStat(path: '/A/3.flac', size: 10, stars: 3, stamp: 10),
      const TrackStat(path: '/A/4.flac', size: 10, stars: 4, stamp: 12),
    ];
    final tracks = [for (var i = 1; i <= 4; i++) track(i)];
    final songs = {for (var i = 1; i <= 4; i++) '$i': song(i)};
    final got = topRated(stats, TrackKeys(tracks), songs);
    expect(got.map((i) => i.song!.id), ['2', '4', '1']);
    expect(got.map((i) => i.stars), [5, 4, 4]);
  });

  test('Top rated stops at 128', () {
    final stats = [
      for (var i = 0; i < 200; i++)
        TrackStat(path: '/A/$i.flac', size: 10, stars: 4, stamp: i + 1),
    ];
    expect(topRated(stats, TrackKeys([]), {}), hasLength(smartListMax));
  });

  test('a stats key finds the track of that size, else the path', () {
    final keys = TrackKeys([
      track(1, rel: 'A/x.flac', size: 10),
      LibraryTrack(
        id: '2',
        folder: 'g',
        folderOrder: 2,
        relPath: 'A/x.flac',
        size: 20,
        mtime: 1,
      ),
    ]);
    expect(keys.find('/A/x.flac', 20)!.id, '2');
    expect(keys.find('/A/x.flac', 30)!.id, '1');
    expect(keys.find('/A/y.flac', 10), isNull);
  });

  test('Unplayed: title order, no counted play, playable only, first 128', () {
    final songs = [
      for (var i = 0; i < 300; i++)
        song(i, reason: i == 2 ? 'Damaged file' : null),
    ];
    final tracks = {for (var i = 0; i < 300; i++) '$i': track(i)};
    final stats = {
      ('/A/0.flac', 10): const TrackStat(path: '/A/0.flac', size: 10, plays: 1),
      // Rated but never played: still unplayed.
      ('/A/1.flac', 10): const TrackStat(
        path: '/A/1.flac',
        size: 10,
        stars: 5,
        stamp: 3,
      ),
    };
    final got = unplayed(songs, tracks, stats);
    expect(got, hasLength(smartListMax));
    expect(got.take(3).map((i) => i.song!.id), ['1', '3', '4']);
  });

  test("the counts at the right of the list of lists, as the device's", () {
    final s = smartSummaries(
      trackCount: 400,
      stats: [
        for (var i = 0; i < 30; i++) TrackStat(path: '/$i', size: 1, plays: 1),
        for (var i = 0; i < 3; i++) TrackStat(path: '/r$i', size: 1, stars: 4),
      ],
    );
    expect(s.map((x) => x.name), [
      'Recently added',
      'Most played',
      'Top rated',
      'Unplayed',
    ]);
    expect(s.map((x) => x.count), [50, 25, 3, 128]);
    expect(s.map((x) => x.countCapped), [false, true, false, true]);
    final small = smartSummaries(trackCount: 10, stats: []);
    expect(small.map((x) => x.count), [10, 0, 0, 10]);
    expect(small.map((x) => x.countCapped), [false, false, false, false]);
  });

  test('file name and folder of a path (stem_of, folder_of)', () {
    expect(stemOf('/Music/A/01 Song.flac'), '01 Song');
    expect(stemOf('/a/.hidden'), '.hidden');
    expect(stemOf('/a/archive.tar.bz2x'), 'archive.tar');
    expect(stemOf('/a/name.toolong'), 'name.toolong');
    expect(folderOf('/Music/A/01.flac'), 'A');
    expect(folderOf('/01.flac'), '');
  });
}
