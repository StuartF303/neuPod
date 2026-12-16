// SPDX-License-Identifier: MPL-2.0

// The kept playlists' files: atomic writes (a crash leaves the old file or
// the new one, never half), the device's rule for a temp file left by a
// crash, and ids.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:neupod/data/playlists/file_playlist_store.dart';
import 'package:neupod/domain/playlists/playlist.dart';
import 'package:neupod/domain/playlists/playlist_file.dart';

Uint8List kept(List<String> paths, {String name = 'N'}) => encodeKeptPlaylist(
  PlaylistDocument(
    name: name,
    entries: [for (final p in paths) PlaylistEntry(path: p)],
  ),
);

List<String> pathsOf(Uint8List? bytes) =>
    decodeKeptPlaylist(bytes!).entries.map((e) => e.path).toList();

class Crash implements Exception {}

void main() {
  late Directory dir;

  setUp(() => dir = Directory.systemTemp.createTempSync('neupod_pl_store_'));
  tearDown(() => dir.deleteSync(recursive: true));

  FilePlaylistStore store({Future<void> Function(String)? beforeRename}) =>
      FilePlaylistStore(() async => dir.path, beforeRename: beforeRename);

  test('nothing kept yet: no On-The-Go, no named playlists', () async {
    final s = store();
    expect(await s.readOnTheGo(), isNull);
    expect(await s.namedIds(), isEmpty);
    expect(await s.readNamed('abc'), isNull);
  });

  test('a crash before the rename leaves the old file whole', () async {
    await store().writeOnTheGo(kept(['/a.flac', '/b.flac']));
    final crashing = store(beforeRename: (_) async => throw Crash());
    await expectLater(
      crashing.writeOnTheGo(kept(['/c.flac'])),
      throwsA(isA<Crash>()),
    );
    // The next run (a new store) reads the old list.
    expect(pathsOf(await store().readOnTheGo()), ['/a.flac', '/b.flac']);
    // And the next write goes through and replaces it.
    await store().writeOnTheGo(kept(['/d.flac']));
    expect(pathsOf(await store().readOnTheGo()), ['/d.flac']);
    expect(File('${dir.path}/otg.m3u8.tmp').existsSync(), isFalse);
  });

  test('a temp file cut mid-write is never taken for the list', () async {
    await store().writeOnTheGo(kept(['/a.flac']));
    final whole = kept(['/x.flac', '/y.flac']);
    // A crash part way through writing the temp file.
    File('${dir.path}/otg.m3u8.tmp').writeAsBytesSync(whole.sublist(0, 20));
    expect(pathsOf(await store().readOnTheGo()), ['/a.flac']);
    // With no old file either: no list, not half of one.
    File('${dir.path}/otg.m3u8').deleteSync();
    expect(await store().readOnTheGo(), isNull);
  });

  test('a whole temp file with no file is the list (otg_read_path)', () async {
    Directory(dir.path).createSync(recursive: true);
    File('${dir.path}/otg.m3u8.tmp').writeAsBytesSync(kept(['/n.flac']));
    expect(pathsOf(await store().readOnTheGo()), ['/n.flac']);
  });

  test('named playlists: write, list, read, a crash, delete', () async {
    final s = store();
    final id = await s.newId();
    expect(id, matches(RegExp(r'^[a-z0-9]+$')));
    await s.writeNamed(id, kept(['/a.flac'], name: 'Mix'));
    final other = await s.newId();
    expect(other, isNot(id));
    expect(await s.namedIds(), [id]);
    expect(decodeKeptPlaylist((await s.readNamed(id))!).name, 'Mix');

    await expectLater(
      store(beforeRename: (_) async => throw Crash())
          .writeNamed(id, kept(['/b.flac'], name: 'Mix')),
      throwsA(isA<Crash>()),
    );
    expect(pathsOf(await store().readNamed(id)), ['/a.flac']);
    expect(await store().namedIds(), [id]);

    expect(await s.deleteNamed(id), isTrue);
    expect(await s.deleteNamed(id), isFalse);
    expect(await s.namedIds(), isEmpty);
    expect(Directory('${dir.path}/named').listSync(), isEmpty);
  });

  test('a named playlist only as a whole temp file is still listed', () async {
    final s = store();
    final id = await s.newId();
    Directory('${dir.path}/named').createSync(recursive: true);
    File('${dir.path}/named/$id.m3u8.tmp').writeAsBytesSync(kept(['/t.flac']));
    File('${dir.path}/named/zz.m3u8.tmp')
        .writeAsBytesSync(utf8.encode('#EXTM3U\n/half'));
    expect(await s.namedIds(), [id]);
    expect(pathsOf(await s.readNamed(id)), ['/t.flac']);
  });

  test('ids that are not this store\'s are refused, never a path', () async {
    final s = store();
    expect(await s.readNamed('../otg'), isNull);
    expect(await s.deleteNamed('../otg'), isFalse);
    await expectLater(s.writeNamed('a/b', kept([])), throwsArgumentError);
  });

  test(
    'writes from two stores over one folder never share a temp file',
    () async {
      final a = store();
      final b = store();
      await Future.wait([
        for (var i = 0; i < 20; i++)
          (i.isEven ? a : b).writeOnTheGo(kept(['/$i.flac'])),
      ]);
      expect(pathsOf(await store().readOnTheGo()), ['/19.flac']);
      expect(File('${dir.path}/otg.m3u8.tmp').existsSync(), isFalse);
    },
  );

  test('a file without its end line gives way to a whole temp file', () async {
    Directory(dir.path).createSync(recursive: true);
    final cut = kept(['/old.flac']);
    File('${dir.path}/otg.m3u8')
        .writeAsBytesSync(cut.sublist(0, cut.length - 6));
    // No whole temp file: the cut file's songs are still the list.
    expect(pathsOf(await store().readOnTheGo()), ['/old.flac']);
    File('${dir.path}/otg.m3u8.tmp').writeAsBytesSync(kept(['/new.flac']));
    expect(pathsOf(await store().readOnTheGo()), ['/new.flac']);
  });
}
