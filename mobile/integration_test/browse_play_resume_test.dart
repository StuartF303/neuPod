// SPDX-License-Identifier: MPL-2.0

// End to end on a device, emulator or simulator, through the whole app (the
// device view, the shell, the real scanner, database, player and queue
// controller), driven by the wheel as the owner would:
//
// 1. a folder of three songs is scanned; Home > Music > Albums > the album;
// 2. Select on the first song plays the album from it (Now Playing opens);
// 3. back on the album, held Select on the third song, Play Next;
// 4. Home > Now Playing > page 2 > Up Next lists the song playing, then the
//    third song, then the second (owner decision 22);
// 5. the app goes to the background (its place is saved) and is quit: the
//    engine is emptied, as a new process finds it, and every provider goes;
// 6. launched again on the same files, the queue, the song and the
//    position come back, playing, since it was playing and Resume playing
//    is On by default (owner decision 23); Up Next shows the same order.
//
// The folder is served through a stand-in for the storage plugin's walk (the
// system picker cannot be driven from here; folder_access_test.dart covers
// it), with `file://` entries, as album_art_test.dart does. The songs are
// generated tone WAVs, long enough (60 s) that the first never ends here.

import 'dart:async';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:neupod/audio/neupod_player.dart';
import 'package:neupod/app/library_scan_providers.dart';
import 'package:neupod/app/neupod_app.dart';
import 'package:neupod/app/playback_providers.dart';
import 'package:neupod/app/providers.dart';
import 'package:neupod/data/db/library_database.dart';
import 'package:neupod/data/db/stats_database.dart';
import 'package:neupod/data/playback/file_resume_store.dart';
import 'package:neupod/data/settings/file_settings_store.dart';
import 'package:neupod/domain/library/library_folder.dart';
import 'package:neupod/domain/playback/player_state.dart';
import 'package:neupod/domain/wheel/wheel_events.dart';
import 'package:neupod/ui/components/list_row.dart';
import 'package:neupod/ui/components/row_menu.dart';
import 'package:neupod/ui/device/wheel_bus.dart';
import 'package:neupod/ui/screens/browse/album_screen.dart';
import 'package:neupod/ui/screens/now_playing/now_playing_screen.dart';
import 'package:neupod/ui/screens/shell/shell_state.dart';
import 'package:neupod/ui/screens/up_next/up_next_screen.dart';
import 'package:neupod_audio/neupod_audio.dart';
import 'package:neupod_storage/neupod_storage.dart';
// ignore: implementation_imports
import 'package:neupod_storage/src/messages.g.dart';

import 'support/fixtures.dart';

const _timeout = Duration(seconds: 60);

/// The album's songs, by file name (untagged: the title is the file name,
/// the album the folder's name; owner decision 15).
const _songs = ['01 Harbour.wav', '02 Tide.wav', '03 Shore.wav'];
const _album = 'Harbour';

/// One folder on the device's disk as the only root.
class _DirApi extends NeupodStorageApi {
  _DirApi(this.dir);

  final Directory dir;

  @override
  Future<String> startWalk(String rootId) async => 'w';

  @override
  Future<WalkBatch> nextWalkBatch(String walkId, int maxEntries) async {
    final entries = [
      for (final f in dir.listSync(recursive: true).whereType<File>())
        StorageEntry(
          relPath: f.path.substring(dir.path.length + 1),
          uri: f.uri.toString(),
          size: f.lengthSync(),
          modifiedMs: f.lastModifiedSync().millisecondsSinceEpoch,
          state: EntryState.local,
        ),
    ];
    return WalkBatch(entries: entries, done: true, complete: true);
  }
}

class _OneFolder implements FolderAccess {
  @override
  Future<List<LibraryFolder>> folders() async => const [
    LibraryFolder(
      id: 'it',
      name: 'Music',
      kind: FolderKind.pickedFolder,
      available: true,
    ),
  ];

  @override
  Future<LibraryFolder?> pickFolder() async => null;

  @override
  Future<void> removeFolder(String id) async {}

  @override
  bool get offersSharedCollection => false;

