// SPDX-License-Identifier: MPL-2.0

// The row menu (owner decision 22: a held Select on any row) on Search's
// results and on Cover Flow's centred album.

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neupod/app/playback_providers.dart';
import 'package:neupod/domain/wheel/wheel_events.dart';
import 'package:neupod/ui/components/list_row.dart';
import 'package:neupod/ui/components/row_menu.dart';
import 'package:neupod/ui/screens/browse/cover_flow_screen.dart';
import 'package:neupod/ui/screens/search/search_screen.dart';
import 'package:neupod/ui/screens/search/search_session.dart';
import 'package:neupod/ui/screens/shell/neupod_list.dart' show rowFlashHold;
import 'package:neupod/ui/screens/shell/shell_state.dart';

import '../../fakes/fake_queue_actions.dart';
import 'screens_harness.dart';

Future<void> _hold(WidgetTester tester, ShellRig rig) async {
  rig.bus
    ..emit(const WheelButtonDown(WheelButton.centre))
    ..emit(const WheelHoldStart(WheelButton.centre))
    ..emit(const WheelButtonUp(WheelButton.centre))
    ..emit(const WheelHoldEnd(WheelButton.centre));
  for (var i = 0; i < 3; i++) {
    await tester.pump();
  }
}

Future<void> _choose(WidgetTester tester, ShellRig rig, int i) async {
  rig.step(i);
  await tester.pump();
  rig.press(WheelButton.centre);
  for (var i = 0; i < 3; i++) {
    await tester.pump();
  }
}

bool _menuOpen() => find.byType(RowMenu).evaluate().isNotEmpty;

void main() {
  group('Search results', () {
    Future<(ShellRig, FakeQueueActions)> results(
      WidgetTester tester,
      List<SearchHit> hits,
    ) async {
      final actions = FakeQueueActions()..hasQueue = true;
      final playing = (await gateLibrary.songs()).lastWhere((s) => s.playable);
      final rig = await pumpShell(
        tester,
        home: (_) => const SizedBox(),
        playing: playingState(playing),
        overrides: [
          queueActionsProvider.overrideWithValue(actions),
          searchFunctionProvider.overrideWith(
            (ref) async =>
                (String q) => q.isEmpty
                ? SearchResults.none
                : SearchResults(
                    artists: [
                      for (final h in hits)
                        if (h.kind == SearchKind.artist) h,
                    ],
                    albums: [
                      for (final h in hits)
                        if (h.kind == SearchKind.album) h,
                    ],
                    songs: [
                      for (final h in hits)
                        if (h.kind == SearchKind.song) h,
                    ],
                  ),
          ),
        ],
      );
      rig.container
          .read(shellProvider.notifier)
          .push(
            ShellPage(
              name: 'search',
              builder: (_) => const SearchScreen(initialText: 'a'),
            ),
          );
      await settle(tester);
      rig.press(WheelButton.playPause); // to the results
      await tester.pump();
      return (rig, actions);
    }

    testWidgets('a held Select on a song opens the menu; Play Next gives '
        'it to the queue and the row flashes', (tester) async {
      final song = (await gateLibrary.songs()).firstWhere((s) => s.playable);
      final (rig, actions) = await results(tester, [
        SearchHit(kind: SearchKind.song, id: song.id, title: song.title),
      ]);
      expect(rig.bus.holdMs[WheelButton.centre], 500);
      await _hold(tester, rig);
      expect(_menuOpen(), isTrue);
      await _choose(tester, rig, 0);
      expect(actions.calls, ['playNext']);
      expect(actions.given.single, [song.id]);
      final row = tester.widget<NeupodRow>(
        find.byWidgetPredicate((w) => w is NeupodRow && w.title == song.title),
      );
      expect(row.selection, RowSelection.flash);
      await tester.pump(rowFlashHold);
    });

    testWidgets('an album hit gives its songs; Menu cancels', (tester) async {
      final album = (await gateLibrary.albums()).first;
      final detail = (await gateLibrary.album(album.id))!;
      final (rig, actions) = await results(tester, [
        SearchHit(kind: SearchKind.album, id: album.id, title: album.title),
      ]);
      await _hold(tester, rig);
      rig.press(WheelButton.menu);
      await tester.pump();
      expect(_menuOpen(), isFalse);
      expect(find.byType(SearchScreen), findsOneWidget);
      await _hold(tester, rig);
      await _choose(tester, rig, 1);
      expect(actions.calls, ['addToQueue']);
      expect(actions.given.single, [for (final s in detail.songs) s.id]);
      await tester.pump(rowFlashHold);
    });

    testWidgets('a song that cannot play has no hold', (tester) async {
      final song = (await gateLibrary.songs()).firstWhere((s) => s.playable);
      final (rig, _) = await results(tester, [
        SearchHit(
          kind: SearchKind.song,
          id: song.id,
          title: song.title,
          reason: 'Damaged file',
        ),
      ]);
      expect(rig.bus.holdMs.containsKey(WheelButton.centre), isFalse);
    });

    testWidgets('typing holds no Select', (tester) async {
      final actions = FakeQueueActions();
      final rig = await pumpShell(
        tester,
        home: (_) => const SizedBox(),
        overrides: [queueActionsProvider.overrideWithValue(actions)],
      );
      rig.container
          .read(shellProvider.notifier)
          .push(ShellPage(name: 's', builder: (_) => const SearchScreen()));
      await settle(tester);
      expect(rig.bus.holdMs.containsKey(WheelButton.centre), isFalse);
    });
  });

  testWidgets("Cover Flow: a held Select opens the centred album's menu", (
    tester,
  ) async {
    final albums = await gateLibrary.albums();
    final detail = (await gateLibrary.album(albums.first.id))!;
    final actions = FakeQueueActions()..hasQueue = true;
    final rig = await pumpShell(
      tester,
      home: (_) => const CoverFlowScreen(),
      playing: playingState(detail.songs.first),
      overrides: [queueActionsProvider.overrideWithValue(actions)],
    );
    expect(rig.bus.holdMs[WheelButton.centre], 500);
    await _hold(tester, rig);
    expect(_menuOpen(), isTrue);
    expect(find.text(albums.first.title), findsWidgets);
    await _choose(tester, rig, 1);
    expect(actions.calls, ['addToQueue']);
    expect(actions.given.single, [for (final s in detail.songs) s.id]);
    expect(_menuOpen(), isFalse);
    // A short Select still opens the album.
    rig.press(WheelButton.centre);
    await settle(tester);
    expect(rig.container.read(shellProvider).pages, hasLength(2));
  });
}
