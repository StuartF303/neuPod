// SPDX-License-Identifier: MPL-2.0

// Resume playing (owner decision 23), as on the device (the firmware's
// `player_resume_autoplay`, `storage_service.c`: `player_resume_autoplay()
// && r.playing`): the queue, the song and the position always come back; On
// carries on playing if it was playing, Off comes back paused. Default On.
//
// Through the app's launch (`playbackLaunchProvider`), the real library
// database, the app's resume resolver and the queue controller, over a fake
// engine: one session plays and leaves, the next launches over its record.

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neupod/app/library_scan_providers.dart';
import 'package:neupod/app/library_view_providers.dart';
import 'package:neupod/app/playback_providers.dart';
import 'package:neupod/app/providers.dart';
import 'package:neupod/app/settings_providers.dart';
import 'package:neupod/data/db/library_database.dart';
import 'package:neupod/data/library_view/drift_library_view.dart';
import 'package:neupod/data/playback/settings_playback_store.dart';
import 'package:neupod/data/settings/resume_playing_setting.dart';
import 'package:neupod/domain/playback/player_state.dart';
import 'package:neupod/domain/playback/queue_item.dart';

import '../data/library_view/seed.dart' show addTrack;
import '../fakes/engine_fake_player.dart';
import '../fakes/fake_scan_keep_alive.dart';
import '../fakes/memory_resume_store.dart';
import '../fakes/memory_settings_store.dart';

