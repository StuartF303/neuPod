// SPDX-License-Identifier: MPL-2.0

// The browse rows' hold menu (owner decision 22): holding Select on a song,
// album, artist, genre, compilation or All Songs row opens Play Next, Add to
// Queue and Add to On-The-Go; the first two give the row's songs to the
// queue actions, the last to On-The-Go; a short Select still does what it
// did.

import 'package:flutter/semantics.dart';
import 'package:flutter/widgets.dart';
import 'package:neupod/domain/playback/player_state.dart';
import 'package:neupod/domain/playback/queue_controller.dart'
    show QueueEditGaveUp;
import 'package:flutter_test/flutter_test.dart';
import 'package:neupod/app/playback_providers.dart';
import 'package:neupod/domain/library_view/library_view.dart';
import 'package:neupod/domain/wheel/wheel_events.dart';
import 'package:neupod/ui/components/list_row.dart';
import 'package:neupod/ui/components/row_menu.dart';
import 'package:neupod/ui/screens/browse/albums_screen.dart';
import 'package:neupod/ui/screens/browse/artists_screen.dart';
import 'package:neupod/ui/screens/browse/collection_screen.dart';
import 'package:neupod/ui/screens/browse/compilations_screen.dart';
import 'package:neupod/ui/screens/browse/genres_screen.dart';
import 'package:neupod/ui/screens/browse/songs_screen.dart';
import 'package:neupod/ui/screens/shell/neupod_list.dart';
import 'package:neupod/ui/screens/shell/shell_state.dart';

import '../../fakes/fake_playlists.dart';
import '../../fakes/fake_queue_actions.dart';
import 'screens_harness.dart';

Future<(ShellRig, FakeQueueActions)> _pump(
  WidgetTester tester,
  WidgetBuilder home, {
  PlayerState? playing,
}) async {
  final actions = FakeQueueActions()..hasQueue = playing != null;
  final rig = await pumpShell(
    tester,
    home: home,
    playing: playing,
    overrides: [queueActionsProvider.overrideWithValue(actions)],
  );
  return (rig, actions);
}

Future<void> _hold(WidgetTester tester, ShellRig rig) async {
  rig.bus
    ..emit(const WheelButtonDown(WheelButton.centre))
    ..emit(const WheelHoldStart(WheelButton.centre))
    ..emit(const WheelButtonUp(WheelButton.centre))
    ..emit(const WheelHoldEnd(WheelButton.centre));
  // The menu opens once it has asked whether the row has songs to add.
  for (var i = 0; i < 3; i++) {
    await tester.pump();
  }
}

/// Chooses menu row [i] (0 Play Next, 1 Add to Queue, 2 Add to On-The-Go).
Future<void> _choose(WidgetTester tester, ShellRig rig, int i) async {
  rig.step(i);
  await tester.pump();
  rig.press(WheelButton.centre);
  await settle(tester);
}

Future<void> _to(WidgetTester tester, ShellRig rig, int index) async {
  if (index > 0) rig.step(index);
  await tester.pump();
}

bool _menuOpen() => find.byType(RowMenu).evaluate().isNotEmpty;

RowSelection _barOf(WidgetTester tester, String title) => tester
    .widget<NeupodRow>(
      find.descendant(
        of: find.byType(NeupodList),
        matching: find.byWidgetPredicate(
          (w) => w is NeupodRow && w.title == title,
        ),
      ),
    )
    .selection;

