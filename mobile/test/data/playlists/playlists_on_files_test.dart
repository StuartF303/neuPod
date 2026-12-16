// SPDX-License-Identifier: MPL-2.0

// PlaylistActions over the real file store (in a temp folder), a library in
// memory and fake system dialogs: On-The-Go, named playlists, import and
// export, and that everything is kept across a restart.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:neupod/data/playlists/file_playlist_store.dart';
import 'package:neupod/domain/library_view/library_view.dart';
import 'package:neupod/domain/playlists/m3u.dart';
import 'package:neupod/domain/playlists/playlist.dart';
import 'package:neupod/domain/playlists/playlist_ports.dart';
import 'package:neupod/domain/playlists/playlists.dart';

class MemoryLibrary implements PlaylistLibrary {
  final tracksList = <LibraryTrack>[];
  final songsList = <Song>[];
  final statsList = <TrackStat>[];
  final notes = <String>[];

  void add(
    int id,
    String relPath, {
    String folder = 'music',
    int order = 1,
    String? reason,
  }) {
    tracksList.add(
      LibraryTrack(
        id: '$id',
        folder: folder,
        folderOrder: order,
        relPath: relPath,
        size: 100 + id,
        mtime: 1000 + id,
        title: 'T$id',
        artist: 'A$id',
        durationMs: 61500,
      ),
    );
    songsList.add(
      Song(
        id: '$id',
        title: 'T$id',
        artist: 'A$id',
        album: 'Al',
        albumId: 'al',
        uri: 'file:///$relPath',
        unplayableReason: reason,
      ),
    );
  }

  @override
  Future<List<LibraryTrack>> tracks() async => [...tracksList];

  @override
  Future<List<Song>> songs() async => [...songsList];

  @override
  Future<List<TrackStat>> stats() async => [...statsList];

  @override
  Future<void> note(String path, int size) async => notes.add('$path $size');
}

class FakeDialogs implements PlaylistFileDialogs {
  PickedPlaylistFile? toPick;
  bool save = true;
  String? exportedName;
  Uint8List? exported;
  int? askedMax;

  @override
  Future<PickedPlaylistFile?> pickFile({required int maxBytes}) async {
    askedMax = maxBytes;
    return toPick;
  }

  @override
  Future<bool> exportFile(String name, Uint8List bytes) async {
    exportedName = name;
    exported = bytes;
    return save;
  }
}

