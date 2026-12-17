// SPDX-License-Identifier: MPL-2.0

// Music > Playlists (app/ui/ui_playlists.c, app/runtime/playlist_service.c)
// over the real playlists in memory: the list of lists in the device's order
// and words, On-The-Go's gestures (Select plays from the list, a held Select
// takes a song off, Clear asks first), Save as with the wheel's text entry,
// a named playlist's rename, move, remove and delete, and import and export.

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neupod/app/playback_providers.dart';
import 'package:neupod/domain/library_view/library_view.dart';
import 'package:neupod/domain/playlists/playlist.dart';
import 'package:neupod/domain/playlists/playlist_ports.dart';
import 'package:neupod/domain/wheel/wheel_events.dart';
import 'package:neupod/ui/components/list_row.dart';
import 'package:neupod/ui/components/row_menu.dart';
import 'package:neupod/ui/components/status_bar.dart';
import 'package:neupod/ui/screens/browse/confirm_screen.dart';
import 'package:neupod/ui/screens/browse/home_screen.dart';
import 'package:neupod/ui/screens/browse/music_menu_screen.dart';
import 'package:neupod/ui/screens/playlists/playlist_name_screen.dart';
import 'package:neupod/ui/screens/playlists/playlist_pane.dart';
import 'package:neupod/ui/screens/playlists/playlist_screen.dart';
import 'package:neupod/ui/screens/playlists/playlist_words.dart';
import 'package:neupod/ui/screens/playlists/playlists_screen.dart';
import 'package:neupod/ui/screens/shell/neupod_list.dart';
import 'package:neupod/ui/screens/shell/shell_state.dart';
import 'package:neupod/ui/screens/shell/status_message.dart';

import '../../../fakes/fake_playlists.dart';
import '../../../fakes/fake_queue_actions.dart';
import '../screens_harness.dart';

late List<Song> _playable;
late Song _greyed;

Future<ShellRig> _pump(
  WidgetTester tester,
  PlaylistRig playlists,
  WidgetBuilder home, {
  FakeQueueActions? queue,
}) => pumpShell(
  tester,
  home: home,
  overrides: [
    ...playlists.overrides,
    if (queue != null) queueActionsProvider.overrideWithValue(queue),
  ],
);

Widget _otg(BuildContext _) =>
    const PlaylistScreen(list: PlaylistRef.onTheGo, name: 'On-The-Go');

/// The titles of the list's rows, top to bottom.
List<String> _titles(WidgetTester tester) => [
  for (final r in tester.widgetList<NeupodRow>(
    find.descendant(
      of: find.byType(NeupodList).last,
      matching: find.byType(NeupodRow),
    ),
  ))
    r.title,
];

NeupodRow _row(WidgetTester tester, String title) => tester.widget<NeupodRow>(
  find.descendant(
    of: find.byType(NeupodList).last,
    matching: find.byWidgetPredicate((w) => w is NeupodRow && w.title == title),
  ),
);

StatusBar _bar(WidgetTester tester) =>
    tester.widget<StatusBar>(find.byType(StatusBar).last);

Future<void> _press(WidgetTester tester, ShellRig rig, WheelButton b) async {
  rig.press(b);
  await settle(tester);
}

Future<void> _step(WidgetTester tester, ShellRig rig, int n) async {
  rig.step(n);
  await tester.pump();
}

Future<void> _hold(WidgetTester tester, ShellRig rig) async {
  rig.bus
    ..emit(const WheelButtonDown(WheelButton.centre))
    ..emit(const WheelHoldStart(WheelButton.centre))
    ..emit(const WheelButtonUp(WheelButton.centre))
    ..emit(const WheelHoldEnd(WheelButton.centre));
  await settle(tester);
}

/// Types [text] (lower-case letters) with the ring, from `a`.
Future<void> _type(WidgetTester tester, ShellRig rig, String text) async {
  var at = 0;
  for (final c in text.codeUnits) {
    final to = c - 'a'.codeUnitAt(0);
    if (to != at) rig.step(to - at);
    at = to;
    rig.press(WheelButton.centre);
    await tester.pump();
  }
  await settle(tester);
}

/// Lets a status bar message run out (its timer is the provider's).
Future<void> _quiet(WidgetTester tester) => tester.pump(statusMessageHold);

