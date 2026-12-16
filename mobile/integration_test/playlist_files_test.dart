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

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:neupod/data/playlists/file_playlist_store.dart';
import 'package:neupod/domain/playlists/playlist.dart';
import 'package:neupod/domain/playlists/playlist_file.dart';
import 'package:neupod_storage/neupod_storage.dart';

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
}