  @override
  Future<LibraryFolder?> addSharedCollection() async => null;
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  // As app_launch_test.dart: under `xcodebuild test` iOS turns accessibility
  // on just after launch; wait for it first (bounded).
  setUpAll(() async {
    if (!Platform.isIOS) return;
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (!binding.platformDispatcher.semanticsEnabled &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  });

  testWidgets('browse to an album, play, Play Next, Up Next, then quit and '
      'resume: the queue, the song and the position come back', (tester) async {
    final root = Directory('${Directory.systemTemp.path}/neupod_bpr_it');
    if (root.existsSync()) root.deleteSync(recursive: true);
    final music = Directory('${root.path}/music/$_album')
      ..createSync(recursive: true);
    for (final (i, name) in _songs.indexed) {
      final made = File.fromUri(
        Uri.parse(
          await toneWavUri('bpr_$i', Duration(seconds: i == 0 ? 60 : 30)),
        ),
      );
      made.copySync('${music.path}/$name');
      made.deleteSync();
    }
    // The library database outlives a "launch", as its file does.
    final db = LibraryDatabase(NativeDatabase.memory());
    final stats = StatsDatabase(NativeDatabase.memory());
    addTearDown(() async {
      await db.close();
      await stats.close();
      if (root.existsSync()) root.deleteSync(recursive: true);
    });
    final storage = NeupodStorage(api: _DirApi(music.parent));
    String settingsDir() => '${root.path}/settings';

    ProviderContainer launch() => ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        neupodStorageProvider.overrideWithValue(storage),
        folderAccessProvider.overrideWithValue(_OneFolder()),
        libraryDatabaseProvider.overrideWithValue(db),
        statsDatabaseProvider.overrideWithValue(stats),
        settingsStoreProvider.overrideWithValue(
          FileSettingsStore(() async => settingsDir()),
        ),
        resumeStoreProvider.overrideWithValue(
          FileResumeStore(() async => settingsDir()),
        ),
      ],
    );

    Future<void> until(bool Function() test, String what) async {
      final end = DateTime.now().add(_timeout);
      while (!test()) {
        if (DateTime.now().isAfter(end)) {
          throw TimeoutException('$what not reached');
        }
        await Future<void>.delayed(const Duration(milliseconds: 50));
        await tester.pump();
      }
    }

    Future<void> pumpFor(Duration d) async {
      final end = DateTime.now().add(d);
      while (DateTime.now().isBefore(end)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        await tester.pump();
      }
    }

    // Where the test is, in the device log (a hang shows its last step).
    void mark(String what) => debugPrint('NEUPOD_BPR: $what');

    late ProviderContainer app;
    WheelBus bus() => app.read(wheelBusProvider);
    PlayerState player() => app.read(playerProvider).state;
    String? top() => app.read(shellProvider).top?.name;

    Future<void> press(WheelButton b) async {
      bus().press(b);
      await pumpFor(const Duration(milliseconds: 300));
    }

    Future<void> step(int n) async {
      bus().emit(WheelStep(n, 1));
      await pumpFor(const Duration(milliseconds: 200));
    }

    Future<void> hold() async {
      bus()
        ..emit(const WheelButtonDown(WheelButton.centre))
        ..emit(const WheelHoldStart(WheelButton.centre))
        ..emit(const WheelButtonUp(WheelButton.centre))
        ..emit(const WheelHoldEnd(WheelButton.centre));
      await pumpFor(const Duration(milliseconds: 500));
    }

    /// Up Next's rows, top to bottom.
    List<String> upNextRows() => [
      for (final r in tester.widgetList<NeupodRow>(
        find.descendant(
          of: find.byType(UpNextScreen),
          matching: find.byType(NeupodRow),
        ),
      ))
        r.title,
    ];

    /// From Home: Now Playing (the last row), page 2, Up Next (its last).
    Future<void> openUpNext() async {
      await step(10);
      await press(WheelButton.centre);
      await until(
        () => find.byType(NowPlayingScreen).evaluate().isNotEmpty,
        'Now Playing',
      );
      await press(WheelButton.centre); // page 2
      await step(20);
      await press(WheelButton.centre);
      await until(
        () => find.byType(UpNextScreen).evaluate().isNotEmpty,
        'Up Next',
      );
    }

    // -- First launch --------------------------------------------------
    mark('launch');
    app = launch();
    await tester.pumpWidget(
      UncontrolledProviderScope(container: app, child: const NeuPodApp()),
    );
    await until(
      () => app.read(libraryScanProvider)?.done ?? false,
      'the first scan',
    );
    expect(app.read(libraryScanProvider)!.error, isNull);
    expect(app.read(libraryScanProvider)!.filesFound, _songs.length);

    mark('browse');
    // Home > Music > Albums > Harbour.
    expect(find.text('Music'), findsWidgets);
    await press(WheelButton.centre);
    await step(3); // Cover Flow, Playlists, Artists, Albums
    await press(WheelButton.centre);
    expect(top(), 'Albums');
    await until(() => find.text(_album).evaluate().isNotEmpty, 'the album');
    await press(WheelButton.centre);
    await until(
      () =>
          find.byType(AlbumScreen).evaluate().isNotEmpty &&
          find.text(_songs[2]).evaluate().isNotEmpty,
      'the album screen',
    );

    mark('play');
    // Select on the first song: the album plays from it.
    await press(WheelButton.centre);
    await until(
      () => player().isPlaying && player().queue.length == _songs.length,
      'the album playing',
    );
    expect(top(), ShellDestination.nowPlaying.name);
    final first = player().current!.id;

    mark('play next');
    // Back on the album: held Select on the third song, Play Next.
    await press(WheelButton.menu);
    expect(find.byType(AlbumScreen), findsOneWidget);
    await step(2);
    await hold();
    expect(find.byType(RowMenu), findsOneWidget);
    await press(WheelButton.centre); // Play Next, the first choice
    await until(
      () => app.read(queueActionsProvider).upNext.length == _songs.length + 1,
      'the song queued next',
    );

    // Home > Now Playing > Up Next: playing, then the third, then the second
    // (the first's later copy is the album's own order: 2, 3).
    for (var i = 0; i < 3; i++) {
      await press(WheelButton.menu);
    }
    expect(app.read(shellProvider).pages, hasLength(1));
    mark('up next');
    await openUpNext();
    final order = [_songs[0], _songs[2], _songs[1], _songs[2]];
    expect(upNextRows(), [...order, clearQueueTitle]);
    expect(player().current!.id, first, reason: 'still the first song');
    expect(player().isPlaying, isTrue);

    // Play on a little, then leave the app: its place is saved on hide.
    // While the app is hidden the binding draws no frames, so nothing is
    // pumped until it is back in front.
    await pumpFor(const Duration(milliseconds: 1500));
    mark('hide');
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    final saved = player().position;
    final queue = File('${settingsDir()}/${FileResumeStore.queueFile}');
    final place = File('${settingsDir()}/${FileResumeStore.placeFile}');
    final end = DateTime.now().add(_timeout);
    while (!(queue.existsSync() && place.existsSync()) &&
        DateTime.now().isBefore(end)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(queue.existsSync(), isTrue);
    expect(place.existsSync(), isTrue);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await pumpFor(const Duration(milliseconds: 200));
    final queued = [for (final i in player().queue) i.id];
    expect(queued, hasLength(order.length));

    // Quit: every provider goes (the queue controller first, so it never
    // sees the engine emptied and keeps the record), then a new process
    // finds the engine empty, as resume_test.dart's first case does.
    mark('quit');
    await tester.pumpWidget(const SizedBox());
    app.dispose();
    final engine = NeupodPlayer(NeupodAudio());
    await engine.clear().timeout(_timeout);
    await engine.dispose();

    // -- Second launch -------------------------------------------------
    mark('launch again');
    app = launch();
    addTearDown(() async {
      await app.read(playerProvider).clear();
      app.dispose();
    });
    await tester.pumpWidget(
      UncontrolledProviderScope(container: app, child: const NeuPodApp()),
    );
    await until(
      () =>
          player().queue.length == order.length &&
          player().status == PlaybackStatus.ready,
      'the restored queue',
    );
    expect([for (final i in player().queue) i.id], queued);
    expect(player().index, 0);
    expect(player().current!.id, first);
    // Resume playing is On by default: it was playing, so it plays on, from
    // the saved place.
    await until(() => player().isPlaying, 'playing again');
    expect(
      player().position.inMilliseconds,
      greaterThanOrEqualTo(saved.inMilliseconds - 300),
    );
    expect(
      player().position.inMilliseconds,
      lessThan(saved.inMilliseconds + 10000),
    );

    await openUpNext();
    expect(upNextRows(), [...order, clearQueueTitle]);
  });
}
