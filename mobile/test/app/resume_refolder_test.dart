// SPDX-License-Identifier: MPL-2.0

// Resume when the same music comes back under a new folder identity (spec,
// Playback: "reopening the app restores the queue, the track and the
// position"; decision 0017). A folder removed and added again, picked again
// after a phone restore, or an app container that moved, gives the folder
// a new id and its files new URIs. The saved queue and place come back when
// exactly one file fits where each song was; never by a guess between two;
// a folder genuinely gone is as before; and a song is trusted missing only
// after a complete scan (decision 0014, #193).
//
// Through the real library database, the app's resume resolver and the
// queue controller, over a fake engine.

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neupod/app/library_view_providers.dart';
import 'package:neupod/app/playback_providers.dart';
import 'package:neupod/app/providers.dart';
import 'package:neupod/data/db/library_database.dart';
import 'package:neupod/data/library_view/drift_library_view.dart';
import 'package:neupod/data/playback/settings_playback_store.dart';
import 'package:neupod/domain/playback/queue_controller.dart';
import 'package:neupod/domain/playback/queue_item.dart';

import '../data/library_view/seed.dart' show addTrack;
import '../fakes/engine_fake_player.dart';
import '../fakes/memory_resume_store.dart';
import '../fakes/memory_settings_store.dart';

const _paths = ['A/1.flac', 'A/2.flac', 'B/3.flac'];

