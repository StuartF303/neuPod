// SPDX-License-Identifier: MPL-2.0

// On a device: the playlists' files and neupod_storage's playlist calls.
//
// - The kept playlists live in a playlists/ folder of the backed-up data
//   folder, beside stats.sqlite: on iOS not excluded from backup (read from
//   the file system), on Android under filesDir/stats, which the backup rules
//   include (test/app/backup_rules_test.dart checks the rules).
// - A playlist file is read as `pickFile` reads a picked one, through the
//   debug seam `debugReadFile` (the system picker and save dialog cannot be
//   driven here): the bytes up to the limit, whether it was cut, and on iOS
//   the held folder it is in, and its path there.
// - The round trip: On-The-Go saved as a named playlist, exported, and
//   imported back through the plugin's read of a picked file. The system's
//   save dialog cannot be driven, so the export's bytes are written where
//   the owner would have put them, beside the library, and read back with
//   `debugReadFile`.

import 'dart:convert';
import 'dart:io';

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:neupod/data/playlists/file_playlist_store.dart';
import 'package:neupod/data/playlists/storage_playlist_dialogs.dart';
import 'package:neupod/domain/library_view/library_view.dart';
import 'package:neupod/domain/playlists/playlist.dart';
import 'package:neupod/domain/playlists/playlist_file.dart';
import 'package:neupod/domain/playlists/playlist_ports.dart';
import 'package:neupod/domain/playlists/playlists.dart';
import 'package:neupod_storage/neupod_storage.dart';

/// Two songs in one library folder, [folder].
class _Library implements PlaylistLibrary {
  _Library(this.folder);

  final String folder;

  static const _rel = ['Album/01 Harbour.flac', 'Album/02 Lights.flac'];

  @override
  Future<List<LibraryTrack>> tracks() async => [
    for (final (i, r) in _rel.indexed)
      LibraryTrack(
        id: 's$i',
        folder: folder,
        folderOrder: 1,
        relPath: r,
        size: 100 + i,
        mtime: 1000 + i,
        title: 'Song $i',
        artist: 'Artist',
        durationMs: 61000,
      ),
  ];

  @override
  Future<List<Song>> songs() async => [
    for (final (i, r) in _rel.indexed)
      Song(
        id: 's$i',
        title: 'Song $i',
        artist: 'Artist',
        album: 'Album',
        albumId: 'a',
        uri: 'file:///$r',
      ),
  ];

  @override
  Future<List<TrackStat>> stats() async => const [];

  @override
  Future<void> note(String path, int size) async {}
}

/// The export goes to [saveTo] (where the owner would choose in the save
/// dialog); the pick reads [pick] through the plugin, as a picked file is.
class _Dialogs implements PlaylistFileDialogs {
  _Dialogs(this.storage, this.saveTo);

  final NeupodStorage storage;
  final String saveTo;
  String? pick;

  @override
  Future<bool> exportFile(String name, Uint8List bytes) async {
    File('$saveTo/$name').writeAsBytesSync(bytes);
    pick = Uri.file('$saveTo/$name').toString();
    return true;
  }

