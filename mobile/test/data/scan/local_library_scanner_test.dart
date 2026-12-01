// SPDX-License-Identifier: MPL-2.0

import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_test/flutter_test.dart';
import 'package:neupod/data/db/drift_library_repository.dart';
import 'package:neupod/data/db/drift_track_stats_store.dart';
import 'package:neupod/data/db/library_database.dart';
import 'package:neupod/data/db/stats_database.dart';
import 'package:neupod/data/playback/drift_track_sizes.dart';
import 'package:neupod/data/scan/local_library_scanner.dart';
import 'package:neupod/domain/library/library_folder.dart';
import 'package:neupod/domain/library/play_stats.dart';
import 'package:neupod/domain/library/track.dart';
import 'package:neupod_storage/neupod_storage.dart';
// ignore: implementation_imports
import 'package:neupod_storage/src/messages.g.dart';

import '../../fakes/fake_folder_access.dart';
import '../../fixtures/tagged_audio.dart';

/// Serves a real directory on the host as a storage root: entries carry
/// `file://` URIs, so the scanner reads them through the same
/// `FileReaderHandle` path as on iOS.
class DirApi extends NeupodStorageApi {
  DirApi(this.roots);

  final Map<String, Directory> roots;
  final Map<String, List<StorageEntry>> _walks = {};
  int _n = 0;

  /// Paths under this prefix are left out and the walk reported incomplete,
  /// as when a subfolder cannot be listed or a drive goes away.
  String? unreadablePrefix;

  /// Entries per page; null serves the whole walk as one page.
  int? pageSize;

  /// Relative paths reported as iCloud files not downloaded (besides any
  /// path with "cloud" in it), with size 0, as the iOS walk reports them.
  final away = <String>{};

  /// The platform loses the root mid-walk (a grant revoked, a drive pulled):
  /// after this many pages the next one fails, as `root-unavailable`.
  int? loseRootAfterPages;

  /// The error code of that failure; `timeout` stands for a page that took
  /// too long (`walkPageTimeout`).
  String loseRootCode = 'root-unavailable';
  final Map<String, int> _served = {};

  @override
  Future<String> startWalk(String rootId) async {
    final dir = roots[rootId];
    if (dir == null) throw Exception('root-unavailable');
    final entries = <StorageEntry>[];
    for (final f in dir.listSync(recursive: true).whereType<File>()) {
      final rel = f.path.substring(dir.path.length + 1);
      if (unreadablePrefix != null && rel.startsWith(unreadablePrefix!)) {
        continue;
      }
      final isAway = rel.contains('cloud') || away.contains(rel);
      entries.add(
        StorageEntry(
          relPath: rel,
          uri: f.uri.toString(),
          size: isAway ? 0 : f.lengthSync(),
          modifiedMs: f.lastModifiedSync().millisecondsSinceEpoch,
          state: isAway ? EntryState.notDownloaded : EntryState.local,
        ),
      );
    }
    entries.sort((a, b) => a.relPath.compareTo(b.relPath));
    final id = 'w${_n++}';
    _walks[id] = entries;
    return id;
  }

  @override
  Future<WalkBatch> nextWalkBatch(String walkId, int maxEntries) async {
    final served = _served[walkId] ?? 0;
    if (loseRootAfterPages != null && served >= loseRootAfterPages!) {
      _walks.remove(walkId);
      throw PlatformException(code: loseRootCode);
    }
    _served[walkId] = served + 1;
    final rest = _walks[walkId]!;
    final n = pageSize == null || pageSize! > rest.length
        ? rest.length
        : pageSize!;
    final page = rest.sublist(0, n);
    rest.removeRange(0, n);
    final done = rest.isEmpty;
    if (done) _walks.remove(walkId);
    return WalkBatch(
      entries: page,
      done: done,
      complete: done && unreadablePrefix == null,
    );
  }

  @override
  Future<void> cancelWalk(String walkId) async => _walks.remove(walkId);
}

/// Counts handles opened, and can make opens fail.
class CountingStorage extends NeupodStorage {
  CountingStorage(DirApi api) : super(api: api);
  final opened = <String>[];
  final handles = <ReaderHandle>[];
  bool failOpens = false;

  @override
  Future<ReaderHandle> openHandle(StorageEntry entry) async {
    opened.add(entry.relPath.split('/').last);
    if (failOpens) throw StorageException('open-failed');
    final h = await super.openHandle(entry);
    handles.add(h);
    return h;
  }
}

LibraryFolder folder(String id, {bool available = true}) => LibraryFolder(
  id: id,
  name: id,
  kind: FolderKind.pickedFolder,
  available: available,
);

/// A reader whose reads fail with [error].
class FailingReader implements StorageReader {
  FailingReader(this.error);

  final Object error;
  bool closed = false;

  @override
  int get length => 1 << 20;

  @override
  Uint8List readAt(int offset, int count) => throw error;

  @override
  void close() => closed = true;
}

/// Readers that lose access part-way, as `open-failed` (transient). Top
/// level so the scanner can send it to its isolate.
StorageReader accessLostOpener(ReaderHandle h) {
  h.discard();
  return FailingReader(StorageException('open-failed', 'provider went away'));
}

/// Readers whose provider can never serve the file (`unsupported`).
StorageReader unsupportedOpener(ReaderHandle h) {
  h.discard();
  return FailingReader(StorageException('unsupported'));
}

Future<R> failingIsolate<R>(R Function() computation) =>
    Future.error(IsolateSpawnException('no isolate'));