void main() {
  late Directory dir;
  late MemoryLibrary lib;
  late FakeDialogs dialogs;

  Playlists open() => Playlists(
    store: FilePlaylistStore(() async => dir.path),
    library: lib,
    dialogs: dialogs,
  );

  Song s(int id) => lib.songsList.firstWhere((x) => x.id == '$id');

  setUp(() {
    dir = Directory.systemTemp.createTempSync('neupod_playlists_');
    lib = MemoryLibrary();
    for (var i = 1; i <= 120; i++) {
      lib.add(i, 'Artist/Album/${i.toString().padLeft(3, '0')}.flac');
    }
    lib.add(200, 'Bad/x.flac', reason: 'Damaged file');
    dialogs = FakeDialogs();
  });

  tearDown(() => dir.deleteSync(recursive: true));

  group('On-The-Go', () {
    test('add, already in, remove, clear, and the list after each', () async {
      final p = open();
      final r = await p.addToOnTheGo([s(1), s(2)]);
      expect(r.status, PlaylistStatus.ok);
      expect(r.added, 2);
      final again = await p.addToOnTheGo([s(2)]);
      expect(again.status, PlaylistStatus.duplicate);
      var otg = await p.open(PlaylistRef.onTheGo);
      expect(otg.items.map((i) => i.song!.id), ['1', '2']);
      expect(otg.items.first.title, 'T1');
      expect(await p.removeFromOnTheGo(0), PlaylistStatus.ok);
      expect(await p.removeFromOnTheGo(5), PlaylistStatus.bad);
      otg = await p.open(PlaylistRef.onTheGo);
      expect(otg.items.map((i) => i.song!.id), ['2']);
      expect(await p.clearOnTheGo(), PlaylistStatus.ok);
      expect((await p.open(PlaylistRef.onTheGo)).items, isEmpty);
    });

    test('holds 100: an album past it adds up to the limit', () async {
      final p = open();
      final r = await p.addToOnTheGo([for (var i = 1; i <= 120; i++) s(i)]);
      expect(r.status, PlaylistStatus.ok);
      expect(r.added, onTheGoMax);
      expect(r.leftOut, 20);
      final full = await p.addToOnTheGo([s(120)]);
      expect(full.status, PlaylistStatus.full);
      expect((await p.open(PlaylistRef.onTheGo)).items, hasLength(onTheGoMax));
    });

    test(
      'is kept across a restart, in its file in the backed-up folder',
      () async {
        await open().addToOnTheGo([s(3), s(1)]);
        expect(File('${dir.path}/otg.m3u8').existsSync(), isTrue);
        final again = open(); // a new app run over the same folder
        final otg = await again.open(PlaylistRef.onTheGo);
        expect(otg.items.map((i) => i.song!.id), ['3', '1']);
        final cat = await again.catalog();
        expect(cat.first.name, 'On-The-Go');
        expect(cat.first.count, 2);
      },
    );

    test('every add notes the song, as the device does', () async {
      final p = open();
      await p.addToOnTheGo([s(1)]);
      await p.addToOnTheGo([s(1)]); // already in: still noted
      expect(lib.notes, [
        '/Artist/Album/001.flac 101',
        '/Artist/Album/001.flac 101',
      ]);
    });

    test('a song the library no longer has is "Can\'t add this"', () async {
      final p = open();
      const ghost = Song(
        id: '999',
        title: 'x',
        artist: '',
        album: '',
        albumId: '',
        uri: '',
      );
      expect((await p.addToOnTheGo([ghost])).status, PlaylistStatus.bad);
      expect(lib.notes, isEmpty);
    });

    test(
      'reorder, and save as a named playlist (On-The-Go keeps its songs)',
      () async {
        final p = open();
        await p.addToOnTheGo([s(1), s(2), s(3)]);
        expect(await p.moveInOnTheGo(2, 0), PlaylistStatus.ok);
        final saved = await p.saveOnTheGoAs('Road trip');
        expect(saved.status, PlaylistStatus.ok);
        final named = await p.open(saved.ref!);
        expect(named.name, 'Road trip');
        expect(named.items.map((i) => i.song!.id), ['3', '1', '2']);
        expect((await p.open(PlaylistRef.onTheGo)).items, hasLength(3));
      },
    );

    test('changes fire after each write', () async {
      final p = open();
      var fired = 0;
      final sub = p.changes.listen((_) => fired++);
      await p.addToOnTheGo([s(1)]);
      await p.addToOnTheGo([s(1)]); // nothing written
      await p.clearOnTheGo();
      await Future<void>.delayed(Duration.zero);
      expect(fired, 2);
      await sub.cancel();
    });

    test(
      'a song that cannot play is listed greyed; a folder gone, missing',
      () async {
        final p = open();
        await p.addToOnTheGo([s(200), s(4)]);
        lib.tracksList.removeWhere((t) => t.id == '4');
        lib.songsList.removeWhere((x) => x.id == '4');
        final items = (await p.open(PlaylistRef.onTheGo)).items;
        expect(items[0].state, PlaylistEntryState.cantPlay);
        expect(items[1].state, PlaylistEntryState.missing);
        expect(items[1].title, 'T4'); // from its #EXTINF line
        expect(items[1].folder, 'Album');
        expect((await p.open(PlaylistRef.onTheGo)).playableSongs, isEmpty);
      },
    );
  });

  group('On-The-Go rewrites', () {
    test(
      'a song the library no longer has survives a rewrite, greyed',
      () async {
        final p = open();
        await p.addToOnTheGo([s(1), s(2)]);
        lib.tracksList.removeWhere((t) => t.id == '2');
        lib.songsList.removeWhere((x) => x.id == '2');
        // Adds and removes rewrite the file; the missing song stays in it.
        await p.addToOnTheGo([s(3)]);
        await p.removeFromOnTheGo(0);
        final items = (await p.open(PlaylistRef.onTheGo)).items;
        expect(items.map((i) => i.state), [
          PlaylistEntryState.missing,
          PlaylistEntryState.ok,
        ]);
        expect(items.first.entry!.path, '/Artist/Album/002.flac');
        // Back in the library, it is the song again.
        lib.add(2, 'Artist/Album/002.flac');
        expect((await p.open(PlaylistRef.onTheGo)).items.first.song?.id, '2');
      },
    );

    test('a song whose path no playlist file can keep is refused', () async {
      lib.add(500, '${'n' * 255}.flac');
      final p = open();
      expect((await p.addToOnTheGo([s(500)])).status, PlaylistStatus.bad);
      expect(
        (await p.createPlaylist('X', songs: [s(500)])).status,
        PlaylistStatus.bad,
      );
      // As on the device, the add was still noted.
      expect(lib.notes, hasLength(1));
    });
  });

  group('named playlists', () {
    test('create, rename, add, reorder, remove, delete', () async {
      final p = open();
      final c = await p.createPlaylist('Mix', songs: [s(1), s(2)]);
      expect(c.status, PlaylistStatus.ok);
      final ref = c.ref!;
      expect(
        (await p.createPlaylist(' mix ')).status,
        PlaylistStatus.nameTaken,
      );
      expect((await p.createPlaylist('  ')).status, PlaylistStatus.emptyName);
      expect(
        await p.renamePlaylist(ref, 'MIX'),
        PlaylistStatus.ok,
      ); // its own name
      expect(await p.addToPlaylist(ref, [s(3), s(1)]), PlaylistStatus.ok);
      expect(await p.moveInPlaylist(ref, 3, 0), PlaylistStatus.ok);
      expect(await p.removeFromPlaylist(ref, 1), PlaylistStatus.ok);
      expect(await p.removeFromPlaylist(ref, 9), PlaylistStatus.bad);
      final got = await p.open(ref);
      expect(got.name, 'MIX');
      expect(got.items.map((i) => i.song!.id), ['1', '2', '3']);

      await p.createPlaylist('Another');
      expect(await p.renamePlaylist(ref, 'another'), PlaylistStatus.nameTaken);
      final names = (await p.catalog()).skip(5).map((x) => x.name);
      expect(names, ['Another', 'MIX']); // by name, any case

      expect(await p.deletePlaylist(ref), PlaylistStatus.ok);
      expect(await p.deletePlaylist(ref), PlaylistStatus.notFound);
      expect(await p.renamePlaylist(ref, 'x'), PlaylistStatus.notFound);
      expect((await p.catalog()).skip(5).map((x) => x.name), ['Another']);
    });

    test('kept across a restart, renamed without renaming its file', () async {
      final p = open();
      final ref = (await p.createPlaylist('Mix', songs: [s(5)])).ref!;
      await p.renamePlaylist(ref, 'Mix 2');
      final again = open();
      final got = await again.open(ref);
      expect(got.name, 'Mix 2');
      expect(got.items.single.song!.id, '5');
      expect(Directory('${dir.path}/named').listSync(), hasLength(1));
    });

    test('a smart list is not a named playlist', () async {
      final p = open();
      expect(
        await p.renamePlaylist(const PlaylistRef(PlaylistKind.topRated), 'x'),
        PlaylistStatus.notFound,
      );
      expect(
        await p.deletePlaylist(PlaylistRef.onTheGo),
        PlaylistStatus.notFound,
      );
    });
  });

  group('the list of lists', () {
    test(
      'the five smart lists in the device\'s order, then named ones',
      () async {
        lib.statsList.add(
          const TrackStat(
            path: '/Artist/Album/001.flac',
            size: 101,
            plays: 2,
            lastPlayed: 1,
            stamp: 1,
          ),
        );
        final p = open();
        await p.createPlaylist('Zed');
        final cat = await p.catalog();
        expect(cat.map((x) => x.name), [
          'On-The-Go',
          'Recently added',
          'Most played',
          'Top rated',
          'Unplayed',
          'Zed',
        ]);
        expect(cat.map((x) => x.count), [0, 50, 1, 0, 120, 0]);
      },
    );

    test('smart lists open through the same call', () async {
      lib.statsList.add(
        const TrackStat(
          path: '/Artist/Album/007.flac',
          size: 107,
          stars: 5,
          stamp: 2,
        ),
      );
      final p = open();
      final top = await p.open(const PlaylistRef(PlaylistKind.topRated));
      expect(top.items.single.song!.id, '7');
      expect(top.items.single.stars, 5);
      final recent = await p.open(
        const PlaylistRef(PlaylistKind.recentlyAdded),
      );
      expect(recent.items.first.song!.id, '200');
      final un = await p.open(const PlaylistRef(PlaylistKind.unplayed));
      expect(un.items, hasLength(smartListMax > 120 ? 120 : smartListMax));
    });
  });

  group('import', () {
    PickedPlaylistFile file(
      String name,
      String text, {
      String? folder,
      String? rel,
    }) => PickedPlaylistFile(
      name: name,
      bytes: Uint8List.fromList(latin1.encode(text)),
      folder: folder,
      relPath: rel,
    );

    test(
      'resolves exact paths in its own folder, tails elsewhere, keeps the rest',
      () async {
        lib.add(300, 'Other/Song.flac', folder: 'card', order: 2);
        dialogs.toPick = file(
          'Night drive.m3u8',
          '#EXTM3U\r\n'
              '#EXTINF:61,A1 - T1\r\n'
              '../Artist/Album/001.flac\r\n' // relative to Playlists/: exact
              '/Music/Other/Song.flac\r\n' // a card path: the tail finds it
              'C:\\Music\\Artist\\Album\\002.flac\r\n' // Windows, drive dropped
              'file:///Music/Artist/Album/003.flac\r\n'
              '/Music/Nowhere/gone.flac\r\n' // kept, missing
              'http://radio/stream\r\n', // kept, names no place
          folder: 'music',
          rel: 'Playlists/Night drive.m3u8',
        );
        final p = open();
        final r = (await p.importPlaylist())!;
        expect(dialogs.askedMax, playlistParseMaxBytes);
        expect(r.status, PlaylistStatus.ok);
        expect(r.name, 'Night drive');
        expect(r.entries, 6);
        expect(r.unresolved, 2);
        final got = await p.open(r.ref!);
        expect(got.items.map((i) => i.song?.id), [
          '1',
          '300',
          '2',
          '3',
          null,
          null,
        ]);
        expect(got.items.map((i) => i.state), [
          PlaylistEntryState.ok,
          PlaylistEntryState.ok,
          PlaylistEntryState.ok,
          PlaylistEntryState.ok,
          PlaylistEntryState.missing,
          PlaylistEntryState.unresolvable,
        ]);
        expect(got.items[4].title, 'gone');
        expect(got.items[5].title, 'http://radio/stream');

        // The unresolved entries stay: a folder added later finds them.
        lib.add(301, 'Nowhere/gone.flac', folder: 'late', order: 3);
        final later = await open().open(r.ref!);
        expect(later.items[4].song?.id, '301');
      },
    );

    test(
      'a file outside the folders: read from the top; names kept free',
      () async {
        await open().createPlaylist('Mix');
        dialogs.toPick = file('Mix.m3u', 'Artist/Album/010.flac\n');
        final r = (await open().importPlaylist())!;
        expect(r.name, 'Mix 2');
        expect((await open().open(r.ref!)).items.single.song!.id, '10');
      },
    );

    test('Latin-1 lines and a cut file', () async {
      lib.add(400, 'Café/Zürich.flac');
      dialogs.toPick = file('old.m3u', '/Caf\u00e9/Z\u00fcrich.flac\n');
      final r = (await open().importPlaylist())!;
      expect((await open().open(r.ref!)).items.single.song!.id, '400');
      expect(r.cut, isFalse);
    });

    test('not a playlist file, or cancelled', () async {
      dialogs.toPick = file('song.mp3', '/x.flac\n');
      expect((await open().importPlaylist())!.status, PlaylistStatus.bad);
      dialogs.toPick = null;
      expect(await open().importPlaylist(), isNull);
    });
  });

  group('export', () {
    test(
      'paths relative to the folder holding the songs, through the save dialog',
      () async {
        lib.add(300, 'Other/Song.flac', folder: 'card', order: 2);
        final p = open();
        final ref = (await p.createPlaylist(
          'Night/drive',
          songs: [s(1), s(300)],
        )).ref!;
        expect(await p.exportPlaylist(ref), PlaylistStatus.ok);
        expect(dialogs.exportedName, 'Night_drive.m3u8');
        final text = utf8.decode(dialogs.exported!);
        expect(
          text,
          '#EXTM3U\n#PLAYLIST:Night/drive\n'
          '#EXTINF:61,A1 - T1\nArtist/Album/001.flac\n'
          '#EXTINF:61,A300 - T300\nOther/Song.flac\n',
        );
        dialogs.save = false;
        expect(await p.exportPlaylist(ref), isNull);
      },
    );

    test('an export imported again gives the same songs', () async {
      final p = open();
      await p.addToOnTheGo([s(9), s(8), s(7)]);
      await p.exportPlaylist(PlaylistRef.onTheGo);
      expect(dialogs.exportedName, 'On-The-Go.m3u8');
      dialogs.toPick = PickedPlaylistFile(
        name: dialogs.exportedName!,
        bytes: dialogs.exported!,
      );
      final r = (await p.importPlaylist())!;
      expect(r.unresolved, 0);
      expect((await p.open(r.ref!)).items.map((i) => i.song!.id), [
        '9',
        '8',
        '7',
      ]);
    });

    test('a smart list exports its songs as they are now', () async {
      lib.statsList.add(
        const TrackStat(
          path: '/Artist/Album/002.flac',
          size: 102,
          stars: 4,
          stamp: 1,
        ),
      );
      final p = open();
      expect(
        await p.exportPlaylist(const PlaylistRef(PlaylistKind.topRated)),
        PlaylistStatus.ok,
      );
      expect(dialogs.exportedName, 'Top rated.m3u8');
      expect(
        utf8.decode(dialogs.exported!),
        contains('\nArtist/Album/002.flac\n'),
      );
    });
  });
}
