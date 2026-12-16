// SPDX-License-Identifier: MPL-2.0

// The smart lists against a seeded library database and stats database,
// through the same objects the app wires (DriftPlaylistLibrary over
// DriftLibraryView), and the On-The-Go note into the stats database.

import 'dart:io';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neupod/data/db/drift_track_stats_store.dart';
import 'package:neupod/data/db/library_database.dart';
import 'package:neupod/data/db/stats_database.dart';
import 'package:neupod/data/library_view/drift_library_view.dart';
import 'package:neupod/data/playlists/drift_playlist_library.dart';
import 'package:neupod/data/playlists/file_playlist_store.dart';
import 'package:neupod/domain/library/track.dart' show UnreadableReason;
import 'package:neupod/domain/playlists/playlist.dart';
import 'package:neupod/domain/playlists/playlist_ports.dart';
import 'package:neupod/domain/playlists/playlists.dart';

import '../library_view/seed.dart';

class NoDialogs implements PlaylistFileDialogs {
  @override
  Future<PickedPlaylistFile?> pickFile({required int maxBytes}) async => null;

  @override
  Future<bool> exportFile(String name, Uint8List bytes) async => false;
}

void main() {
  late LibraryDatabase db;
  late StatsDatabase stats;
  late DriftLibraryView view;
  late DriftPlaylistLibrary lib;
  late Directory dir;
  late Playlists p;
  late int music, phone;

  Future<int> track(
    int source,
    String relPath, {
    required String title,
    required int mtime,
    int size = 1000,
    int? reason,
  }) async {
    final id = await addTrack(
      db,
      sourceId: source,
      relPath: relPath,
      title: title,
      artist: 'Aurora Lane',
      reason: reason,
    );
    await (db.update(db.tracks)..where((t) => t.id.equals(id))).write(
      TracksCompanion(mtime: Value(mtime), size: Value(size)),
    );
    return id;
  }

  Future<void> stat(
    String path, {
    int size = 1000,
    int rating = 0,
    int plays = 0,
    int last = 0,
    int stamp = 0,
  }) => stats
      .into(stats.trackStats)
      .insert(
        TrackStatsCompanion.insert(
          path: path,
          size: size,
          rating: Value(rating),
          plays: Value(plays),
          lastPlayed: Value(last),
          stamp: Value(stamp),
        ),
      );

  setUp(() async {
    db = LibraryDatabase(NativeDatabase.memory());
    stats = StatsDatabase(NativeDatabase.memory());
    view = DriftLibraryView(db);
    lib = DriftPlaylistLibrary(
      library: db,
      stats: stats,
      view: () async => view,
    );
    dir = Directory.systemTemp.createTempSync('neupod_pl_drift_');
    p = Playlists(
      store: FilePlaylistStore(() async => dir.path),
      library: lib,
      dialogs: NoDialogs(),
    );
    music = await addSource(db, name: 'Music');
    phone = await addSource(db, name: 'Phone');
    await track(music, 'B/2 Beta.flac', title: 'Beta', mtime: 3000);
    await track(music, 'A/1 Alpha.flac', title: 'Alpha', mtime: 3000);
    await track(
      music,
      'C/3 Gamma.flac',
      title: 'Gamma',
      mtime: 5000,
      size: 333,
    );
    await track(music, 'D/4 Delta.flac', title: 'Delta', mtime: 0);
    await track(
      music,
      'E/5 Broken.flac',
      title: 'Broken',
      mtime: 9000,
      reason: UnreadableReason.damaged.code,
    );
    await track(phone, 'A/1 Alpha.flac', title: 'Alpha (phone)', mtime: 1000);
  });

  tearDown(() async {
    await view.dispose();
    await db.close();
    await stats.close();
    dir.deleteSync(recursive: true);
  });

  test('tracks come in walk order, with their folder and key', () async {
    final t = await lib.tracks();
    expect(t.map((x) => x.relPath), [
      'A/1 Alpha.flac',
      'B/2 Beta.flac',
      'C/3 Gamma.flac',
      'D/4 Delta.flac',
      'E/5 Broken.flac',
      'A/1 Alpha.flac',
    ]);
    expect(t.first.folder, 'src-Music');
    expect(t.last.folder, 'src-Phone');
    expect(t[2].path, '/C/3 Gamma.flac');
    expect(t[2].size, 333);
  });

  test(
    'Recently added: newest first, ties in walk order, no time left out',
    () async {
      final got = await p.open(const PlaylistRef(PlaylistKind.recentlyAdded));
      expect(got.items.map((i) => i.title), [
        'Broken',
        'Gamma',
        'Alpha',
        'Beta',
        'Alpha (phone)',
      ]);
      expect(got.items.first.state, PlaylistEntryState.cantPlay);
      expect(got.items.first.song!.unplayableReason, isNotNull);
    },
  );

  test('Most played and Top rated from the stats database', () async {
    await stat('/B/2 Beta.flac', plays: 3, last: 7, stamp: 7);
    await stat(
      '/C/3 Gamma.flac',
      size: 333,
      plays: 3,
      last: 9,
      stamp: 9,
      rating: 4,
    );
    await stat('/A/1 Alpha.flac', plays: 1, last: 2, stamp: 10, rating: 5);
    await stat('/Gone/x.flac', plays: 9, last: 1, stamp: 1);
    await stat('/D/4 Delta.flac', rating: 3, stamp: 4);

    final most = await p.open(const PlaylistRef(PlaylistKind.mostPlayed));
    expect(most.items.map((i) => i.title), ['x', 'Gamma', 'Beta', 'Alpha']);
    expect(most.items.map((i) => i.plays), [9, 3, 3, 1]);
    expect(most.items.first.state, PlaylistEntryState.missing);
    // The same path in two folders: the first folder's track.
    expect(most.items.last.song!.title, 'Alpha');

    final top = await p.open(const PlaylistRef(PlaylistKind.topRated));
    expect(top.items.map((i) => i.title), ['Alpha', 'Gamma']);
    expect(top.items.map((i) => i.stars), [5, 4]);

    // The device's counts (do_catalog): Recently added is the track count up
    // to 50 (Delta, with no time, is counted though not listed), Most played
    // every played row (the one gone included), Unplayed the tracks less
    // the played rows.
    final cat = await p.catalog();
    expect(cat.map((c) => c.count).take(5), [0, 6, 4, 2, 2]);
  });

  test('Unplayed: title order, played and unplayable left out', () async {
    await stat('/B/2 Beta.flac', plays: 1, last: 1, stamp: 1);
    final got = await p.open(const PlaylistRef(PlaylistKind.unplayed));
    // Beta is played and Broken cannot play. The two Alphas share a key
    // ('/A/1 Alpha.flac', 1000 bytes), unplayed.
    expect(got.items.map((i) => i.title), [
      'Alpha',
      'Alpha (phone)',
      'Delta',
      'Gamma',
    ]);
  });

  test('adding to On-The-Go notes the song in the stats database', () async {
    final songs = await view.songs();
    final gamma = songs.firstWhere((s) => s.title == 'Gamma');
    final r = await p.addToOnTheGo([gamma]);
    expect(r.status, PlaylistStatus.ok);
    final row = await DriftTrackStatsStore(
      db,
      stats,
    ).statsAt('/C/3 Gamma.flac', 333);
    expect(row.stamp, greaterThan(0));
    expect(row.plays, 0);
    final otg = await p.open(PlaylistRef.onTheGo);
    expect(otg.items.single.song!.id, gamma.id);
  });

  test('a playlist entry finds its song in the folder it names', () async {
    final songs = await view.songs();
    final phoneAlpha = songs.firstWhere((s) => s.title == 'Alpha (phone)');
    await p.addToOnTheGo([phoneAlpha]);
    final otg = await p.open(PlaylistRef.onTheGo);
    expect(otg.items.single.song!.title, 'Alpha (phone)');
  });
}
