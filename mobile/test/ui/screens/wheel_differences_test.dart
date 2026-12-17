// SPDX-License-Identifier: MPL-2.0

// The wheel differences from the device left open after P5-B, each fixed to
// the firmware:
//
// - Cover Flow's keys (`lib_button` in app/ui/ui_library.c): Play/Pause
//   plays the centred album (`flow_play`), Right on the Albums list opens
//   Cover Flow on its selection (`flow_toggle`, `flow_update`), Left or
//   Right leaves it for the list, on the album centred.
// - Select on an empty library list: the firmware's heading for it
//   (`empty_heading`), and Select opens where music is added
//   (`select_row`: `if (s->info.count == 0)`); an empty list shows no count
//   (`set_count_left`).
// - A genre lists its artists (lib_view.c LVW_GENRE), each opening the
//   artist's own screen.
// - Settings: a row that changes in place ticks after the change
//   (ui_settings.c `toggled()`), so turning Haptics off is silent.

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neupod/app/providers.dart';
import 'package:neupod/domain/library_view/library_view.dart';
import 'package:neupod/domain/wheel/feedback_ports.dart';
import 'package:neupod/domain/wheel/wheel_events.dart';
import 'package:neupod/ui/components/list_row.dart';
import 'package:neupod/ui/screens/browse/albums_screen.dart';
import 'package:neupod/ui/screens/browse/collection_screen.dart';
import 'package:neupod/ui/screens/browse/compilations_screen.dart';
import 'package:neupod/ui/screens/browse/cover_flow_screen.dart';
import 'package:neupod/ui/screens/browse/genres_screen.dart';
import 'package:neupod/ui/screens/browse/library_screen.dart';
import 'package:neupod/ui/screens/browse/settings_screen.dart';
import 'package:neupod/ui/screens/now_playing/now_playing_screen.dart';
import 'package:neupod/ui/screens/shell/shell_frame.dart';
import 'package:neupod/ui/screens/shell/shell_state.dart';
import 'package:neupod/ui/screens/shell/stand_in_screen.dart';

import '../../fakes/fake_folder_access.dart';
import 'screens_harness.dart';

/// The selected row's title on the list on top.
String _selected(WidgetTester tester) => tester
    .widgetList<NeupodRow>(find.byType(NeupodRow))
    .firstWhere((r) => r.selection != RowSelection.none)
    .title;

String? _slot(WidgetTester tester) =>
    tester.widget<ShellFrame>(find.byType(ShellFrame).last).context;

Future<void> _press(WidgetTester tester, ShellRig rig, WheelButton b) async {
  rig.press(b);
  await settle(tester);
}

/// A library with nothing in it.
class _Empty implements LibraryView {
  @override
  dynamic noSuchMethod(Invocation invocation) => Future.value(const <Never>[]);
}

