// SPDX-License-Identifier: MPL-2.0

// Resume when the same music comes back under a new folder identity (spec,
// Playback: "reopening the app restores the queue, the track and the
// position"; decision 0017). A folder removed and added again, picked again
// after a phone restore, or an app container that moved, gives the folder
// a new id or its files new URIs. The saved queue and place come back when
// exactly one file fits where each song was; never by a guess between two,
// never from a copy that was there all along; a folder genuinely gone is as
// before; and a song is trusted missing only after a complete scan
// (decision 0014, #193), the whole record kept until then.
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
import 'package:neupod/data/playback/drift_track_sizes.dart';
import 'package:neupod/data/playback/settings_playback_store.dart';
import 'package:neupod/domain/playback/queue_controller.dart';
import 'package:neupod/domain/playback/queue_item.dart';
import 'package:neupod/domain/playback/resume.dart';

import '../data/library_view/seed.dart' show addTrack;
import '../fakes/engine_fake_player.dart';
import '../fakes/memory_resume_store.dart';
import '../fakes/memory_settings_store.dart';

const _paths = ['A/1.flac', 'A/2.flac', 'B/3.flac'];

void main() {
  late LibraryDatabase db;
  late ProviderContainer app;
  late MemoryResumeStore record;

  /// Whether a scan has run to its end this session.
  var settled = false;

  setUp(() {
    settled = false;
    db = LibraryDatabase(NativeDatabase.memory());
    record = MemoryResumeStore();
    app = ProviderContainer.test(
      overrides: [
        libraryDatabaseProvider.overrideWithValue(db),
        resumeScanSettledProvider.overrideWith((ref) => settled),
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

  /// Adds files at [paths] under the URI [root] to folder row [source],
  /// each 1000 bytes plus its index unless [sizes] says otherwise.
  Future<void> addFiles(
    int source,
    String root,
    List<String> paths, {
    Map<String, int> sizes = const {},
  }) async {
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
  }

  /// A folder as a scan leaves it: [id] from folder access, its [kind] and
  /// [name], its files at [paths] under the URI [root]; listed in full
  /// unless [complete] is false; found away by the last scan when [away].
  Future<int> folder(
    String id,
    String root, {
    String name = 'Music',
    String kind = 'local_folder',
    List<String> paths = _paths,
    Map<String, int> sizes = const {},
    bool complete = true,
    bool away = false,
  }) async {
    final source = await db
        .into(db.sources)
        .insert(
          SourcesCompanion.insert(
            kind: kind,
            uriOrBookmark: id,
            displayName: name,
            lastCompleteScan: Value(complete ? 1 : null),
            awaySince: Value(away ? 1 : null),
          ),
        );
    await addFiles(source, root, paths, sizes: sizes);
    return source;
  }

  Future<void> removeFolder(String id) =>
      (db.delete(db.sources)..where((s) => s.uriOrBookmark.equals(id))).go();

  Future<void> markComplete(int source) =>
      (db.update(db.sources)..where((s) => s.id.equals(source))).write(
        const SourcesCompanion(lastCompleteScan: Value(2)),
      );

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
      placesOf: (items) => files.placesOf([for (final i in items) i.id]),
    );
    addTearDown(c.dispose);
    return (c, engine);
  }

  /// Until the record knows where its files are.
  Future<void> placesStored() async {
    for (var i = 0; i < 50 && record.queue?.places == null; i++) {
      await pumpEventQueue();
    }
    expect(record.queue!.places, isNotNull);
  }

  /// Plays the songs under [root] from the second, pauses at 61 s, and
  /// waits for the record to be whole.
  Future<void> listenAndLeave(String root) async {
    final (c, engine) = launch();
    final view = await app.read(libraryViewProvider.future);
    final songs = [
      for (final s in await view.songs())
        if (s.uri.startsWith('$root/')) s,
    ]..sort((a, b) => a.uri.compareTo(b.uri));
    expect(songs, hasLength(3));
    await c.play([for (final s in songs) QueueItem(id: s.id, uri: s.uri)], 1);
    await pumpEventQueue();
    engine.state = engine.state.copyWith(position: const Duration(seconds: 61));
    await engine.pause();
    for (var i = 0; i < 50 && record.place!.playing; i++) {
      await pumpEventQueue();
    }
    await placesStored();
    expect(record.place!.position, const Duration(seconds: 61));
    expect(record.place!.uri, '$root/A/2.flac');
  }

  List<String> setQueues(EngineFakePlayer e) => [
    for (final call in e.calls)
      if (call.startsWith('setQueue')) call,
  ];

  /// Launches over the record and gives the engine.
  Future<(QueueController, EngineFakePlayer)> relaunch() async {
    final (c, engine) = launch();
    await c.launch();
    return (c, engine);
  }

  test('the record keeps every folder of the library once, and each file\'s '
      'folder, path and size', () async {
    await folder('bookmark-1', 'file:///old/Music');
    await folder('bookmark-9', 'file:///o/Other', name: 'Other', paths: []);
    await listenAndLeave('file:///old/Music');
    final places = record.queue!.places!;
    expect(places.folders, const [
      ResumeFolder('bookmark-1', 'local_folder', 'Music'),
      ResumeFolder('bookmark-9', 'local_folder', 'Other'),
    ]);
    expect(places.files, const [
      ResumeFile(0, 'A/1.flac', 1000),
      ResumeFile(0, 'A/2.flac', 1001),
      ResumeFile(0, 'B/3.flac', 1002),
    ]);
  });

  test('a folder removed and picked again (a new id, new URIs) brings back '
      'the queue, the song and the position, paused', () async {
    await folder('bookmark-1', 'file:///old/Music');
    await listenAndLeave('file:///old/Music');

    await removeFolder('bookmark-1');
    await folder('bookmark-2', 'file:///new/Music');
    final (_, engine) = await relaunch();
    expect(setQueues(engine), ['setQueue(1, 61000)']);
    expect(
      [for (final i in engine.state.queue) i.uri],
      [for (final p in _paths) 'file:///new/Music/$p'],
    );
    expect(engine.state.playWhenReady, isFalse);
    expect(record.clears, 0);
    // The record now names the files where they are.
    await placesStored();
    expect(record.place!.uri, 'file:///new/Music/A/2.flac');
    expect(record.queue!.places!.whereIs(0)!.folder.id, 'bookmark-2');
  });

  test('the same folder id with its files under new URIs (an iOS app '
      'container that moved) comes back too', () async {
    await folder('documents', 'file:///c1/Documents', name: 'neuPod');
    await listenAndLeave('file:///c1/Documents');

    await removeFolder('documents'); // the library rebuilt after a restore
    await folder('documents', 'file:///c2/Documents', name: 'neuPod');
    final (_, engine) = await relaunch();
    expect(setQueues(engine), ['setQueue(1, 61000)']);
    expect(engine.state.current!.uri, 'file:///c2/Documents/A/2.flac');
  });

  test('the same folder, listed in full, no longer has the saved song: it '
      'is gone (not "not known yet" for good, though its old URI lies under '
      'no folder and another folder is not listed yet)', () async {
    await folder('documents', 'file:///c1/Documents', name: 'neuPod');
    await listenAndLeave('file:///c1/Documents');

    await removeFolder('documents');
    await folder(
      'documents',
      'file:///c2/Documents',
      name: 'neuPod',
      paths: ['A/1.flac', 'B/3.flac'],
    );
    await folder(
      'bookmark-5',
      'file:///x/Other',
      name: 'Other',
      paths: [],
      complete: false,
    );
    final (_, engine) = await relaunch();
    // The song now at its place, from its start.
    expect(setQueues(engine), ['setQueue(1, 0)']);
    expect(engine.state.current!.uri, 'file:///c2/Documents/B/3.flac');
  });

  test('the same folder not listed in full yet: nothing restored and the '
      'whole record kept, then restored once it has been', () async {
    await folder('documents', 'file:///c1/Documents', name: 'neuPod');
    await listenAndLeave('file:///c1/Documents');

    await removeFolder('documents');
    final docs = await folder(
      'documents',
      'file:///c2/Documents',
      name: 'neuPod',
      paths: ['A/2.flac'],
      complete: false,
    );
    final (c, engine) = await relaunch();
    expect(setQueues(engine), isEmpty);
    expect(record.clears, 0);
    expect(record.queue!.trackIds, hasLength(3));

    await addFiles(docs, 'file:///c2/Documents', ['A/1.flac', 'B/3.flac']);
    await markComplete(docs);
    app.invalidate(libraryViewProvider);
    await c.restoreSaved();
    expect(setQueues(engine), ['setQueue(1, 61000)']);
    expect(engine.state.queue, hasLength(3));
  });

  test('the old folder still held, its bookmark resolving, but not walked '
      'yet (the row every scan makes first): not gone, so not taken from a '
      'same-named folder; the record kept, then restored from its own '
      'files', () async {
    await folder('bookmark-1', 'file:///old/Music');
    await listenAndLeave('file:///old/Music');

    await removeFolder('bookmark-1'); // the library rebuilt
    final own = await folder(
      'bookmark-1',
      'file:///old/Music',
      paths: [],
      complete: false,
    );
    await folder('bookmark-2', 'file:///new/Music');
    final (c, engine) = await relaunch();
    expect(setQueues(engine), isEmpty);
    expect(record.clears, 0);

    await addFiles(own, 'file:///old/Music', _paths);
    await markComplete(own);
    app.invalidate(libraryViewProvider);
    await c.restoreSaved();
    expect(setQueues(engine), ['setQueue(1, 61000)']);
    expect(engine.state.current!.uri, 'file:///old/Music/A/2.flac');
  });

  test('the old folder still held but away and never reached (a bookmark '
      'restored to a new phone that no longer resolves) does not stand in '
      'the way of the folder picked again', () async {
    await folder('bookmark-1', 'file:///old/Music');
    await listenAndLeave('file:///old/Music');

    await removeFolder('bookmark-1');
    await folder(
      'bookmark-1',
      'file:///old/Music',
      paths: [],
      complete: false,
      away: true,
    );
    await folder('bookmark-2', 'file:///new/Music');
    final (_, engine) = await relaunch();
    expect(setQueues(engine), ['setQueue(1, 61000)']);
  });

  test('two folders of the same name, both new, each with the same paths: '
      'no guess; with every folder listed in full every song is gone, so '
      'the record is dropped', () async {
    await folder('bookmark-1', 'file:///old/Music');
    await listenAndLeave('file:///old/Music');

    await removeFolder('bookmark-1');
    await folder('bookmark-2', 'file:///x/Music');
    await folder('bookmark-3', 'file:///y/Music');
    final (_, engine) = await relaunch();
    expect(setQueues(engine), isEmpty);
    expect(engine.state.queue, isEmpty);
    expect(record.clears, 1);
  });

  test('two folders of the same name when saved, one removed: the other '
      'copy, there all along, is not taken for it; the record is dropped as '
      'before', () async {
    // Android: internal storage and an SD card, both trees named Music.
    await folder('tree-internal', 'content://int/Music');
    await folder('tree-sd', 'content://sd/Music');
    await listenAndLeave('content://int/Music');

    await removeFolder('tree-internal');
    final (_, engine) = await relaunch();
    expect(setQueues(engine), isEmpty);
    expect(record.clears, 1);
  });

  test('a folder that had a twin of its name when saved never comes back '
      'from another folder, even one picked since: which of the two it was '
      'is not told by the name', () async {
    await folder('bookmark-1', 'file:///a/Music');
    await folder('bookmark-2', 'file:///b/Music');
    await listenAndLeave('file:///a/Music');

    await removeFolder('bookmark-1');
    await folder('bookmark-3', 'file:///c/Music'); // picked again, or not
    final (_, engine) = await relaunch();
    expect(setQueues(engine), isEmpty);
    expect(record.clears, 1);
  });

  test('a file of the same path but another size in the new folder is not '
      'taken for it', () async {
    await folder('bookmark-1', 'file:///old/Music');
    await listenAndLeave('file:///old/Music');

    await removeFolder('bookmark-1');
    await folder('bookmark-2', 'file:///new/Music', sizes: {'A/2.flac': 5555});
    final (_, engine) = await relaunch();
    // The saved song is gone: the song now at its place, from its start.
    expect(setQueues(engine), ['setQueue(1, 0)']);
    expect(
      [for (final i in engine.state.queue) i.uri],
      ['file:///new/Music/A/1.flac', 'file:///new/Music/B/3.flac'],
    );
  });

  test('a size unknown when saved is not compared', () async {
    await folder('bookmark-1', 'file:///old/Music', sizes: {'A/2.flac': 0});
    await listenAndLeave('file:///old/Music');

    await removeFolder('bookmark-1');
    await folder('bookmark-2', 'file:///new/Music');
    final (_, engine) = await relaunch();
    expect(setQueues(engine), ['setQueue(1, 61000)']);
  });

  test('a size unknown now (a file not downloaded) is not compared', () async {
    await folder('bookmark-2', 'file:///new/Music', sizes: {'A/2.flac': 0});
    final moved = await DriftTrackSizes(db).moved([
      const ResumeWhere(
        ResumeFolder('bookmark-1', 'local_folder', 'Music'),
        'A/2.flac',
        1001,
        [ResumeFolder('bookmark-1', 'local_folder', 'Music')],
      ),
    ]);
    expect(moved.single.state, MovedState.found);
    expect(moved.single.file!.size, 0);
  });

  test('a folder of another kind with the same name (the shared collection) '
      'is not taken for it', () async {
    await folder('tree-1', 'content://int/Music');
    await listenAndLeave('content://int/Music');

    await removeFolder('tree-1');
    await folder(
      'mediastore:audio',
      'content://media/Music',
      kind: 'media_store',
    );
    final (_, engine) = await relaunch();
    expect(setQueues(engine), isEmpty);
    expect(record.clears, 1);
  });

  test('the folder genuinely gone (none of its name): as before, every song '
      'gone, nothing restored and the record dropped', () async {
    await folder('bookmark-1', 'file:///old/Music');
    await listenAndLeave('file:///old/Music');

    await removeFolder('bookmark-1');
    await folder('bookmark-2', 'file:///new/Other', name: 'Other');
    final (_, engine) = await relaunch();
    expect(setQueues(engine), isEmpty);
    expect(record.clears, 1);
  });

  test('the new folder only partly listed, the saved song among those '
      'listed: nothing restored and the whole record kept (no queue saved '
      'without the others), then all of it restored once listed', () async {
    await folder('bookmark-1', 'file:///old/Music');
    await listenAndLeave('file:///old/Music');

    await removeFolder('bookmark-1');
    final partial = await folder(
      'bookmark-2',
      'file:///new/Music',
      paths: ['A/2.flac'],
      complete: false,
    );
    final (c, engine) = await relaunch();
    expect(setQueues(engine), isEmpty);
    expect(record.clears, 0);
    expect(record.queue!.trackIds, hasLength(3));
    expect(record.queue!.places!.files, hasLength(3));

    await addFiles(partial, 'file:///new/Music', ['A/1.flac', 'B/3.flac']);
    await markComplete(partial);
    app.invalidate(libraryViewProvider);
    await c.restoreSaved();
    expect(setQueues(engine), ['setQueue(1, 61000)']);
    expect(engine.state.queue, hasLength(3));
  });

  test('another new folder of the same name not yet listed in full: the '
      'song may still have two places, so nothing is restored and the record '
      'kept', () async {
    await folder('bookmark-1', 'file:///old/Music');
    await listenAndLeave('file:///old/Music');

    await removeFolder('bookmark-1');
    await folder('bookmark-2', 'file:///new/Music');
    await folder('bookmark-3', 'file:///y/Music', paths: [], complete: false);
    final (_, engine) = await relaunch();
    expect(setQueues(engine), isEmpty);
    expect(record.clears, 0);
  });

  test('its own folder never listed in full (an unreadable subfolder) and '
      'one queued song deleted: waited for only until a scan has run to its '
      'end, then the rest restored as before', () async {
    await folder('documents', 'file:///c1/Documents', name: 'neuPod');
    await listenAndLeave('file:///c1/Documents');

    await removeFolder('documents');
    await folder(
      'documents',
      'file:///c2/Documents',
      name: 'neuPod',
      paths: ['A/1.flac', 'A/2.flac'], // B/3.flac deleted
      complete: false, // and never will be
    );
    final (c, engine) = await relaunch();
    expect(setQueues(engine), isEmpty, reason: 'B/3 might still turn up');
    expect(record.clears, 0);

    settled = true; // a scan ended, the folder still not listed in full
    app.invalidate(resumeScanSettledProvider);
    await c.restoreSaved();
    expect(setQueues(engine), ['setQueue(1, 61000)']);
    expect(
      [for (final i in engine.state.queue) i.uri],
      ['file:///c2/Documents/A/1.flac', 'file:///c2/Documents/A/2.flac'],
    );
  });

  test('a new folder of the same name that is away (an unplugged drive) is '
      'not waited for', () async {
    await folder('bookmark-1', 'file:///old/Music');
    await listenAndLeave('file:///old/Music');

    await removeFolder('bookmark-1');
    await folder('bookmark-2', 'file:///new/Music');
    await folder(
      'bookmark-3',
      'file:///usb/Music',
      paths: [],
      complete: false,
      away: true,
    );
    final (_, engine) = await relaunch();
    expect(setQueues(engine), ['setQueue(1, 61000)']);
  });

  test('a dead bookmark of the same name when saved is no twin: the folder '
      'saved from, removed and picked again, still comes back', () async {
    await folder(
      'u1',
      'file:///gone/Music',
      paths: [],
      complete: false,
      away: true,
    );
    await folder('u2', 'file:///b/Music');
    await listenAndLeave('file:///b/Music');
    expect(record.queue!.places!.folders.first.gone, isTrue);
    expect(record.queue!.places!.folders.last.gone, isFalse);

    await removeFolder('u2');
    await folder('u3', 'file:///c/Music');
    final (_, engine) = await relaunch();
    expect(setQueues(engine), ['setQueue(1, 61000)']);
    expect(engine.state.current!.uri, 'file:///c/Music/A/2.flac');
  });
}