  @override
  Future<PickedPlaylistFile?> pickFile({required int maxBytes}) async =>
      StoragePlaylistDialogs.pickedOf(
        await storage.debugReadFile(pick!, maxBytes: maxBytes),
      );
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  // As app_launch_test.dart: on iOS CI, wait for accessibility to come on
  // before the first test.
  setUpAll(() async {
    if (!Platform.isIOS) return;
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (!binding.platformDispatcher.semanticsEnabled &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  });

  testWidgets('kept playlists are in the backed-up data folder', (
    tester,
  ) async {
    final storage = NeupodStorage();
    final stats = await storage.backedUpDataPath();
    final folder = '$stats/playlists';
    await tester.runAsync(() async {
      final store = FilePlaylistStore(() async => folder);
      // A playlist of its own, deleted again, so the check leaves any the
      // app keeps as they were.
      final id = await store.newId();
      await store.writeNamed(
        id,
        encodeKeptPlaylist(
          const PlaylistDocument(
            name: 'backup check',
            entries: [PlaylistEntry(path: '/A/b.flac')],
          ),
        ),
      );
      expect(File('$folder/named/$id.m3u8').existsSync(), isTrue);
      final back = decodeKeptPlaylist((await store.readNamed(id))!);
      expect(back.name, 'backup check');
      expect(back.entries.single.path, '/A/b.flac');
      if (Platform.isIOS) {
        expect(await storage.isExcludedFromBackup(folder), isFalse);
        expect(
          await storage.isExcludedFromBackup('$folder/named/$id.m3u8'),
          isFalse,
        );
      } else {
        expect(folder, endsWith('/files/stats/playlists'));
      }
      expect(await store.deleteNamed(id), isTrue);
    });
  });

  testWidgets('a playlist file is read up to the limit, and placed', (
    tester,
  ) async {
    final storage = NeupodStorage();
    const text = '#EXTM3U\n#EXTINF:1,A - B\nAlbum/01.flac\n';
    await tester.runAsync(() async {
      final dir = await Directory.systemTemp.createTemp('neupod_pl_it_');
      String? rootId;
      try {
        final sub = Directory('${dir.path}/Playlists')..createSync();
        final file = File('${sub.path}/Night drive.m3u8')
          ..writeAsBytesSync(utf8.encode(text));
        if (Platform.isIOS) {
          rootId = (await storage.debugAddRoot(dir.path)).id;
        }
        final uri = Uri.file(file.path).toString();

        final whole = await storage.debugReadFile(uri, maxBytes: 1 << 18);
        expect(whole.name, 'Night drive.m3u8');
        expect(utf8.decode(whole.bytes), text);
        expect(whole.cut, isFalse);
        if (Platform.isIOS) {
          expect(whole.rootId, rootId);
          expect(whole.relPath, 'Playlists/Night drive.m3u8');
        } else {
          // A file:// path in the app's cache is in no held tree.
          expect(whole.rootId, isNull);
        }

        final cut = await storage.debugReadFile(uri, maxBytes: 7);
        expect(utf8.decode(cut.bytes), '#EXTM3U');
        expect(cut.cut, isTrue);
      } finally {
        if (rootId != null) await storage.removeRoot(rootId);
        await dir.delete(recursive: true);
      }
    });
  });

  testWidgets('On-The-Go saved as a playlist, exported and imported back', (
    tester,
  ) async {
    final storage = NeupodStorage();
    await tester.runAsync(() async {
      final dir = await Directory.systemTemp.createTemp('neupod_pl_rt_');
      String? rootId;
      try {
        final kept = Directory('${dir.path}/kept')..createSync();
        final music = Directory('${dir.path}/music')..createSync();
        final lists = Directory('${music.path}/Playlists')..createSync();
        if (Platform.isIOS) {
          rootId = (await storage.debugAddRoot(music.path)).id;
        }
        final library = _Library(rootId ?? 'phone');
        final dialogs = _Dialogs(storage, lists.path);
        final p = Playlists(
          store: FilePlaylistStore(() async => kept.path),
          library: library,
          dialogs: dialogs,
        );
        final songs = await library.songs();

        expect((await p.addToOnTheGo(songs)).added, 2);
        final saved = await p.saveOnTheGoAs('Trip');
        expect(saved.status, PlaylistStatus.ok);
        expect(await p.exportPlaylist(saved.ref!), PlaylistStatus.ok);
        final text = File('${lists.path}/Trip.m3u8').readAsStringSync();
        expect(text, contains('Album/01 Harbour.flac'));
        expect(text, contains('Album/02 Lights.flac'));

        final back = (await p.importPlaylist())!;
        expect(back.status, PlaylistStatus.ok);
        expect(back.entries, 2);
        expect(back.unresolved, 0);
        expect(back.cut, isFalse);
        expect(back.name, 'Trip 2'); // "Trip" is taken
        final opened = await p.open(back.ref!);
        expect([for (final i in opened.items) i.song?.id], ['s0', 's1']);
        expect(
          [for (final i in opened.items) i.state],
          [PlaylistEntryState.ok, PlaylistEntryState.ok],
        );
        await p.dispose();
      } finally {
        if (rootId != null) await storage.removeRoot(rootId);
        await dir.delete(recursive: true);
      }
    });
  });
}