void main() {
  group('Cover Flow', () {
    testWidgets('Right on the Albums list opens it on the selection; Right '
        'leaves it for the list, on the album centred', (tester) async {
      final albums = await gateLibrary.albums();
      final rig = await pumpShell(tester, home: (_) => const AlbumsScreen());
      rig.step(2);
      await settle(tester);
      expect(_selected(tester), albums[2].title);
      await _press(tester, rig, WheelButton.next);
      expect(find.byType(CoverFlowScreen), findsOneWidget);
      expect(
        rig.bus.semantics.value.value,
        startsWith('${albums[2].title}, '),
        reason: 'it starts on the selection',
      );
      rig.step(1);
      await settle(tester);
      await _press(tester, rig, WheelButton.next);
      expect(find.byType(CoverFlowScreen), findsNothing);
      expect(rig.container.read(shellProvider).pages, hasLength(1));
      expect(_selected(tester), albums[3].title);
      expect(rig.player.calls, isEmpty, reason: 'Right skipped no track');
    });

    testWidgets('Left leaves it too', (tester) async {
      final albums = await gateLibrary.albums();
      final rig = await pumpShell(tester, home: (_) => const AlbumsScreen());
      await _press(tester, rig, WheelButton.next);
      rig.step(1);
      await settle(tester);
      await _press(tester, rig, WheelButton.previous);
      expect(find.byType(CoverFlowScreen), findsNothing);
      expect(_selected(tester), albums[1].title);
      expect(rig.player.calls, isEmpty);
    });

    testWidgets('opened from the Music menu, Left or Right opens the Albums '
        'list on the album centred', (tester) async {
      final albums = await gateLibrary.albums();
      final rig = await pumpShell(tester, home: (_) => const SizedBox());
      rig.container
          .read(shellProvider.notifier)
          .push(ShellPage(name: 'cf', builder: (_) => const CoverFlowScreen()));
      await settle(tester);
      rig.step(3);
      await settle(tester);
      await _press(tester, rig, WheelButton.next);
      expect(find.byType(CoverFlowScreen), findsNothing);
      expect(find.byType(AlbumsScreen), findsOneWidget);
      expect(_selected(tester), albums[3].title);
    });

    testWidgets('Play/Pause plays the centred album from its first song and '
        'opens Now Playing', (tester) async {
      final albums = await gateLibrary.albums();
      final rig = await pumpShell(
        tester,
        home: (_) => const CoverFlowScreen(initialIndex: 1),
      );
      await _press(tester, rig, WheelButton.playPause);
      await settle(tester);
      final songs = (await gateLibrary.album(albums[1].id))!.songs;
      final playable = [
        for (final s in songs)
          if (s.playable) s.id,
      ];
      expect([for (final i in rig.player.state.queue) i.id], playable);
      expect(rig.player.state.index, 0);
      expect(
        rig.container.read(shellProvider).top?.name,
        ShellDestination.nowPlaying.name,
      );
      expect(
        find.byType(StandInScreen).evaluate().isNotEmpty ||
            find.byType(NowPlayingScreen).evaluate().isNotEmpty,
        isTrue,
      );
    });
  });

  group('an empty library list', () {
    for (final (name, screen, heading) in <(String, Widget, String)>[
      ('Albums', const AlbumsScreen(), 'No albums yet'),
      ('Genres', const GenresScreen(), 'No genres yet'),
      ('Compilations', const CompilationsScreen(), 'No compilations'),
    ]) {
      testWidgets('$name: "$heading", no count; Select opens Library', (
        tester,
      ) async {
        final rig = await pumpShell(
          tester,
          home: (_) => screen,
          library: _Empty(),
          overrides: [
            folderAccessProvider.overrideWithValue(FakeFolderAccess()),
          ],
        );
        expect(find.text(heading), findsOneWidget);
        expect(find.text(addMusicHint), findsOneWidget);
        expect(_slot(tester), isNull);
        await _press(tester, rig, WheelButton.centre);
        expect(find.byType(LibraryScreen), findsOneWidget);
      });
    }

    testWidgets('Right on an empty Albums list opens no Cover Flow', (
      tester,
    ) async {
      final rig = await pumpShell(
        tester,
        home: (_) => const AlbumsScreen(),
        library: _Empty(),
      );
      await _press(tester, rig, WheelButton.next);
      expect(find.byType(CoverFlowScreen), findsNothing);
    });
  });

  testWidgets('a genre lists All Songs, then its artists; an artist opens '
      'their own screen', (tester) async {
    final genre = (await gateLibrary.genres()).first;
    final artists = await gateLibrary.artistsOfGenre(genre.id);
    expect(artists, isNotEmpty);
    final rig = await pumpShell(
      tester,
      home: (_) => CollectionScreen.genre(genre),
    );
    final rows = [
      for (final r in tester.widgetList<NeupodRow>(find.byType(NeupodRow)))
        r.title,
    ];
    expect(rows.take(1 + artists.length), [
      'All Songs',
      for (final a in artists) a.name,
    ]);
    expect(_slot(tester), '${artists.length + 1}');
    rig.step(1);
    await settle(tester);
    await _press(tester, rig, WheelButton.centre);
    expect(rig.container.read(shellProvider).top?.name, artists.first.name);
    expect(
      find.descendant(
        of: find.byType(CollectionScreen),
        matching: find.text('All Songs'),
      ),
      findsOneWidget,
    );
  });

  group('Settings', () {
    Future<ShellRig> onRow(WidgetTester tester, String title) async {
      final rig = await pumpShell(
        tester,
        home: (_) => const SettingsScreen(),
        overrides: [folderAccessProvider.overrideWithValue(FakeFolderAccess())],
      );
      for (var i = 0; i < 20 && _selected(tester) != title; i++) {
        rig.step(1);
        await settle(tester);
      }
      expect(_selected(tester), title);
      rig.haptics.played.clear();
      return rig;
    }

    for (final title in const [
      'Style',
      'Mode',
      'Click sound',
      'Gapless playback',
      'Shuffle',
      'Repeat',
      'Resume playing',
    ]) {
      testWidgets('$title ticks once when it changes', (tester) async {
        final rig = await onRow(tester, title);
        await _press(tester, rig, WheelButton.centre);
        expect(rig.haptics.played, [FeedbackKind.detent]);
      });
    }

    testWidgets('Haptics ticks after the change: turning it off is silent, '
        'turning it on ticks', (tester) async {
      final rig = await onRow(tester, 'Haptics');
      await _press(tester, rig, WheelButton.centre); // off
      expect(rig.haptics.played, isEmpty);
      await tester.pump(const Duration(milliseconds: 100));
      await _press(tester, rig, WheelButton.centre); // on
      expect(rig.haptics.played, [FeedbackKind.detent]);
    });

    testWidgets('a row that opens a screen does not tick', (tester) async {
      final rig = await onRow(tester, 'Library');
      await _press(tester, rig, WheelButton.centre);
      expect(rig.haptics.played, isEmpty);
    });
  });
}