void main() {
  setUpAll(() async {
    final songs = await gateLibrary.songs();
    _playable = songs.where((s) => s.playable).take(4).toList();
    _greyed = songs.firstWhere((s) => !s.playable);
  });

  PlaylistRig rig0() => PlaylistRig([..._playable, _greyed]);

  group('the list of lists', () {
    testWidgets('Home\'s Playlists opens it', (tester) async {
      final p = rig0();
      final rig = await _pump(tester, p, (_) => const HomeScreen());
      await _step(tester, rig, 1);
      await _press(tester, rig, WheelButton.centre);
      expect(find.byType(PlaylistsScreen), findsOneWidget);
    });

    testWidgets('the Music menu\'s Playlists opens it', (tester) async {
      final p = rig0();
      final rig = await _pump(tester, p, (_) => const MusicMenuScreen());
      await _step(tester, rig, MusicItem.playlists.index);
      await _press(tester, rig, WheelButton.centre);
      expect(find.byType(PlaylistsScreen), findsOneWidget);
    });

    testWidgets('the device\'s lists in its order, then the named ones by '
        'name, each with its count; Import last', (tester) async {
      final p = rig0();
      await p.named('Zebra', [_playable[0]]);
      await p.named('alpha', [_playable[1], _playable[2]]);
      await p.playlists.addToOnTheGo([_playable[0]]);
      await _pump(tester, p, (_) => const PlaylistsScreen());
      expect(_titles(tester), [
        'On-The-Go',
        'Recently added',
        'Most played',
        'Top rated',
        'Unplayed',
        'alpha',
        'Zebra',
        importRow,
      ]);
      expect(_row(tester, 'On-The-Go').value, '1');
      expect(_row(tester, 'Recently added').value, '5');
      expect(_row(tester, 'Most played').value, '0');
      expect(_row(tester, 'Unplayed').value, '5');
      expect(_row(tester, 'alpha').value, '2');
      expect(_row(tester, 'On-The-Go').chevron, isTrue);
      expect(_bar(tester).context, '7');
    });

    testWidgets('Select opens a list, titled by its name', (tester) async {
      final p = rig0();
      await p.named('alpha', [_playable[1]]);
      final rig = await _pump(tester, p, (_) => const PlaylistsScreen());
      await _step(tester, rig, 5);
      await _press(tester, rig, WheelButton.centre);
      expect(find.byType(PlaylistScreen), findsOneWidget);
      expect(_bar(tester).title, 'alpha');
      expect(_titles(tester).first, _playable[1].title);
    });

    testWidgets('the counts are read again when the screen comes back', (
      tester,
    ) async {
      final p = rig0();
      final rig = await _pump(tester, p, (_) => const PlaylistsScreen());
      expect(_row(tester, 'On-The-Go').value, '0');
      await _press(tester, rig, WheelButton.centre); // into On-The-Go
      await p.playlists.addToOnTheGo([_playable[0], _playable[1]]);
      await _press(tester, rig, WheelButton.menu);
      expect(_row(tester, 'On-The-Go').value, '2');
    });

    testWidgets('a held Select on a list opens the row menu; its Add to '
        'On-The-Go is greyed on On-The-Go itself', (tester) async {
      final p = rig0();
      await p.playlists.addToOnTheGo([_playable[0]]);
      final rig = await _pump(tester, p, (_) => const PlaylistsScreen());
      await _hold(tester, rig);
      expect(find.byType(RowMenu), findsOneWidget);
      final otg = tester.widget<NeupodRow>(
        find.descendant(
          of: find.byType(RowMenu),
          matching: find.byWidgetPredicate(
            (w) => w is NeupodRow && w.title == 'Add to On-The-Go',
          ),
        ),
      );
      expect(otg.greyed, isTrue);
    });

    testWidgets('a named list\'s Add to On-The-Go adds its songs', (
      tester,
    ) async {
      final p = rig0();
      await p.named('alpha', [_playable[1], _playable[2]]);
      final rig = await _pump(tester, p, (_) => const PlaylistsScreen());
      await _step(tester, rig, 5);
      await _hold(tester, rig);
      await _step(tester, rig, 2);
      await _press(tester, rig, WheelButton.centre);
      expect(p.store.otgPaths(), [
        gatePath(_playable[1]),
        gatePath(_playable[2]),
      ]);
      expect(_row(tester, 'alpha').selection, RowSelection.flash);
      await tester.pump(rowFlashHold);
    });

    testWidgets('a named list\'s Play Next gives its songs to the queue', (
      tester,
    ) async {
      final p = rig0();
      await p.named('alpha', [_playable[1], _playable[2]]);
      final queue = FakeQueueActions()..hasQueue = true;
      final rig = await _pump(
        tester,
        p,
        (_) => const PlaylistsScreen(),
        queue: queue,
      );
      await _step(tester, rig, 5);
      await _hold(tester, rig);
      await _press(tester, rig, WheelButton.centre);
      expect(queue.calls, ['playNext']);
      expect(queue.given.single, [_playable[1].id, _playable[2].id]);
      await tester.pump(rowFlashHold);
    });
  });

  group('import', () {
    Future<ShellRig> importing(
      WidgetTester tester,
      PlaylistRig p,
      PickedPlaylistFile file,
    ) async {
      p.dialogs.toPick = file;
      final rig = await _pump(tester, p, (_) => const PlaylistsScreen());
      await _step(tester, rig, 5); // Import Playlist
      await _press(tester, rig, WheelButton.centre);
      return rig;
    }

    testWidgets('a picked file becomes a named playlist and opens; lines no '
        'song matches are kept, greyed, and counted in the status bar', (
      tester,
    ) async {
      final p = rig0();
      final text =
          '#EXTM3U\n${gatePath(_playable[0]).substring(1)}\n'
          'Elsewhere/Gone.flac\n';
      await importing(
        tester,
        p,
        PickedPlaylistFile(
          name: 'Night drive.m3u8',
          bytes: Uint8List.fromList(utf8.encode(text)),
        ),
      );
      expect(find.byType(PlaylistScreen), findsOneWidget);
      expect(_bar(tester).message, importUnmatched(1, 2));
      expect(_titles(tester).take(2), [_playable[0].title, 'Gone']);
      expect(_row(tester, 'Gone').disabledReason, 'Not in the library');
      expect(p.store.named.values, hasLength(1));
      await _quiet(tester);
      expect(_bar(tester).title, 'Night drive');
    });

    testWidgets('a file that is not a playlist gets a panel', (tester) async {
      final p = rig0();
      final rig = await importing(
        tester,
        p,
        PickedPlaylistFile(name: 'notes.txt', bytes: Uint8List(0)),
      );
      expect(rig.container.read(shellProvider).panel?.title, importFailedTitle);
      expect(find.text(importNotPlaylist), findsOneWidget);
      expect(p.store.named, isEmpty);
    });

    testWidgets('a file cut at the read limit gets a panel', (tester) async {
      final p = rig0();
      final rig = await importing(
        tester,
        p,
        PickedPlaylistFile(
          name: 'Long.m3u',
          bytes: Uint8List.fromList(
            utf8.encode('${gatePath(_playable[0]).substring(1)}\n'),
          ),
          cut: true,
        ),
      );
      expect(rig.container.read(shellProvider).panel?.title, importCutTitle);
      expect(p.store.named, hasLength(1));
    });

    testWidgets('a cancelled picker does nothing', (tester) async {
      final p = rig0();
      final rig = await _pump(tester, p, (_) => const PlaylistsScreen());
      await _step(tester, rig, 5);
      await _press(tester, rig, WheelButton.centre);
      expect(find.byType(PlaylistScreen), findsNothing);
      expect(rig.container.read(shellProvider).panel, isNull);
    });
  });

  group('On-The-Go', () {
    testWidgets('empty: the device\'s pane, and no Clear row', (tester) async {
      await _pump(tester, rig0(), _otg);
      expect(find.byType(PlaylistPane), findsOneWidget);
      expect(find.text('On-The-Go is empty'), findsOneWidget);
      expect(find.text('On Now Playing, press Select and'), findsOneWidget);
      expect(find.text('choose Add to On-The-Go.'), findsOneWidget);
      expect(find.text(clearOnTheGoRow), findsNothing);
    });

    testWidgets('the songs, then Save as, Export and Clear On-The-Go last; '
        'the count in the status bar', (tester) async {
      final p = rig0();
      await p.playlists.addToOnTheGo([_playable[0], _greyed, _playable[1]]);
      await _pump(tester, p, _otg);
      expect(_titles(tester), [
        _playable[0].title,
        _greyed.title,
        _playable[1].title,
        saveAsRow,
        exportRow,
        clearOnTheGoRow,
      ]);
      expect(_row(tester, _greyed.title).greyed, isTrue);
      expect(_row(tester, _playable[0].title).subtitle, _playable[0].artist);
      expect(_bar(tester).context, '3');
    });

    testWidgets('Select on a song plays the list from it, greyed songs left '
        'out', (tester) async {
      final p = rig0();
      await p.playlists.addToOnTheGo([_playable[0], _greyed, _playable[1]]);
      final rig = await _pump(tester, p, _otg);
      await _step(tester, rig, 2);
      await _press(tester, rig, WheelButton.centre);
      expect(
        [for (final q in rig.player.state.queue) q.id],
        [_playable[0].id, _playable[1].id],
      );
      expect(rig.player.state.index, 1);
      expect(
        rig.container.read(shellProvider).top?.name,
        ShellDestination.nowPlaying.name,
      );
    });

    testWidgets('Select on a greyed song plays nothing', (tester) async {
      final p = rig0();
      await p.playlists.addToOnTheGo([_greyed, _playable[0]]);
      final rig = await _pump(tester, p, _otg);
      await _press(tester, rig, WheelButton.centre);
      expect(rig.player.calls, isEmpty);
    });

    testWidgets('a held Select takes the song off; the bar flashes with a '
        'tick where it was; the queue is untouched', (tester) async {
      final p = rig0();
      await p.playlists.addToOnTheGo([_playable[0], _playable[1]]);
      final rig = await _pump(tester, p, _otg);
      expect(rig.bus.holdMs[WheelButton.centre], 500);
      await _hold(tester, rig);
      expect(p.store.otgPaths(), [gatePath(_playable[1])]);
      expect(_titles(tester).first, _playable[1].title);
      expect(_row(tester, _playable[1].title).selection, RowSelection.flash);
      expect(rig.player.calls, isEmpty);
      await tester.pump(rowFlashHold);
    });

    testWidgets('Clear On-The-Go asks first; Select clears', (tester) async {
      final p = rig0();
      await p.playlists.addToOnTheGo([_playable[0], _playable[1]]);
      final rig = await _pump(tester, p, _otg);
      await _step(tester, rig, 4);
      await _press(tester, rig, WheelButton.centre);
      final q = tester.widget<ConfirmScreen>(find.byType(ConfirmScreen));
      expect(q.head, 'Clear On-The-Go?');
      expect(q.sub, '2 songs come off the list.');
      expect((q.yesWord, q.noWord), ('Clear', 'Keep'));
      expect(p.store.otgPaths(), hasLength(2));
      await _press(tester, rig, WheelButton.centre);
      expect(p.store.otgPaths(), isEmpty);
      expect(find.text('On-The-Go is empty'), findsOneWidget);
      expect(_bar(tester).message, onTheGoCleared);
      await _quiet(tester);
    });

    testWidgets('Clear On-The-Go: Menu keeps it', (tester) async {
      final p = rig0();
      await p.playlists.addToOnTheGo([_playable[0]]);
      final rig = await _pump(tester, p, _otg);
      await _step(tester, rig, 3);
      await _press(tester, rig, WheelButton.centre);
      expect(find.byType(ConfirmScreen), findsOneWidget);
      expect(find.text('1 song come off the list.'), findsOneWidget);
      await _press(tester, rig, WheelButton.menu);
      expect(find.byType(ConfirmScreen), findsNothing);
      expect(p.store.otgPaths(), [gatePath(_playable[0])]);
    });

    testWidgets('Save as: the name is typed with the wheel; Play/Pause makes '
        'the named playlist and On-The-Go keeps its songs', (tester) async {
      final p = rig0();
      await p.playlists.addToOnTheGo([_playable[0], _playable[1]]);
      final rig = await _pump(tester, p, _otg);
      await _step(tester, rig, 2);
      await _press(tester, rig, WheelButton.centre);
      expect(find.byType(PlaylistNameScreen), findsOneWidget);
      expect(_bar(tester).title, saveAsTitle);
      await _type(tester, rig, 'mix');
      await _press(tester, rig, WheelButton.playPause);
      expect(find.byType(PlaylistNameScreen), findsNothing);
      final saved = p.store.read(p.store.named.keys.single);
      expect(saved.name, 'mix');
      expect(saved.paths, [gatePath(_playable[0]), gatePath(_playable[1])]);
      expect(p.store.otgPaths(), hasLength(2));
      expect(_row(tester, saveAsRow).selection, RowSelection.flash);
      await tester.pump(rowFlashHold);
    });

    testWidgets('Save as: an empty name, or one another playlist has, stays '
        'on the entry with the reason in the status bar', (tester) async {
      final p = rig0();
      await p.named('mix', [_playable[2]]);
      await p.playlists.addToOnTheGo([_playable[0]]);
      final rig = await _pump(tester, p, _otg);
      await _step(tester, rig, 1);
      await _press(tester, rig, WheelButton.centre);
      await _press(tester, rig, WheelButton.playPause);
      expect(find.byType(PlaylistNameScreen), findsOneWidget);
      expect(_bar(tester).message, PlaylistStatus.emptyName.text);
      await _type(tester, rig, 'mix');
      await _press(tester, rig, WheelButton.playPause);
      expect(find.byType(PlaylistNameScreen), findsOneWidget);
      expect(_bar(tester).message, PlaylistStatus.nameTaken.text);
      expect(p.store.named, hasLength(1));
      await _quiet(tester);
    });

    testWidgets('Save as: Menu on an empty field leaves and saves nothing', (
      tester,
    ) async {
      final p = rig0();
      await p.playlists.addToOnTheGo([_playable[0]]);
      final rig = await _pump(tester, p, _otg);
      await _step(tester, rig, 1);
      await _press(tester, rig, WheelButton.centre);
      await _press(tester, rig, WheelButton.menu);
      expect(find.byType(PlaylistNameScreen), findsNothing);
      expect(p.store.named, isEmpty);
    });

    testWidgets('Export hands the list to the save dialog as a .m3u8 file, '
        'and the row flashes with a tick', (tester) async {
      final p = rig0();
      await p.playlists.addToOnTheGo([_playable[0]]);
      final rig = await _pump(tester, p, _otg);
      await _step(tester, rig, 2);
      await _press(tester, rig, WheelButton.centre);
      expect(p.dialogs.exportedName, 'On-The-Go.m3u8');
      expect(
        p.dialogs.exportedText,
        contains(gatePath(_playable[0]).substring(1)),
      );
      expect(_row(tester, exportRow).selection, RowSelection.flash);
      await tester.pump(rowFlashHold);
    });

    testWidgets('a cancelled export says nothing', (tester) async {
      final p = rig0()..dialogs.save = false;
      await p.playlists.addToOnTheGo([_playable[0]]);
      final rig = await _pump(tester, p, _otg);
      await _step(tester, rig, 2);
      await _press(tester, rig, WheelButton.centre);
      expect(_row(tester, exportRow).selection, RowSelection.selected);
      expect(rig.container.read(shellProvider).panel, isNull);
    });
  });

  group('a named playlist', () {
    Future<(ShellRig, PlaylistRef)> named(
      WidgetTester tester,
      PlaylistRig p, {
      FakeQueueActions? queue,
    }) async {
      final ref = await p.named('alpha', [_playable[0], _playable[1]]);
      final rig = await _pump(
        tester,
        p,
        (_) => const PlaylistsScreen(),
        queue: queue,
      );
      await _step(tester, rig, 5);
      await _press(tester, rig, WheelButton.centre);
      return (rig, ref);
    }

    List<String> paths(PlaylistRig p, PlaylistRef ref) =>
        p.store.read(ref.id!).paths;

    testWidgets('the songs, then Rename, Export and Delete', (tester) async {
      await named(tester, rig0());
      expect(_titles(tester), [
        _playable[0].title,
        _playable[1].title,
        renameRow,
        exportRow,
        deleteRow,
      ]);
    });

    testWidgets('a held Select opens Play Next, Add to Queue, Add to '
        'On-The-Go, Move and Remove; Play Next gives the song to the queue', (
      tester,
    ) async {
      final queue = FakeQueueActions()..hasQueue = true;
      final (rig, _) = await named(tester, rig0(), queue: queue);
      await _hold(tester, rig);
      final menu = [
        for (final r in tester.widgetList<NeupodRow>(
          find.descendant(
            of: find.byType(RowMenu),
            matching: find.byType(NeupodRow),
          ),
        ))
          r.title,
      ];
      expect(menu, [
        'Play Next',
        'Add to Queue',
        'Add to On-The-Go',
        'Move',
        'Remove',
      ]);
      await _press(tester, rig, WheelButton.centre);
      expect(queue.calls, ['playNext']);
      expect(queue.given.single, [_playable[0].id]);
      await tester.pump(rowFlashHold);
    });

    testWidgets('Move: the wheel moves the song, Select drops it, and the '
        'new order is kept', (tester) async {
      final p = rig0();
      final (rig, ref) = await named(tester, p);
      await _hold(tester, rig);
      await _step(tester, rig, 3); // Move
      await _press(tester, rig, WheelButton.centre);
      await _step(tester, rig, 1);
      await _press(tester, rig, WheelButton.centre);
      expect(paths(p, ref), [gatePath(_playable[1]), gatePath(_playable[0])]);
      expect(_titles(tester).take(2), [_playable[1].title, _playable[0].title]);
    });

    testWidgets('Move: Menu puts it back', (tester) async {
      final p = rig0();
      final (rig, ref) = await named(tester, p);
      await _hold(tester, rig);
      await _step(tester, rig, 3);
      await _press(tester, rig, WheelButton.centre);
      await _step(tester, rig, 1);
      await _press(tester, rig, WheelButton.menu);
      expect(paths(p, ref), [gatePath(_playable[0]), gatePath(_playable[1])]);
      expect(find.byType(PlaylistScreen), findsOneWidget);
    });

    testWidgets('Remove takes the song off', (tester) async {
      final p = rig0();
      final (rig, ref) = await named(tester, p);
      await _hold(tester, rig);
      await _step(tester, rig, 4);
      await _press(tester, rig, WheelButton.centre);
      expect(paths(p, ref), [gatePath(_playable[1])]);
    });

    testWidgets('Rename: the name is typed with the wheel from the old one', (
      tester,
    ) async {
      final p = rig0();
      final (rig, ref) = await named(tester, p);
      await _step(tester, rig, 2);
      await _press(tester, rig, WheelButton.centre);
      expect(_bar(tester).title, renameTitle);
      await _type(tester, rig, 'b');
      await _press(tester, rig, WheelButton.playPause);
      expect(p.store.read(ref.id!).name, 'alphab');
      expect(_bar(tester).title, 'alphab');
    });

    testWidgets('Delete asks first, then deletes and goes back', (
      tester,
    ) async {
      final p = rig0();
      final (rig, _) = await named(tester, p);
      await _step(tester, rig, 4);
      await _press(tester, rig, WheelButton.centre);
      final q = tester.widget<ConfirmScreen>(find.byType(ConfirmScreen));
      expect(q.head, deleteHead);
      expect(q.sub, deleteSub('alpha'));
      expect((q.yesWord, q.noWord), ('Delete', 'Keep'));
      await _press(tester, rig, WheelButton.centre);
      expect(p.store.named, isEmpty);
      expect(rig.container.read(shellProvider).panel, isNull);
      expect(find.byType(PlaylistsScreen), findsOneWidget);
      expect(find.byType(PlaylistScreen), findsNothing);
      expect(_titles(tester), isNot(contains('alpha')));
    });

    testWidgets('Delete: Menu keeps it', (tester) async {
      final p = rig0();
      final (rig, _) = await named(tester, p);
      await _step(tester, rig, 4);
      await _press(tester, rig, WheelButton.centre);
      await _press(tester, rig, WheelButton.menu);
      expect(p.store.named, hasLength(1));
      expect(find.byType(PlaylistScreen), findsOneWidget);
    });

    testWidgets('emptied: the heading, then Rename and Delete', (tester) async {
      final p = rig0();
      final (rig, _) = await named(tester, p);
      for (var i = 0; i < 2; i++) {
        await _hold(tester, rig);
        await _step(tester, rig, 4);
        await _press(tester, rig, WheelButton.centre);
      }
      expect(_titles(tester), ['This playlist is empty', renameRow, deleteRow]);
    });
  });

  group('a smart list', () {
    testWidgets('Most played: the artist and the plays on the second line', (
      tester,
    ) async {
      final p = rig0();
      p.library.statList.add(
        TrackStat(path: gatePath(_playable[0]), size: 1000, plays: 3),
      );
      await _pump(
        tester,
        p,
        (_) => const PlaylistScreen(
          list: PlaylistRef(PlaylistKind.mostPlayed),
          name: 'Most played',
        ),
      );
      expect(
        _row(tester, _playable[0].title).subtitle,
        '${_playable[0].artist} · 3 plays',
      );
      expect(_titles(tester).last, exportRow);
    });

    testWidgets('Top rated, empty: the device\'s pane', (tester) async {
      await _pump(
        tester,
        rig0(),
        (_) => const PlaylistScreen(
          list: PlaylistRef(PlaylistKind.topRated),
          name: 'Top rated',
        ),
      );
      expect(find.text('No rated songs yet'), findsOneWidget);
      expect(find.text('four stars or more are listed here.'), findsOneWidget);
      expect(find.text(emptyKeys), findsOneWidget);
    });
  });
}
