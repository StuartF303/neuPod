// SPDX-License-Identifier: MPL-2.0

// The browse rows' hold menu (owner decision 22): holding Select on a song,
// album, artist, genre, compilation or All Songs row opens Play Next, Add to
// Queue and Add to On-The-Go (greyed until On-The-Go is built); the first
// two give the row's songs to the queue actions; a short Select still does
// what it did.

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neupod/app/playback_providers.dart';
import 'package:neupod/domain/library_view/library_view.dart';
import 'package:neupod/domain/playback/queue_actions.dart';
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

import 'screens_harness.dart';

/// Records the queue actions the menu calls.
class FakeQueueActions implements QueueActions {
  final List<String> calls = [];
  final List<List<String>> given = [];
  Object? failWith;

  Future<void> _record(String name, List<Song> songs) async {
    calls.add(name);
    given.add([for (final s in songs) s.id]);
    final e = failWith;
    if (e != null) throw e;
  }

  @override
  Future<void> playNext(List<Song> songs) => _record('playNext', songs);

  @override
  Future<void> addToQueue(List<Song> songs) => _record('addToQueue', songs);

  @override
  Future<void> move(int entryId, int toIndex) async =>
      calls.add('move($entryId, $toIndex)');

  @override
  Future<void> remove(int entryId) async => calls.add('remove($entryId)');

  @override
  Future<void> clearAfterCurrent() async => calls.add('clearAfterCurrent');

  @override
  UpNext get upNext => UpNext.empty;

  @override
  Stream<UpNext> get upNextChanges => Stream.value(UpNext.empty);
}

Future<(ShellRig, FakeQueueActions)> _pump(
  WidgetTester tester,
  WidgetBuilder home,
) async {
  final actions = FakeQueueActions();
  final rig = await pumpShell(
    tester,
    home: home,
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
  await tester.pump();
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
  testWidgets('a song: Play Next gives the song to the queue and the row '
      'flashes with a tick', (tester) async {
    final songs = await gateLibrary.songs();
    final first = songs.firstWhere((s) => s.playable);
    final at = songs.indexOf(first);
    final (rig, actions) = await _pump(tester, (_) => const SongsScreen());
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

  testWidgets('Add to On-The-Go is greyed and does nothing', (tester) async {
    final (rig, actions) = await _pump(tester, (_) => const SongsScreen());
    final songs = await gateLibrary.songs();
    await _to(tester, rig, songs.indexWhere((s) => s.playable));
    await _hold(tester, rig);
    final otg = tester.widget<NeupodRow>(
      find.descendant(
        of: find.byType(RowMenu),
        matching: find.byWidgetPredicate(
          (w) => w is NeupodRow && w.title == 'Add to On-The-Go',
        ),
      ),
    );
    expect(otg.greyed, isTrue);
    await _choose(tester, rig, 2);
    expect(actions.calls, isEmpty);
    expect(_menuOpen(), isTrue);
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
}