void main() {
  late Directory tmp;
  late LibraryDatabase db;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('neupod_scan');
    db = LibraryDatabase(NativeDatabase.memory());
  });
  tearDown(() async {
    await db.close();
    tmp.deleteSync(recursive: true);
  });

  File put(String rel, List<int> bytes) => File('${tmp.path}/music/$rel')
    ..createSync(recursive: true)
    ..writeAsBytesSync(bytes);

  Uint8List flac(List<String> comments) =>
      flacWithComments(fixture('flac16_44k_st.flac'), comments);

  Future<List<Track>> tracks() => DriftLibraryRepository(db).watchSongs().first;

  Future<List<(String, String)>> songs() async => [
    for (final t in await tracks()) (t.displayTitle, t.artistAndAlbum),
  ];

  (DirApi, CountingStorage, LocalLibraryScanner) setUpScanner({
    FakeFolderAccess? access,
    IsolateRunner? runIsolate,
    int version = scanVersion,
    DirApi? api,
    ReaderOpener? openReader,
    Future<void> Function(List<TrackMove>)? onMoves,
  }) {
    api ??= DirApi({'m': Directory('${tmp.path}/music')});
    final storage = CountingStorage(api);
    final scanner = LocalLibraryScanner(
      folders: access ?? FakeFolderAccess([folder('m')]),
      storage: storage,
      db: db,
      runIsolate: runIsolate,
      version: version,
      openReader: openReader,
      onMoves: onMoves,
    );
    return (api, storage, scanner);
  }

  test(
    'scans tags, sorts by the firmware rule, skips what is not audio',
    () async {
      put('B/b.flac', flac(['TITLE=The Zebra', 'ARTIST=Band', 'ALBUM=One']));
      put('A/a.mp3', [
        ...id3v2([textFrame('TIT2', 'Apple'), textFrame('TPE1', 'Artist')]),
        ...fixture('mp3_44k_st.mp3'),
      ]);
      put('A/Éclair.flac', fixture('flac16_48k_mono.flac')); // untagged
      put('A/Folder.jpg', [1, 2, 3]);
      put('notes.txt', [1]);
      put('A/10 Track.m4a', [0, 0, 0]); // read, and damaged: listed by name
      put('A/clip.mp4', [0, 0, 0]); // the firmware accepts .mp4 too

      final (_, storage, scanner) = setUpScanner();
      final progress = await scanner.scan().toList();
      expect(progress.last.done, isTrue);
      expect(progress.last.filesFound, 5);
      expect(progress.last.filesRead, 5);

      // Digits first, then letters with accents folded and "The " skipped.
      expect(await songs(), [
        ('10 Track.m4a', ''),
        ('Apple', 'Artist'),
        ('clip.mp4', ''),
        ('Éclair.flac', ''),
        ('The Zebra', 'Band · One'),
      ]);
      expect(
        storage.opened,
        unorderedEquals([
          'a.mp3',
          'b.flac',
          'Éclair.flac',
          '10 Track.m4a',
          'clip.mp4',
        ]),
      );
    },
  );

  // The firmware keeps what its parser read when the parse fails part-way
  // (`index_file` takes the tags whatever the parse returned): the
  // vectors in test/fixtures/tag_keys show it lists these by their tags.
  test('a file whose parse fails part-way keeps the tags read, with its '
      'reason', () async {
    List<int> vector(String name) =>
        File('test/fixtures/tag_keys/$name').readAsBytesSync();
    put('truncated.flac', vector('truncated.flac'));
    put('no_frames.mp3', vector('no_frames.mp3'));
    final (_, _, scanner) = setUpScanner();
    await scanner.scan().toList();
    final rows = {
      for (final r in await db.select(db.tracks).get()) r.relPath: r,
    };
    final flac = rows['truncated.flac']!;
    expect(flac.title, 'Cut Short');
    expect(flac.artist, 'Kept');
    expect(flac.albumArtist, 'Kept Too');
    expect(flac.trackNo, 4);
    expect(flac.year, 1990);
    expect(flac.genre, 'Blues');
    expect(flac.reasonCode, UnreadableReason.damaged.code);
    final mp3 = rows['no_frames.mp3']!;
    expect(mp3.title, 'Tag Only');
    expect(mp3.albumArtist, 'Host');
    expect(mp3.reasonCode, UnreadableReason.damaged.code);
  });

  test('title sort tags decide the order (owner decision 11)', () async {
    put('a.flac', flac(['TITLE=Aardvark', 'TITLESORT=Zzz']));
    put('b.mp3', [
      ...id3v2([textFrame('TIT2', 'Zulu'), textFrame('TSOT', 'Aaa')]),
      ...fixture('mp3_44k_st.mp3'),
    ]);
    put('c.flac', flac(['TITLE=Middle']));
    final (_, _, scanner) = setUpScanner();
    await scanner.scan().drain<void>();
    final t = await tracks();
    expect(t.map((x) => x.title), ['Zulu', 'Middle', 'Aardvark']);
    final row = await (db.select(
      db.tracks,
    )..where((r) => r.relPath.equals('a.flac'))).getSingle();
    expect(row.titleSort, 'Zzz');
  });

  test(
    'the key uses the firmware truncations; the title is kept whole',
    () async {
      final long = 'B${'x' * 70}'; // past the 63-byte title buffer
      put('1.flac', flac(['TITLE=${long}1']));
      put('2.flac', flac(['TITLE=${long}0']));
      final (_, _, scanner) = setUpScanner();
      await scanner.scan().drain<void>();
      // Both cut to the same 63 bytes, so the same key: the tails the firmware
      // never sees do not order them (ties go by id).
      final rows = await db.select(db.tracks).get();
      expect(rows[0].titleSortKey, rows[1].titleSortKey);
      expect(
        (await tracks()).map((x) => x.title),
        unorderedEquals(['${long}1', '${long}0']),
      );
    },
  );

  test(
    'a rescan reads only new or changed files and drops removed ones',
    () async {
      put('a.flac', flac(['TITLE=A']));
      final gone = put('b.flac', flac(['TITLE=B']));
      final (_, storage, scanner) = setUpScanner();
      await scanner.scan().drain<void>();
      final idA = (await tracks()).first.id;

      storage.opened.clear();
      gone.deleteSync();
      put('c.flac', flac(['TITLE=C']));
      final last = (await scanner.scan().toList()).last;

      expect(storage.opened, ['c.flac']); // a.flac unchanged: not opened
      expect(last.filesRead, 1);
      final t = await tracks();
      expect(t.map((x) => x.title), ['A', 'C']);
      expect(t.first.id, idA); // the row (and its id) survives
    },
  );

  // Ratings and play counts (decision 0011) live in their own database,
  // keyed by the device's path and size, not by the tracks row: no scan ever
  // deletes them, and a scan that sees a file moved or retagged carries them
  // to its new key (owner decision 20).
  group('ratings and play counts', () {
    late StatsDatabase statsDb;
    late DriftTrackStatsStore stats;
    setUp(() {
      statsDb = StatsDatabase(NativeDatabase.memory());
      stats = DriftTrackStatsStore(db, statsDb);
    });
    tearDown(() => statsDb.close());

    (DirApi, CountingStorage, LocalLibraryScanner) scannerWithStats({
      FakeFolderAccess? access,
      int version = scanVersion,
      DirApi? api,
    }) => setUpScanner(
      access: access,
      version: version,
      api: api,
      onMoves: stats.carry,
    );

    Future<String> idOf(String title) async =>
        (await tracks()).firstWhere((t) => t.title == title).id.toString();

    Future<PlayStats> of(String title) async =>
        stats.watch(await idOf(title)).first;

    test('survive a rescan, a re-read of the file, a new scan version and '
        'a folder removed and added back', () async {
      put('Album/a.flac', flac(['TITLE=A']));
      put('Album/b.flac', flac(['TITLE=B']));
      final access = FakeFolderAccess([folder('m')]);
      final (_, storage, scanner) = scannerWithStats(
        access: access,
        version: 1,
      );
      await scanner.scan().drain<void>();
      await stats.rate(await idOf('A'), 5);
      await stats.countPlay(await idOf('A'));
      await stats.countPlay(await idOf('B'));
      final a = await of('A');
      final b = await of('B');
      expect(a, const PlayStats(stars: 5, plays: 1, lastPlayed: 2, stamp: 2));
      expect(b, const PlayStats(plays: 1, lastPlayed: 3, stamp: 3));

      // Nothing changed: nothing read.
      await scanner.scan().drain<void>();
      expect(await of('A'), a);

      // Same size, newer mtime: the file is read again and its row
      // rewritten.
      final file = File('${tmp.path}/music/Album/a.flac');
      file.setLastModifiedSync(DateTime(2030));
      storage.opened.clear();
      await scanner.scan().drain<void>();
      expect(storage.opened, ['a.flac']);
      expect(await of('A'), a);

      // Every file read again by a new scanner version.
      final (_, _, newer) = scannerWithStats(access: access, version: 2);
      await newer.scan().drain<void>();
      expect(await of('A'), a);
      expect(await of('B'), b);

      // The folder removed: its tracks go, their numbers stay.
      access.held.clear();
      await newer.scan().drain<void>();
      expect(await tracks(), isEmpty);
      expect(await stats.statsAt('/Album/a.flac', file.lengthSync()), a);

      // Added back: the new rows find them again.
      access.held.add(folder('m'));
      await newer.scan().drain<void>();
      expect(await of('A'), a);
      expect(await of('B'), b);
    });

    test('a moved file carries its numbers to its new path', () async {
      put('Album/a.flac', flac(['TITLE=A']));
      put('Album/b.flac', flac(['TITLE=B']));
      final (_, _, scanner) = scannerWithStats();
      await scanner.scan().drain<void>();
      await stats.rate(await idOf('A'), 3);
      await stats.countPlay(await idOf('A'));
      final a = await of('A');

      final size = File('${tmp.path}/music/Album/a.flac').lengthSync();
      File('${tmp.path}/music/Album/a.flac').renameSync(
        '${(Directory('${tmp.path}/music/Moved')..createSync()).path}/a.flac',
      );
      await scanner.scan().drain<void>();
      expect(await of('A'), a);
      expect(await stats.statsAt('/Moved/a.flac', size), a);
      expect(await stats.statsAt('/Album/a.flac', size), PlayStats.none);
      expect(await of('B'), PlayStats.none);
    });

    test('a retag that changes the size carries them too: the fingerprint '
        'has no tag bytes', () async {
      put('Album/a.flac', flac(['TITLE=A']));
      final (_, _, scanner) = scannerWithStats();
      await scanner.scan().drain<void>();
      await stats.rate(await idOf('A'), 4);
      final a = await of('A');
      final before = File('${tmp.path}/music/Album/a.flac').lengthSync();

      put('Album/a.flac', flac(['TITLE=A', 'ARTIST=Retagged', 'GENRE=Jazz']));
      final after = File('${tmp.path}/music/Album/a.flac').lengthSync();
      expect(after, isNot(before));
      await scanner.scan().drain<void>();
      expect(await of('A'), a);
      expect(await stats.statsAt('/Album/a.flac', after), a);
      expect(await stats.statsAt('/Album/a.flac', before), PlayStats.none);
    });

    test('a move to another library folder carries them', () async {
      put('Album/a.flac', flac(['TITLE=A']));
      final other = Directory('${tmp.path}/other')..createSync();
      final api = DirApi({'m': Directory('${tmp.path}/music'), 'o': other});
      final access = FakeFolderAccess([folder('m'), folder('o')]);
      final (_, _, scanner) = scannerWithStats(access: access, api: api);
      await scanner.scan().drain<void>();
      await stats.rate(await idOf('A'), 2);

      File('${tmp.path}/music/Album/a.flac').renameSync('${other.path}/a.flac');
      await scanner.scan().drain<void>();
      expect((await of('A')).stars, 2);
    });

    test('no carry when the old key is still in the library: the key is '
        'shared across folders', () async {
      final bytes = flac(['TITLE=A']);
      put('x.flac', bytes);
      final other = Directory('${tmp.path}/other')..createSync();
      File('${other.path}/x.flac').writeAsBytesSync(bytes); // same path, size
      final api = DirApi({'m': Directory('${tmp.path}/music'), 'o': other});
      final access = FakeFolderAccess([folder('m'), folder('o')]);
      final (_, _, scanner) = scannerWithStats(access: access, api: api);
      await scanner.scan().drain<void>();
      await stats.rateAt('/x.flac', bytes.length, 4);

      // One copy moves; the other still has '/x.flac' and that size.
      File('${tmp.path}/music/x.flac').renameSync(
        '${(Directory('${tmp.path}/music/Moved')..createSync()).path}/x.flac',
      );
      await scanner.scan().drain<void>();
      expect((await stats.statsAt('/x.flac', bytes.length)).stars, 4);
      expect(
        await stats.statsAt('/Moved/x.flac', bytes.length),
        PlayStats.none,
      );
    });

    test('copies of the same audio are not a move, and numbers already at '
        'the new key are kept', () async {
      final bytes = flac(['TITLE=A']);
      put('Album/a.flac', bytes);
      final (_, _, scanner) = scannerWithStats();
      await scanner.scan().drain<void>();
      await stats.rate(await idOf('A'), 5);

      // Gone, and two new copies: which one is it? Neither gets them.
      File('${tmp.path}/music/Album/a.flac').deleteSync();
      put('X/a.flac', bytes);
      put('Y/a.flac', bytes);
      await scanner.scan().drain<void>();
      expect(await stats.statsAt('/X/a.flac', bytes.length), PlayStats.none);
      expect(await stats.statsAt('/Y/a.flac', bytes.length), PlayStats.none);
      expect((await stats.statsAt('/Album/a.flac', bytes.length)).stars, 5);

      // A carry never overwrites numbers already at the new key.
      await stats.rateAt('/Z/a.flac', bytes.length, 1);
      await stats.carry([
        TrackMove('/Album/a.flac', bytes.length, '/Z/a.flac', bytes.length),
      ]);
      expect((await stats.statsAt('/Z/a.flac', bytes.length)).stars, 1);
      expect((await stats.statsAt('/Album/a.flac', bytes.length)).stars, 5);
    });
  });

  test('an incomplete walk deletes nothing it did not see', () async {
    put('keep/a.flac', flac(['TITLE=A']));
    put('b.flac', flac(['TITLE=B']));
    final (api, _, scanner) = setUpScanner();
    await scanner.scan().drain<void>();
    expect(await songs(), hasLength(2));

    api.unreadablePrefix = 'keep/'; // that folder cannot be listed this time
    await scanner.scan().drain<void>();
    expect((await tracks()).map((t) => t.title), ['A', 'B']);

    api.unreadablePrefix = null; // listed again, and the file really is gone
    File('${tmp.path}/music/keep/a.flac').deleteSync();
    await scanner.scan().drain<void>();
    expect((await tracks()).map((t) => t.title), ['B']);
  });

  group('a complete scan (resume trusts a song not found only after one)', () {
    Future<Map<String, int?>> marks() async => {
      for (final s in await db.select(db.sources).get())
        s.uriOrBookmark: s.lastCompleteScan,
    };

    test('a folder listed in full is marked, and its first such scan says '
        'so once', () async {
      put('a.flac', flac(['TITLE=A']));
      final (_, _, scanner) = setUpScanner();
      final first = (await scanner.scan().toList()).last;
      expect(first.done, isTrue);
      expect(first.firstComplete, isTrue);
      expect((await marks())['m'], isNotNull);
      final again = (await scanner.scan().toList()).last;
      expect(again.firstComplete, isFalse, reason: 'not the first any more');
    });

    test('a walk cut short does not mark the folder', () async {
      put('keep/a.flac', flac(['TITLE=A']));
      put('b.flac', flac(['TITLE=B']));
      final (api, _, scanner) = setUpScanner();
      api.unreadablePrefix = 'keep/';
      final last = (await scanner.scan().toList()).last;
      expect(last.done, isTrue);
      expect(last.error, isNull);
      expect(last.firstComplete, isFalse);
      expect((await marks())['m'], isNull);
    });

    test('a folder away keeps its name: the row is only inserted while it '
        'is away, never renamed to a fallback', () async {
      put('a.flac', flac(['TITLE=A']));
      LibraryFolder named(String name, {bool available = true}) =>
          LibraryFolder(
            id: 'm',
            name: name,
            kind: FolderKind.pickedFolder,
            available: available,
          );
      final access = FakeFolderAccess([named('A')]);
      final (_, _, scanner) = setUpScanner(access: access);
      await scanner.scan().drain<void>();
      Future<String> name() async =>
          (await db.select(db.sources).getSingle()).displayName;
      expect(await name(), 'A');

      access.held
        ..clear()
        ..add(named('Music/A', available: false)); // Android's fallback
      await scanner.scan().drain<void>();
      expect(await name(), 'A');

      access.held
        ..clear()
        ..add(named('A2'));
      await scanner.scan().drain<void>();
      expect(await name(), 'A2', reason: 'renamed when it is walked');
    });

    test(
      'an unavailable folder gets its row, unmarked: its songs are not '
      'known yet, while a song missing under the marked folder is gone',
      () async {
        put('a.flac', flac(['TITLE=A']));
        put('b.flac', flac(['TITLE=B']));
        final access = FakeFolderAccess([
          folder('m'),
          folder('away', available: false),
        ]);
        final (_, _, scanner) = setUpScanner(access: access);
        final last = (await scanner.scan().toList()).last;
        expect(last.firstComplete, isTrue, reason: 'm was listed in full');
        final m = await marks();
        expect(m.keys, unorderedEquals(['m', 'away']));
        expect(m['m'], isNotNull);
        expect(m['away'], isNull);

        // b.flac is deleted and m listed again: b is gone from m.
        final bUri = (await db.select(db.tracks).get())
            .firstWhere((t) => t.title == 'B')
            .uri;
        File('${tmp.path}/music/b.flac').deleteSync();
        await scanner.scan().drain<void>();
        final lookup = await DriftTrackSizes(db)
            .byUris([bUri, 'x:///away/c.flac']);
        expect(lookup.files, isEmpty);
        expect(lookup.everySourceComplete, isFalse);
        expect(goneIfMissing(lookup, bUri), isTrue, reason: 'under m, listed');
        expect(
          goneIfMissing(lookup, 'x:///away/c.flac'),
          isFalse,
          reason: 'not under a folder listed in full',
        );
      },
    );

    test('a folder found away is marked so (resume, decision 0017), and '
        'unmarked as soon as a walk of it reaches it; access lost mid-walk '
        'marks it too, a page that took too long does not', () async {
      put('a.flac', flac(['TITLE=A']));
      put('b.flac', flac(['TITLE=B']));
      Future<Map<String, int?>> away() async => {
        for (final s in await db.select(db.sources).get())
          s.uriOrBookmark: s.awaySince,
      };
      final access = FakeFolderAccess([
        folder('m'),
        folder('away', available: false),
      ]);
      final (api, _, scanner) = setUpScanner(access: access);
      await scanner.scan().drain<void>();
      final marks = await away();
      expect(marks['m'], isNull, reason: 'walked to its end');
      expect(marks['away'], isNotNull, reason: 'reported unavailable');
      final since = marks['away'];

      await scanner.scan().drain<void>();
      expect((await away())['away'], since, reason: 'kept from the first');

      api
        ..pageSize = 1
        ..loseRootAfterPages = 1;
      await scanner.scan().drain<void>();
      expect((await away())['m'], isNotNull, reason: 'lost mid-walk');

      api.loseRootAfterPages = null;
      await scanner.scan().drain<void>();
      expect((await away())['m'], isNull, reason: 'walked again');

      // A page timing out (a slow provider) is not the folder being away.
      api
        ..loseRootAfterPages = 1
        ..loseRootCode = 'timeout';
      await scanner.scan().drain<void>();
      expect((await away())['m'], isNull, reason: 'a timeout is not away');

      // A walk killed after its first page leaves no stale mark: the mark
      // goes when the walk reaches the folder, not at its end.
      access.held
        ..clear()
        ..add(folder('m', available: false));
      await scanner.scan().drain<void>();
      expect((await away())['m'], isNotNull);
      access.held
        ..clear()
        ..add(folder('m'));
      api
        ..loseRootAfterPages = null
        ..pageSize = 1;
      final sub = scanner.scan().listen(null);
      final firstPage = Completer<void>();
      sub.onData((_) {
        if (!firstPage.isCompleted) firstPage.complete();
      });
      await firstPage.future;
      await sub.cancel(); // the app killed mid-walk
      expect((await away())['m'], isNull);
    });
  });

  test('a transient failure is retried on the next scan', () async {
    put('a.flac', flac(['TITLE=A']));
    final (_, storage, scanner) = setUpScanner();
    storage.failOpens = true;
    await scanner.scan().drain<void>();
    expect(
      (await tracks()).single.unreadableReason,
      UnreadableReason.cannotOpen,
    );

    storage
      ..failOpens = false
      ..opened.clear();
    await scanner.scan().drain<void>(); // same size and mtime, but retried
    expect(storage.opened, ['a.flac']);
    final t = (await tracks()).single;
    expect((t.title, t.unreadableReason), ('A', null));
  });

  test(
    'a lasting failure is not retried while the file is unchanged',
    () async {
      put('bad.flac', Uint8List.fromList(List.filled(100, 7)));
      final (_, storage, scanner) = setUpScanner();
      await scanner.scan().drain<void>();
      storage.opened.clear();
      await scanner.scan().drain<void>();
      expect(storage.opened, isEmpty);
    },
  );

  test(
    'if the isolate cannot start, the handles are closed and the files retried',
    () async {
      put('a.flac', flac(['TITLE=A']));
      final (_, storage, scanner) = setUpScanner(runIsolate: failingIsolate);
      await scanner.scan().drain<void>();
      expect(storage.handles, hasLength(1));
      expect(storage.handles.single.isUsed, isTrue); // discarded
      expect(
        (await tracks()).single.unreadableReason,
        UnreadableReason.cannotRead,
      );
    },
  );

  test('a new scan version reads each file again, once', () async {
    put('a.flac', flac(['TITLE=A']));
    final (_, old, oldScanner) = setUpScanner(version: 1);
    await oldScanner.scan().drain<void>();
    expect(old.opened, ['a.flac']);

    final (_, storage, scanner) = setUpScanner(version: 2);
    await scanner.scan().drain<void>();
    expect(storage.opened, ['a.flac']);
    await scanner.scan().drain<void>();
    expect(storage.opened, ['a.flac']); // not again
  });

  test(
    'an unavailable folder or a partial walk does not make every scan re-read',
    () async {
      put('a.flac', flac(['TITLE=A']));
      put('skip/b.flac', flac(['TITLE=B']));
      final api = DirApi({'m': Directory('${tmp.path}/music')});
      final access = FakeFolderAccess([
        folder('m'),
        folder('gone', available: false),
      ]);
      final (_, old, oldScanner) = setUpScanner(
        access: access,
        version: 1,
        api: api,
      );
      await oldScanner.scan().drain<void>();
      expect(old.opened, unorderedEquals(['a.flac', 'b.flac']));

      api.unreadablePrefix = 'skip/'; // and a subfolder unreadable this time
      final (_, storage, scanner) = setUpScanner(
        access: access,
        version: 2,
        api: api,
      );
      await scanner.scan().drain<void>();
      await scanner.scan().drain<void>();
      expect(storage.opened, ['a.flac']); // once, in spite of both
    },
  );

  test('a transient failure keeps the stored tags', () async {
    put('a.flac', flac(['TITLE=Kept', 'ARTIST=Band']));
    final (_, ok, okScanner) = setUpScanner(version: 1);
    await okScanner.scan().drain<void>();
    expect(ok.opened, ['a.flac']);

    final (_, storage, scanner) = setUpScanner(version: 2);
    storage.failOpens = true;
    await scanner.scan().drain<void>();
    final t = (await tracks()).single;
    expect((t.title, t.artist), ('Kept', 'Band'));
    expect(t.unreadableReason, UnreadableReason.cannotOpen);
  });

  test(
    'a removed folder removes its tracks; an unavailable one keeps them',
    () async {
      put('a.flac', fixture('flac16_44k_st.flac'));
      final access = FakeFolderAccess([folder('m')]);
      final (_, _, scanner) = setUpScanner(access: access);
      await scanner.scan().drain<void>();
      expect(await songs(), hasLength(1));

      access.held
        ..clear()
        ..add(folder('m', available: false));
      await scanner.scan().drain<void>();
      expect(await songs(), hasLength(1));

      access.held.clear();
      await scanner.scan().drain<void>();
      expect(await songs(), isEmpty);
    },
  );

  test(
    'damaged and not-downloaded files are listed with a reason code',
    () async {
      put('bad.flac', Uint8List.fromList(List.filled(100, 7)));
      put('cut.flac', fixture('flac16_44k_st.flac').sublist(0, 20));
      put('icloud/x.mp3', [
        1,
        2,
        3,
      ]); // DirApi marks "cloud" paths not downloaded
      final (_, storage, scanner) = setUpScanner();
      await scanner.scan().drain<void>();

      final reasons = {
        for (final t in await tracks()) t.displayTitle: t.unreadableReason,
      };
      expect(reasons, {
        'bad.flac': UnreadableReason.wrongFormat,
        'cut.flac': UnreadableReason.damaged,
        'x.mp3': UnreadableReason.notDownloaded,
      });
      expect(storage.opened, unorderedEquals(['bad.flac', 'cut.flac']));
      final codes = await db
          .customSelect('SELECT reason_code FROM tracks')
          .get();
      expect(
        codes.map((r) => r.read<int>('reason_code')),
        unorderedEquals([4, 5, 1]),
      );
    },
  );

  group('iCloud files not downloaded (owner decision 7)', () {
    test('a new one is listed by name, greyed, and never opened', () async {
      put('Album/a.flac', flac(['TITLE=Here', 'ARTIST=X', 'ALBUM=Album']));
      put('Album/b.flac', flac(['TITLE=Away', 'ARTIST=X', 'ALBUM=Album']));
      final (api, storage, scanner) = setUpScanner();
      api.away.add('Album/b.flac');
      final last = await scanner.scan().last;
      expect(last.done, isTrue);
      expect(storage.opened, ['a.flac']);
      final byTitle = {
        for (final t in await tracks()) t.displayTitle: t.unreadableReason,
      };
      // Untagged until it is on the phone: the file name, as the device
      // lists a file it could not read (owner decision 15).
      expect(byTitle, {'Here': null, 'b.flac': UnreadableReason.notDownloaded});
    });

    test('while it stays away, a rescan does not touch it', () async {
      put('b.flac', flac(['TITLE=Away']));
      final (api, storage, scanner) = setUpScanner();
      api.away.add('b.flac');
      await scanner.scan().drain<void>();
      final again = await scanner.scan().last;
      expect(again.filesFound, 1);
      expect(again.filesRead, 0);
      expect(storage.opened, isEmpty);
    });

    test('once downloaded, the next scan reads its tags', () async {
      put('b.flac', flac(['TITLE=Away', 'ARTIST=X', 'ALBUM=Y']));
      final (api, storage, scanner) = setUpScanner();
      api.away.add('b.flac');
      await scanner.scan().drain<void>();
      api.away.clear(); // iOS downloaded it after the user asked
      final last = await scanner.scan().last;
      expect(last.filesRead, 1);
      expect(storage.opened, ['b.flac']);
      final t = (await tracks()).single;
      expect((t.displayTitle, t.unreadableReason), ('Away', null));
      expect(t.durationMs, greaterThan(0));
    });

    test('one read before and then evicted keeps its tags, size and '
        'fingerprint, greyed', () async {
      put('b.flac', flac(['TITLE=Song', 'ARTIST=X', 'ALBUM=Y']));
      final moves = <TrackMove>[];
      final (api, storage, scanner) = setUpScanner(
        onMoves: (m) async => moves.addAll(m),
      );
      await scanner.scan().drain<void>();
      final before = (await db.select(db.tracks).get()).single;
      expect(before.audioFingerprint, isNotNull);

      api.away.add('b.flac'); // iOS freed the space: only metadata is left
      await scanner.scan().drain<void>();
      final away = (await db.select(db.tracks).get()).single;
      expect(away.title, 'Song');
      expect(away.size, before.size); // its ratings key still finds it
      expect(away.audioFingerprint, before.audioFingerprint);
      expect(away.reasonCode, UnreadableReason.notDownloaded.code);
      expect(moves, isEmpty, reason: 'eviction is not a move');
      expect(storage.opened, ['b.flac']); // read once, before it went

      api.away.clear();
      await scanner.scan().drain<void>();
      final back = (await db.select(db.tracks).get()).single;
      expect((back.title, back.reasonCode), ('Song', null));
      expect(storage.opened, ['b.flac', 'b.flac']);
      expect(moves, isEmpty);
    });

    test('a cover file evicted later is cleared, even after an incomplete '
        'walk', () async {
      put('Album/a.flac', fixture('flac16_44k_st.flac'));
      put('Album/cover.jpg', [0xff, 0xd8, 0xff]);
      put('Other/b.flac', fixture('flac16_44k_st.flac'));
      final (api, _, scanner) = setUpScanner();
      await scanner.scan().drain<void>();
      Future<String?> coverOfA() async => (await db.select(db.tracks).get())
          .firstWhere((t) => t.relPath == 'Album/a.flac')
          .folderArtUri;
      expect(await coverOfA(), endsWith('/Album/cover.jpg'));

      api.away.add('Album/cover.jpg');
      api.unreadablePrefix = 'Other/'; // the walk is incomplete
      await scanner.scan().drain<void>();
      expect(await coverOfA(), isNull);
    });

    test('a cover file not downloaded is not used', () async {
      put('Album/a.flac', fixture('flac16_44k_st.flac'));
      put('Album/cover.jpg', [0xff, 0xd8, 0xff]);
      final (api, _, scanner) = setUpScanner();
      api.away.add('Album/cover.jpg');
      await scanner.scan().drain<void>();
      expect((await db.select(db.tracks).get()).single.folderArtUri, isNull);
    });
  });

  test('scans never change the music: bytes, modes, mtimes, folders', () async {
    put('a.flac', flac(['TITLE=A']));
    put('sub/b.mp3', fixture('mp3_44k_st.mp3'));
    put('sub/bad.flac', [1, 2, 3]);
    final root = Directory('${tmp.path}/music');
    Map<String, (String?, int, DateTime)> snapshot() => {
      for (final e in root.listSync(recursive: true))
        e.path: (
          e is File ? e.readAsBytesSync().join(',') : null,
          e.statSync().mode,
          e.statSync().modified,
        ),
    };
    final before = snapshot();
    final rootBefore = root.statSync();
    final (_, _, first) = setUpScanner(version: 0);
    await first.scan().drain<void>();
    final (_, _, scanner) = setUpScanner();
    await scanner.scan().drain<void>(); // a full re-read (new version)
    await scanner.scan().drain<void>(); // and a rescan
    expect(snapshot(), before);
    expect(root.statSync().modified, rootBefore.modified);
    expect(root.statSync().mode, rootBefore.mode);
  });

  group('access that goes away and comes back', () {
    /// Rewrites [rel] with a new title and an older mtime, so a rescan sees
    /// it changed.
    void retag(String rel, String title) {
      put(rel, flac(['TITLE=$title'])).setLastModifiedSync(DateTime(2021));
    }

    test('an unavailable folder keeps its tracks; they are re-read when it is back', () async {
      put('a.flac', flac(['TITLE=A']));
      put('b.flac', flac(['TITLE=B']));
      final access = FakeFolderAccess([folder('m')]);
      final (_, storage, scanner) = setUpScanner(access: access);
      await scanner.scan().drain<void>();
      final idA = (await tracks()).first.id;

      access.held
        ..clear()
        ..add(folder('m', available: false));
      retag('a.flac', 'A2');
      File('${tmp.path}/music/b.flac').deleteSync();
      storage.opened.clear();
      await scanner.scan().drain<void>();
      expect(storage.opened, isEmpty);
      expect((await tracks()).map((t) => t.title), ['A', 'B']);

      access.held
        ..clear()
        ..add(folder('m'));
      await scanner.scan().drain<void>();
      expect(storage.opened, ['a.flac']);
      final t = await tracks();
      expect(t.map((x) => x.title), ['A2']); // b really is gone now
      expect(t.single.id, idA); // the same row, updated
    });

    test(
      'access lost mid-walk deletes nothing; files are re-read when it is back',
      () async {
        put('a.flac', flac(['TITLE=A']));
        put('b.flac', flac(['TITLE=B']));
        put('c.flac', flac(['TITLE=C']));
        final (api, storage, scanner) = setUpScanner();
        api.pageSize = 1; // pages: a, b, c
        await scanner.scan().drain<void>();

        retag('a.flac', 'A2'); // on the page served before access goes
        retag('b.flac', 'B2'); // on the page that never comes
        File('${tmp.path}/music/c.flac').deleteSync();
        api.loseRootAfterPages = 1;
        storage.opened.clear();
        final progress = await scanner.scan().toList();
        expect(progress.last.done, isTrue); // the scan itself finishes
        expect(storage.opened, ['a.flac']); // read from the first page
        // That read is stored; b keeps its old tags; c is not deleted.
        expect((await tracks()).map((t) => t.title), ['A2', 'B', 'C']);

        api.loseRootAfterPages = null;
        storage.opened.clear();
        await scanner.scan().drain<void>();
        expect(storage.opened, ['b.flac']);
        expect((await tracks()).map((t) => t.title), ['A2', 'B2']);
      },
    );

    test(
      'an unreadable subfolder keeps its tracks; re-read once it is readable',
      () async {
        put('sub/a.flac', flac(['TITLE=A']));
        put('b.flac', flac(['TITLE=B']));
        final (api, storage, scanner) = setUpScanner();
        await scanner.scan().drain<void>();

        api.unreadablePrefix = 'sub/';
        retag('sub/a.flac', 'A2');
        put('sub/c.flac', flac(['TITLE=C']));
        storage.opened.clear();
        await scanner.scan().drain<void>();
        expect(storage.opened, isEmpty);
        final kept = await tracks();
        expect(kept.map((t) => t.title), ['A', 'B']); // stored tags kept
        expect(kept.first.unreadableReason, isNull);

        api.unreadablePrefix = null;
        await scanner.scan().drain<void>();
        expect(storage.opened, unorderedEquals(['a.flac', 'c.flac']));
        expect((await tracks()).map((t) => t.title), ['A2', 'B', 'C']);
      },
    );
  });

  group('readWithReader', () {
    test('a StorageException while reading is transient; the reader is '
        'closed', () {
      final reader = FailingReader(StorageException('root-unavailable'));
      final (tags, reason) = readWithReader(() => reader, 'flac');
      expect(tags, isNull);
      expect(reason, UnreadableReason.cannotRead);
      expect(reason!.transient, isTrue);
      expect(reader.closed, isTrue);
    });

    test('a StorageException on open is transient', () {
      final (_, reason) = readWithReader(
        () => throw StorageException('open-failed'),
        'mp3',
      );
      expect(reason, UnreadableReason.cannotRead);
    });

    test('an I/O error is transient; anything else is damage', () {
      expect(
        readWithReader(
          () => FailingReader(const FileSystemException('read failed')),
          'flac',
        ).$2,
        UnreadableReason.cannotRead,
      );
      expect(
        readWithReader(() => FailingReader(StateError('odd')), 'flac').$2,
        UnreadableReason.damaged,
      );
    });

    test('StorageException codes: lasting, not downloaded, or transient', () {
      UnreadableReason read(String code) => readWithReader(
        () => FailingReader(StorageException(code)),
        'flac',
      ).$2!;
      expect(read('unsupported'), UnreadableReason.damaged);
      expect(read('unsupported').transient, isFalse);
      expect(read('not-downloaded'), UnreadableReason.notDownloaded);
      for (final code in [
        'open-failed',
        'detached',
        'root-unavailable',
        'busy',
        'channel-error',
        'some-new-code',
      ]) {
        expect(read(code), UnreadableReason.cannotRead, reason: code);
      }
      expect(
        storageReason(StorageException('open-failed'), opening: true),
        UnreadableReason.cannotOpen,
      );
      expect(
        storageReason(StorageException('unsupported'), opening: true),
        UnreadableReason.damaged,
      );
    });
  });

  group('a StorageException in the scan', () {
    test('a transient one keeps the stored tags and is retried', () async {
      put('a.flac', flac(['TITLE=Kept', 'ARTIST=Band']));
      final (_, _, first) = setUpScanner();
      await first.scan().drain<void>();

      // The file changes, but its reads now lose access part-way.
      put(
        'a.flac',
        flac(['TITLE=New', 'ARTIST=Band']),
      ).setLastModifiedSync(DateTime(2021));
      final (api, lost, failing) = setUpScanner(openReader: accessLostOpener);
      await failing.scan().drain<void>();
      expect(lost.opened, ['a.flac']);
      var t = (await tracks()).single;
      expect((t.title, t.artist), ('Kept', 'Band'));
      expect(t.unreadableReason, UnreadableReason.cannotRead);

      // Retried on the next scan, and read this time.
      final (_, storage, scanner) = setUpScanner(api: api);
      await scanner.scan().drain<void>();
      expect(storage.opened, ['a.flac']);
      t = (await tracks()).single;
      expect((t.title, t.unreadableReason), ('New', null));
    });

    test('a lasting one is stored and not retried', () async {
      put('a.flac', flac(['TITLE=A']));
      final (api, _, failing) = setUpScanner(openReader: unsupportedOpener);
      await failing.scan().drain<void>();
      expect(
        (await tracks()).single.unreadableReason,
        UnreadableReason.damaged,
      );
      final (_, storage, scanner) = setUpScanner(api: api);
      await scanner.scan().drain<void>();
      expect(storage.opened, isEmpty);
    });
  });

  test('extensionOf', () {
    expect(extensionOf('a/b.FLAC'), 'flac');
    expect(extensionOf('a.b/c'), '');
    expect(extensionOf('.hidden'), '');
  });

  test('songs are ordered by the BLOB key in SQL, ties by id', () async {
    final src = await db
        .into(db.sources)
        .insert(
          SourcesCompanion.insert(
            kind: 'local_folder',
            uriOrBookmark: 's',
            displayName: 's',
          ),
        );
    Future<void> add(String rel, String title, List<int> key) => db
        .into(db.tracks)
        .insert(
          TracksCompanion.insert(
            sourceId: src,
            relPath: rel,
            uri: rel,
            size: 0,
            mtime: 0,
            codec: 'flac',
            title: title,
            titleSort: '',
            titleSortKey: Uint8List.fromList(key),
            scanVersion: scanVersion,
            artist: '',
            album: '',
            trackNo: 0,
            durationMs: 0,
            sampleRate: 0,
            bitDepth: 0,
          ),
        );
    await add('1', 'long', [0xC1, 0xC0]);
    await add('2', 'short', [0xC1]); // a prefix sorts first, as memcmp
    await add('3', 'high', [0xFF]);
    await add('4', 'tie', [0xC1]);
    final titles = (await tracks()).map((t) => t.title);
    expect(titles, ['short', 'tie', 'long', 'high']);
  });

  group('art', () {
    List<int> art(String name) =>
        File('test/fixtures/art/$name').readAsBytesSync();

    Future<Map<String, TrackRow>> rows() async => {
      for (final t in await db.select(db.tracks).get()) t.relPath: t,
    };

    test('records where the embedded picture is and each folder\'s cover '
        'file, by the firmware\'s names and ranks', () async {
      put('A/a.flac', art('front_jpeg.flac'));
      put('A/Folder.jpg', art('folder_blue.jpg'));
      put('A/cover.jpg', art('cover.jpg')); // rank 1 beats folder.jpg
      put('B/b.flac', art('png_only.flac'));
      put('B/FRONT.JPG', art('cover.jpg'));
      put('B/cover.png', art('cover.jpg')); // not a cover file name
      put('C/c.mp3', art('apic_v23_front.mp3'));
      put('C/albumart.jpg', art('cover.jpg')); // nor this
      put('d.flac', art('no_picture.flac'));

      final (_, storage, scanner) = setUpScanner();
      final last = (await scanner.scan().toList()).last;
      expect(last.filesFound, 4, reason: 'cover files are not tracks');
      expect(storage.opened, isNot(contains('cover.jpg')));

      final r = await rows();
      expect(r['A/a.flac']!.artKind, 1);
      expect(r['A/a.flac']!.artOffset, 119);
      expect(r['A/a.flac']!.artLength, 1192);
      expect(r['A/a.flac']!.folderArtUri, endsWith('/music/A/cover.jpg'));
      expect(r['A/a.flac']!.folderArtSize, art('cover.jpg').length);
      expect(r['B/b.flac']!.artKind, 2); // a PNG: the device skips it
      expect(r['B/b.flac']!.folderArtUri, endsWith('/music/B/FRONT.JPG'));
      expect(r['C/c.mp3']!.artKind, 1);
      expect(r['C/c.mp3']!.artOffset, 34);
      expect(r['C/c.mp3']!.folderArtUri, isNull);
      expect(r['d.flac']!.artKind, 0);
      expect(r['d.flac']!.artOffset, isNull);
      expect(r['d.flac']!.folderArtUri, isNull);
    });

    test('a cover file added, changed or removed is noted on the next scan '
        'without reading the tracks again', () async {
      put('A/a.flac', art('no_picture.flac'));
      put('A/b.flac', art('no_picture.flac'));
      final (_, storage, scanner) = setUpScanner();
      await scanner.scan().toList();
      expect((await rows())['A/a.flac']!.folderArtUri, isNull);
      final opened = storage.opened.length;

      put('A/folder.jpg', art('folder_blue.jpg'));
      await scanner.scan().toList();
      var r = await rows();
      expect(r['A/a.flac']!.folderArtUri, endsWith('/A/folder.jpg'));
      expect(r['A/b.flac']!.folderArtUri, endsWith('/A/folder.jpg'));

      final f = put('A/folder.jpg', art('cover.jpg'));
      f.setLastModifiedSync(DateTime(2030));
      await scanner.scan().toList();
      r = await rows();
      expect(r['A/a.flac']!.folderArtSize, art('cover.jpg').length);
      expect(
        r['A/a.flac']!.folderArtMtime,
        DateTime(2030).millisecondsSinceEpoch,
      );

      f.deleteSync();
      await scanner.scan().toList();
      expect((await rows())['A/a.flac']!.folderArtUri, isNull);
      expect(storage.opened.length, opened, reason: 'no track read again');
    });

    test('an incomplete walk sets cover files but never clears them', () async {
      put('A/a.flac', art('no_picture.flac'));
      put('A/cover.jpg', art('cover.jpg'));
      put('B/b.flac', art('no_picture.flac'));
      final (api, _, scanner) = setUpScanner();
      await scanner.scan().toList();
      File('${tmp.path}/music/A/cover.jpg').deleteSync();
      put('B/cover.jpg', art('cover.jpg'));
      api.unreadablePrefix = 'X/'; // the walk is reported incomplete
      await scanner.scan().toList();
      final r = await rows();
      expect(r['A/a.flac']!.folderArtUri, endsWith('/A/cover.jpg'));
      expect(r['B/b.flac']!.folderArtUri, endsWith('/B/cover.jpg'));
    });

    test(
      'a row from scan version 3 (before art) is read again for its picture',
      () async {
        put('a.flac', art('front_jpeg.flac'));
        final (_, _, old) = setUpScanner(version: 3);
        await old.scan().toList();
        await db
            .update(db.tracks)
            .write(
              const TracksCompanion(
                artKind: Value(null),
                artOffset: Value(null),
                artLength: Value(null),
              ),
            );
        final (_, storage, scanner) = setUpScanner();
        await scanner.scan().toList();
        expect(storage.opened, ['a.flac']);
        expect((await rows())['a.flac']!.artKind, 1);
      },
    );
  });
}