void main() {
  testWidgets('with nothing loaded, Play Next plays and opens Now Playing, '
      'as if Select had been pressed', (tester) async {
    final songs = await gateLibrary.songs();
    final first = songs.firstWhere((s) => s.playable);
    final (rig, actions) = await _pump(tester, (_) => const SongsScreen());
    await _to(tester, rig, songs.indexOf(first));
    await _hold(tester, rig);
    await _choose(tester, rig, 0);
    expect(actions.calls, ['playNext']);
    expect(
      rig.container.read(shellProvider).top?.name,
      ShellDestination.nowPlaying.name,
    );
  });

  testWidgets('with a song loaded, Add to Queue stays on the list', (
    tester,
  ) async {
    final songs = await gateLibrary.songs();
    final first = songs.firstWhere((s) => s.playable);
    final (rig, actions) = await _pump(
      tester,
      (_) => const SongsScreen(),
      playing: playingState(songs.lastWhere((s) => s.playable)),
    );
    await _to(tester, rig, songs.indexOf(first));
    await _hold(tester, rig);
    await _choose(tester, rig, 1);
    expect(actions.calls, ['addToQueue']);
    expect(rig.container.read(shellProvider).pages, hasLength(1));
  });

  testWidgets('an album none of whose songs can play opens no menu', (
    tester,
  ) async {
    final album = (await gateLibrary.albums()).first;
    final detail = (await gateLibrary.album(album.id))!;
    final greyed = _GreyedLibrary(gateLibrary, {
      for (final s in detail.songs) s.id,
    });
    final actions = FakeQueueActions();
    final rig = await pumpShell(
      tester,
      home: (_) => const AlbumsScreen(),
      library: greyed,
      overrides: [queueActionsProvider.overrideWithValue(actions)],
    );
    await _hold(tester, rig);
    expect(_menuOpen(), isFalse);
  });

  testWidgets('the screen reader opens the same menu with More options', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    final songs = await gateLibrary.songs();
    final first = songs.firstWhere((s) => s.playable);
    final (rig, actions) = await _pump(
      tester,
      (_) => const SongsScreen(),
      playing: playingState(songs.lastWhere((s) => s.playable)),
    );
    final row = find.byWidgetPredicate(
      (w) => w is NeupodRow && w.title == first.title,
    );
    final node = tester.getSemantics(row);
    final id = CustomSemanticsAction.getIdentifier(
      const CustomSemanticsAction(label: rowMenuActionLabel),
    );
    expect(node.getSemanticsData().customSemanticsActionIds, contains(id));
    node.owner!.performAction(node.id, SemanticsAction.customAction, id);
    for (var i = 0; i < 3; i++) {
      await tester.pump();
    }
    expect(_menuOpen(), isTrue);
    expect(_barOf(tester, first.title), RowSelection.selected);
    rig.press(WheelButton.centre); // Play Next
    await tester.pump();
    await tester.pump();
    expect(actions.given.single, [first.id]);
    handle.dispose();
  });

  testWidgets('a song: Play Next gives the song to the queue and the row '
      'flashes with a tick', (tester) async {
    final songs = await gateLibrary.songs();
    final first = songs.firstWhere((s) => s.playable);
    final at = songs.indexOf(first);
    final (rig, actions) = await _pump(
      tester,
      (_) => const SongsScreen(),
      playing: playingState(songs.lastWhere((s) => s.playable)),
    );
    await _to(tester, rig, at);
    expect(rig.bus.holdMs[WheelButton.centre], 500);
    await _hold(tester, rig);
    expect(_menuOpen(), isTrue);
    expect(find.text('Play Next'), findsOneWidget);
    await _choose(tester, rig, 0);
    expect(actions.calls, ['playNext']);
    expect(actions.given.single, [first.id]);
    expect(_menuOpen(), isFalse);
    expect(_barOf(tester, first.title), RowSelection.flash);
    await tester.pump(rowFlashHold);
    expect(_barOf(tester, first.title), RowSelection.selected);
  });

  testWidgets('a short Select on a song still plays it; the queue actions '
      'are not called', (tester) async {
    final songs = await gateLibrary.songs();
    final at = songs.indexWhere((s) => s.playable);
    final (rig, actions) = await _pump(tester, (_) => const SongsScreen());
    await _to(tester, rig, at);
    rig.press(WheelButton.centre);
    await settle(tester);
    expect(actions.calls, isEmpty);
    expect(rig.player.state.current?.id, songs[at].id);
    expect(
      rig.container.read(shellProvider).top?.name,
      ShellDestination.nowPlaying.name,
    );
  });

  testWidgets('a song that cannot play has no menu: Select stays a plain '
      'press', (tester) async {
    final songs = await gateLibrary.songs();
    final at = songs.indexWhere((s) => !s.playable);
    expect(at, isNonNegative, reason: 'the gate library has one');
    final (rig, _) = await _pump(tester, (_) => const SongsScreen());
    await _to(tester, rig, at);
    expect(rig.bus.holdMs.containsKey(WheelButton.centre), isFalse);
  });

  testWidgets('Add to On-The-Go adds the song to On-The-Go, not to the '
      'queue, and the row flashes with a tick', (tester) async {
    final songs = await gateLibrary.songs();
    final first = songs.firstWhere((s) => s.playable);
    final playlists = PlaylistRig(songs);
    final actions = FakeQueueActions();
    final rig = await pumpShell(
      tester,
      home: (_) => const SongsScreen(),
      overrides: [
        queueActionsProvider.overrideWithValue(actions),
        ...playlists.overrides,
      ],
    );
    await _to(tester, rig, songs.indexOf(first));
    await _hold(tester, rig);
    await _choose(tester, rig, 2);
    expect(actions.calls, isEmpty);
    expect(playlists.store.otgPaths(), [gatePath(first)]);
    expect(_menuOpen(), isFalse);
    expect(_barOf(tester, first.title), RowSelection.flash);
    await tester.pump(rowFlashHold);
  });

  testWidgets('an album: Add to Queue gives its songs in album order', (
    tester,
  ) async {
    final albums = await gateLibrary.albums();
    final album = albums.first;
    final detail = await gateLibrary.album(album.id);
    final (rig, actions) = await _pump(tester, (_) => const AlbumsScreen());
    await _hold(tester, rig);
    await _choose(tester, rig, 1);
    expect(actions.calls, ['addToQueue']);
    expect(actions.given.single, [for (final s in detail!.songs) s.id]);
    expect(_barOf(tester, album.title), RowSelection.flash);
  });

  testWidgets('a compilation: the row has the menu', (tester) async {
    final comps = await gateLibrary.compilations();
    expect(comps, isNotEmpty);
    final detail = await gateLibrary.album(comps.first.id);
    final (rig, actions) = await _pump(
      tester,
      (_) => const CompilationsScreen(),
    );
    await _hold(tester, rig);
    await _choose(tester, rig, 0);
    expect(actions.given.single, [for (final s in detail!.songs) s.id]);
  });

  testWidgets('an artist: Play Next gives all their songs', (tester) async {
    final artists = await gateLibrary.artists();
    final songs = await gateLibrary.songsOfArtist(artists.first.id);
    final (rig, actions) = await _pump(tester, (_) => const ArtistsScreen());
    await _hold(tester, rig);
    await _choose(tester, rig, 0);
    expect(actions.calls, ['playNext']);
    expect(actions.given.single, [for (final s in songs) s.id]);
  });

  testWidgets('a genre: Add to Queue gives all its songs', (tester) async {
    final genres = await gateLibrary.genres();
    final songs = await gateLibrary.songsOfGenre(genres.first.id);
    final (rig, actions) = await _pump(tester, (_) => const GenresScreen());
    await _hold(tester, rig);
    await _choose(tester, rig, 1);
    expect(actions.calls, ['addToQueue']);
    expect(actions.given.single, [for (final s in songs) s.id]);
  });

  testWidgets("an artist's All Songs and album rows have the menu", (
    tester,
  ) async {
    final artist = (await gateLibrary.artists()).first;
    final songs = await gateLibrary.songsOfArtist(artist.id);
    final albums = await gateLibrary.albumsOfArtist(artist.id);
    final detail = await gateLibrary.album(albums.first.id);
    final (rig, actions) = await _pump(
      tester,
      (_) => CollectionScreen.artist(artist),
    );
    await _hold(tester, rig); // All Songs
    await _choose(tester, rig, 0);
    expect(actions.given.last, [for (final s in songs) s.id]);
    rig.step(1);
    await tester.pump(rowFlashHold);
    await _hold(tester, rig); // the first album
    await _choose(tester, rig, 0);
    expect(actions.given.last, [for (final s in detail!.songs) s.id]);
  });

  testWidgets('a queue action that fails says so in a panel; no flash', (
    tester,
  ) async {
    final songs = await gateLibrary.songs();
    final first = songs.firstWhere((s) => s.playable);
    final (rig, actions) = await _pump(tester, (_) => const SongsScreen());
    actions.failWith = StateError('engine gone');
    await _to(tester, rig, songs.indexOf(first));
    await _hold(tester, rig);
    await _choose(tester, rig, 0);
    expect(rig.container.read(shellProvider).panel?.title, "Can't add");
    expect(_barOf(tester, first.title), RowSelection.selected);
  });

  testWidgets('an edit the engine gave up on (QueueEditGaveUp) says nothing '
      'and does not flash', (tester) async {
    final songs = await gateLibrary.songs();
    final first = songs.firstWhere((s) => s.playable);
    final (rig, actions) = await _pump(
      tester,
      (_) => const SongsScreen(),
      playing: playingState(songs.lastWhere((s) => s.playable)),
    );
    actions.failWith = const QueueEditGaveUp();
    await _to(tester, rig, songs.indexOf(first));
    await _hold(tester, rig);
    await _choose(tester, rig, 1);
    expect(actions.calls, ['addToQueue']);
    expect(rig.container.read(shellProvider).panel, isNull);
    expect(_menuOpen(), isFalse);
    expect(_barOf(tester, first.title), RowSelection.selected);
    expect(rig.container.read(shellProvider).pages, hasLength(1));
  });

  testWidgets('after a Stop the queue is kept: Play Next joins it and Now '
      'Playing does not open', (tester) async {
    final songs = await gateLibrary.songs();
    final first = songs.firstWhere((s) => s.playable);
    final (rig, actions) = await _pump(tester, (_) => const SongsScreen());
    actions.hasQueue = true; // stopped, nothing playing, the queue kept
    await _to(tester, rig, songs.indexOf(first));
    await _hold(tester, rig);
    await _choose(tester, rig, 0);
    expect(actions.calls, ['playNext']);
    expect(rig.container.read(shellProvider).pages, hasLength(1));
  });
}