void main() {
  late LibraryDatabase db;
  late ProviderContainer app;
  late MemoryResumeStore record;

  setUp(() {
    db = LibraryDatabase(NativeDatabase.memory());
    record = MemoryResumeStore();
    app = ProviderContainer.test(
      overrides: [
        libraryDatabaseProvider.overrideWithValue(db),
        libraryViewProvider.overrideWith((ref) async => DriftLibraryView(db)),
        queueMapperProvider.overrideWithValue(
          (songs, {int start = 0}) async => [
            for (final s in songs)
              if (s.playable) QueueItem(id: s.id, uri: s.uri, title: s.title),
          ],
        ),
      ],
    );
    addTearDown(db.close);
  });

  /// A folder as a scan leaves it: [id] from folder access, its [name], its
  /// files at [paths] under the URI [root], each 1000 bytes plus its index
  /// unless [sizes] says otherwise; listed in full unless [complete] is
  /// false.
  Future<int> folder(
    String id,
    String root, {
    String name = 'Music',
    List<String> paths = _paths,
    Map<String, int> sizes = const {},
    bool complete = true,
  }) async {
    final source = await db
        .into(db.sources)
        .insert(
          SourcesCompanion.insert(
            kind: 'local_folder',
            uriOrBookmark: id,
            displayName: name,
            lastCompleteScan: Value(complete ? 1 : null),
          ),
        );
    for (final p in paths) {
      final t = await addTrack(
        db,
        sourceId: source,
        relPath: p,
        title: 'Song $p',
        durationMs: 200000,
      );
      await (db.update(db.tracks)..where((r) => r.id.equals(t))).write(
        TracksCompanion(
          uri: Value('$root/$p'),
          size: Value(sizes[p] ?? 1000 + _paths.indexOf(p)),
        ),
      );
    }
    return source;
  }

  Future<void> removeFolder(String id) =>
      (db.delete(db.sources)..where((s) => s.uriOrBookmark.equals(id))).go();

  /// A launch of the app: a fresh engine and controller over [record].
  (QueueController, EngineFakePlayer) launch() {
    final engine = EngineFakePlayer();
    final files = app.read(trackFilesProvider);
    final c = QueueController(
      player: engine,
      settings: SettingsPlaybackStore(MemorySettingsStore()),
      resume: record,
      entropy: () => 7,
      nowMs: () => 0,
      resolve: (entries) => app.read(resumeResolverProvider)(entries),
      sizeOf: (item) => files.sizeOf(item.id),
      filesOf: (items) => files.filesOf([for (final i in items) i.id]),
    );
    addTearDown(c.dispose);
    return (c, engine);
  }

  /// Plays the library's songs from the second, and pauses it at 61 s.
  Future<void> listenAndLeave() async {
    final (c, engine) = launch();
    final view = await app.read(libraryViewProvider.future);
    final songs = (await view.songs())..sort((a, b) => a.uri.compareTo(b.uri));
    await c.play([for (final s in songs) QueueItem(id: s.id, uri: s.uri)], 1);
    await pumpEventQueue();
    engine.state = engine.state.copyWith(position: const Duration(seconds: 61));
    await engine.pause();
    await pumpEventQueue();
    expect(record.place!.position, const Duration(seconds: 61));
    expect(record.place!.uri, endsWith('A/2.flac'));
  }

  List<String> setQueues(EngineFakePlayer e) => [
    for (final call in e.calls)
      if (call.startsWith('setQueue')) call,
  ];

  test(
    'the record keeps where each file was: folder, name, path, size',
    () async {
      await folder('bookmark-1', 'file:///old/Music');
      await listenAndLeave();
      final files = record.queue!.files!;
      expect([for (final f in files) f!.path], _paths);
      expect(files.every((f) => f!.folder == 'bookmark-1'), isTrue);
      expect(files.every((f) => f!.name == 'Music'), isTrue);
      expect(files.every((f) => f!.kind == 'local_folder'), isTrue);
      expect([for (final f in files) f!.size], [1000, 1001, 1002]);
    },
  );

  test('a folder removed and picked again (a new id, new URIs) brings back '
      'the queue, the song and the position, paused', () async {
    await folder('bookmark-1', 'file:///old/Music');
    await listenAndLeave();

    await removeFolder('bookmark-1');
    await folder('bookmark-2', 'file:///new/Music');
    final (c, engine) = launch();
    await c.launch();
    expect(setQueues(engine), ['setQueue(1, 61000)']);
    expect(
      [for (final i in engine.state.queue) i.uri],
      [for (final p in _paths) 'file:///new/Music/$p'],
    );
    expect(engine.state.playWhenReady, isFalse);
    expect(record.clears, 0);
    // The record now names the files where they are.
    expect(record.place!.uri, 'file:///new/Music/A/2.flac');
    expect(record.queue!.files!.first!.folder, 'bookmark-2');
  });

  test('the same folder id with its files under new URIs (an iOS app '
      'container that moved) comes back too', () async {
    await folder('documents', 'file:///c1/Documents');
    await listenAndLeave();

    await removeFolder('documents'); // the library rebuilt after a restore
    await folder('documents', 'file:///c2/Documents', name: 'neuPod');
    final (c, engine) = launch();
    await c.launch();
    expect(setQueues(engine), ['setQueue(1, 61000)']);
    expect(engine.state.current!.uri, 'file:///c2/Documents/A/2.flac');
  });

  test('two folders of the same name, each with the same paths: nothing is '
      'restored, never a guess', () async {
    await folder('bookmark-1', 'file:///old/Music');
    await listenAndLeave();

    await removeFolder('bookmark-1');
    await folder('bookmark-2', 'file:///x/Music');
    await folder('bookmark-3', 'file:///y/Music');
    final (c, engine) = launch();
    await c.launch();
    expect(setQueues(engine), isEmpty);
    expect(engine.state.queue, isEmpty);
  });

  test('a file of the same path but another size in the new folder is not '
      'taken for it', () async {
    await folder('bookmark-1', 'file:///old/Music');
    await listenAndLeave();

    await removeFolder('bookmark-1');
    await folder('bookmark-2', 'file:///new/Music', sizes: {'A/2.flac': 5555});
    final (c, engine) = launch();
    await c.launch();
    // The saved song is gone: the song now at its place, from its start.
    expect(setQueues(engine), ['setQueue(1, 0)']);
    expect(
      [for (final i in engine.state.queue) i.uri],
      ['file:///new/Music/A/1.flac', 'file:///new/Music/B/3.flac'],
    );
  });

  test('the folder genuinely gone (none of its name): as before, every song '
      'gone, nothing restored and the record dropped', () async {
    await folder('bookmark-1', 'file:///old/Music');
    await listenAndLeave();

    await removeFolder('bookmark-1');
    await folder('bookmark-2', 'file:///new/Other', name: 'Other');
    final (c, engine) = launch();
    await c.launch();
    expect(setQueues(engine), isEmpty);
    expect(record.clears, 1);
  });

  test('the new folder not yet listed in full, its songs not reached yet: '
      'nothing restored, the record kept; restored once it has been', () async {
    await folder('bookmark-1', 'file:///old/Music');
    await listenAndLeave();

    await removeFolder('bookmark-1');
    final partial = await folder(
      'bookmark-2',
      'file:///new/Music',
      paths: ['B/3.flac'],
      complete: false,
    );
    final (c, engine) = launch();
    await c.launch();
    expect(setQueues(engine), isEmpty);
    expect(record.clears, 0);
    expect(record.queue, isNotNull);

    // The scan goes on and lists the folder in full.
    for (final p in ['A/1.flac', 'A/2.flac']) {
      final t = await addTrack(
        db,
        sourceId: partial,
        relPath: p,
        title: 'Song $p',
        durationMs: 200000,
      );
      await (db.update(db.tracks)..where((r) => r.id.equals(t))).write(
        TracksCompanion(
          uri: Value('file:///new/Music/$p'),
          size: Value(1000 + _paths.indexOf(p)),
        ),
      );
    }
    await (db.update(db.sources)..where((s) => s.id.equals(partial))).write(
      const SourcesCompanion(lastCompleteScan: Value(2)),
    );
    app.invalidate(libraryViewProvider);
    await c.restoreSaved();
    expect(setQueues(engine), ['setQueue(1, 61000)']);
  });

  test(
    'another folder of the same name not yet listed in full: the song may '
    'still have two places, so nothing is restored and the record kept',
    () async {
      await folder('bookmark-1', 'file:///old/Music');
      await listenAndLeave();

      await removeFolder('bookmark-1');
      await folder('bookmark-2', 'file:///new/Music');
      await folder('bookmark-3', 'file:///y/Music', paths: [], complete: false);
      final (c, engine) = launch();
      await c.launch();
      expect(setQueues(engine), isEmpty);
      expect(record.clears, 0);
    },
  );

  test('the old folder still held but never reached (a bookmark restored '
      'to a new phone that no longer resolves) does not stand in the way of '
      'the folder picked again', () async {
    await folder('bookmark-1', 'file:///old/Music');
    await listenAndLeave();

    await removeFolder('bookmark-1');
    await folder('bookmark-1', 'file:///old/Music', paths: [], complete: false);
    await folder('bookmark-2', 'file:///new/Music');
    final (c, engine) = launch();
    await c.launch();
    expect(setQueues(engine), ['setQueue(1, 61000)']);
  });
}