const _paths = ['A/1.flac', 'A/2.flac', 'B/3.flac'];
const _root = 'file:///Music';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late LibraryDatabase db;
  late MemoryResumeStore record;
  late MemorySettingsStore settings;

  setUp(() async {
    db = LibraryDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    record = MemoryResumeStore();
    settings = MemorySettingsStore();
    final source = await db
        .into(db.sources)
        .insert(
          SourcesCompanion.insert(
            kind: 'local_folder',
            uriOrBookmark: 'bookmark-1',
            displayName: 'Music',
            lastCompleteScan: const Value(1),
          ),
        );
    for (final (i, p) in _paths.indexed) {
      final t = await addTrack(
        db,
        sourceId: source,
        relPath: p,
        title: 'Song $p',
        durationMs: 200000,
      );
      await (db.update(db.tracks)..where((r) => r.id.equals(t))).write(
        TracksCompanion(uri: Value('$_root/$p'), size: Value(1000 + i)),
      );
    }
  });

  /// One run of the app over the same files: its own engine ([engine], or
  /// a new one) and container.
  (ProviderContainer, EngineFakePlayer) app({EngineFakePlayer? engine}) {
    final e = engine ?? EngineFakePlayer();
    final c = ProviderContainer.test(
      overrides: [
        libraryDatabaseProvider.overrideWithValue(db),
        libraryViewProvider.overrideWith((ref) async => DriftLibraryView(db)),
        queueMapperProvider.overrideWithValue(
          (songs, {int start = 0}) async => [
            for (final s in songs)
              if (s.playable) QueueItem(id: s.id, uri: s.uri, title: s.title),
          ],
        ),
        resumeScanSettledProvider.overrideWithValue(true),
        scanKeepAliveProvider.overrideWithValue(FakeScanKeepAlive()),
        playerProvider.overrideWithValue(e),
        settingsStoreProvider.overrideWithValue(settings),
        playbackSettingsStoreProvider.overrideWithValue(
          SettingsPlaybackStore(settings),
        ),
        resumeStoreProvider.overrideWithValue(record),
      ],
    );
    return (c, e);
  }

  /// Plays the songs from the second, gets to 61 s and leaves: paused
  /// first, or still [playing] (the app hidden, then killed: the place is
  /// saved as the app leaves the front, `saveNow`).
  Future<void> listenAndLeave({required bool playing}) async {
    final (c, engine) = app();
    await c.read(playbackLaunchProvider.future);
    final songs = [
      for (final s in await (await c.read(libraryViewProvider.future)).songs())
        QueueItem(id: s.id, uri: s.uri),
    ]..sort((a, b) => a.uri.compareTo(b.uri));
    final controller = c.read(queueControllerProvider);
    await controller.play(songs, 1);
    await pumpEventQueue();
    engine.state = engine.state.copyWith(position: const Duration(seconds: 61));
    if (playing) {
      await controller.saveNow();
    } else {
      await engine.pause();
    }
    for (var i = 0; i < 50 && record.place?.playing != playing; i++) {
      await pumpEventQueue();
    }
    expect(record.place!.playing, playing);
    expect(record.place!.position, const Duration(seconds: 61));
    expect(record.place!.uri, '$_root/A/2.flac');
    c.dispose();
  }

  /// The next launch over [engine] (or a new one); the engine once launch
  /// is done.
  Future<EngineFakePlayer> relaunch({EngineFakePlayer? engine}) async {
    final (c, e) = app(engine: engine);
    addTearDown(c.dispose);
    await c.read(playbackLaunchProvider.future);
    await pumpEventQueue();
    return e;
  }

  List<String> setQueues(EngineFakePlayer e) => [
    for (final call in e.calls)
      if (call.startsWith('setQueue')) call,
  ];

  /// The queue, the song and the position are back, whatever the setting.
  void restored(EngineFakePlayer engine) {
    expect(setQueues(engine), ['setQueue(1, 61000)']);
    expect(
      [for (final i in engine.state.queue) i.uri],
      [for (final p in _paths) '$_root/$p'],
    );
  }

  test('On (the default) and it was playing: it plays after launch', () async {
    await listenAndLeave(playing: true);
    expect(settings.values.containsKey(resumePlayingKey), isFalse);
    final engine = await relaunch();
    restored(engine);
    expect(engine.state.playWhenReady, isTrue);
    expect(engine.calls, contains('play'));
  });

  test('On and it was paused: it comes back paused', () async {
    await listenAndLeave(playing: false);
    final engine = await relaunch();
    restored(engine);
    expect(engine.state.playWhenReady, isFalse);
    expect(engine.calls, isNot(contains('play')));
  });

  test('Off and it was playing: it comes back paused', () async {
    await listenAndLeave(playing: true);
    settings.values[resumePlayingKey] = false;
    final engine = await relaunch();
    restored(engine);
    expect(engine.state.playWhenReady, isFalse);
    expect(engine.calls, isNot(contains('play')));
  });

  for (final on in [true, false]) {
    test(
      '${on ? 'On' : 'Off'}: the record is never cleared at launch',
      () async {
        await listenAndLeave(playing: true);
        settings.values[resumePlayingKey] = on;
        final clears = record.clears;
        await relaunch();
        expect(record.clears, clears);
        expect(record.queue, isNotNull);
        expect(record.place, isNotNull);
        expect(record.place!.uri, '$_root/A/2.flac');
        expect(record.place!.position, const Duration(seconds: 61));
      },
    );
  }

  for (final playing in [true, false]) {
    test("Off: a queue Android's service still holds is adopted as it is, "
        '${playing ? 'playing' : 'paused'}', () async {
      await listenAndLeave(playing: true);
      settings.values[resumePlayingKey] = false;
      final live = EngineFakePlayer()
        ..engineQueue = PlayerState(
          status: PlaybackStatus.ready,
          playWhenReady: playing,
          queue: [
            for (final p in _paths)
              QueueItem(id: p, uri: '$_root/$p', title: p),
          ],
          index: 2,
          startCount: 3,
        );
      final engine = await relaunch(engine: live);
      expect(engine.calls, contains('adoptQueue'));
      expect(setQueues(engine), isEmpty, reason: 'adopted, not restored');
      expect(engine.state.playWhenReady, playing);
      expect(engine.state.index, 2);
      expect(engine.calls, isNot(contains('play')));
      expect(engine.calls, isNot(contains('pause')));
    });
  }

  test('the switch is kept in the settings file and read back', () async {
    final (c, _) = app();
    addTearDown(c.dispose);
    final n = c.read(resumePlayingProvider.notifier);
    await n.loaded;
    expect(c.read(resumePlayingProvider), isTrue);
    n.set(false);
    await pumpEventQueue();
    expect(settings.values[resumePlayingKey], false);

    final (again, _) = app();
    addTearDown(again.dispose);
    final m = again.read(resumePlayingProvider.notifier);
    await m.loaded;
    expect(again.read(resumePlayingProvider), isFalse);
  });

  test('a missing or unreadable value is On', () {
    expect(resumePlayingFrom(const {}), isTrue);
    expect(resumePlayingFrom(const {resumePlayingKey: 'no'}), isTrue);
    expect(resumePlayingFrom(const {resumePlayingKey: false}), isFalse);
  });
}