/// The gate library with [unplayable] songs greyed.
class _GreyedLibrary implements LibraryView {
  _GreyedLibrary(this._base, this.unplayable);

  final LibraryView _base;
  final Set<String> unplayable;

  Song _grey(Song s) => unplayable.contains(s.id)
      ? Song(
          id: s.id,
          title: s.title,
          artist: s.artist,
          album: s.album,
          albumId: s.albumId,
          uri: s.uri,
          track: s.track,
          disc: s.disc,
          duration: s.duration,
          genre: s.genre,
          unplayableReason: 'Damaged file',
          sortLetter: s.sortLetter,
          art: s.art,
        )
      : s;

  List<Song> _all(List<Song> l) => [for (final s in l) _grey(s)];

  @override
  Future<AlbumDetail?> album(String albumId) async {
    final d = await _base.album(albumId);
    if (d == null) return null;
    return AlbumDetail(
      album: d.album,
      discs: [
        for (final disc in d.discs)
          Disc(number: disc.number, songs: _all(disc.songs)),
      ],
    );
  }

  @override
  Future<List<Song>> songs() async => _all(await _base.songs());

  @override
  Future<Song?> song(String songId) async {
    final s = await _base.song(songId);
    return s == null ? null : _grey(s);
  }

  @override
  Future<List<Album>> albums() => _base.albums();

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}
