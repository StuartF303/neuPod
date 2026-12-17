// SPDX-License-Identifier: MPL-2.0

// Now Playing's page 2 as the firmware's (`p2_row_t` in
// app/ui/ui_nowplaying.c: Shuffle, Repeat, Gapless, Add to On-The-Go, Go to
// album, Go to artist) after the Rating row (owner decision 13), with Up
// Next last (owner decision 22).

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neupod/app/playback_providers.dart';
import 'package:neupod/domain/library_view/library_view.dart';
import 'package:neupod/domain/wheel/wheel_events.dart';
import 'package:neupod/ui/components/list_row.dart';
import 'package:neupod/ui/device/system_volume.dart';
import 'package:neupod/ui/screens/browse/album_screen.dart';
import 'package:neupod/ui/screens/browse/collection_screen.dart';
import 'package:neupod/ui/screens/now_playing/now_playing_screen.dart';
import 'package:neupod/ui/screens/now_playing/now_playing_view.dart';
import 'package:neupod/ui/screens/shell/shell_state.dart';
import 'package:neupod/ui/screens/shell/stand_in_screen.dart';

import '../screens_harness.dart';
import '../screens_test_support.dart';

/// Now Playing over a stand-in Home with [song] loaded, on page 2.
Future<ShellRig> _page2(WidgetTester tester, Song song) async {
  final rig = await pumpShell(
    tester,
    home: (_) => const SizedBox(),
    playing: playingState(song),
    overrides: [systemVolumeProvider.overrideWithValue(RecordingVolume())],
  );
  rig.container
      .read(shellProvider.notifier)
      .push(ShellPage(name: 'np', builder: (_) => const NowPlayingScreen()));
  await settle(tester);
  rig.press(WheelButton.centre); // page 2
  await settle(tester);
  return rig;
}

NowPlayingView _view(WidgetTester tester) =>
    tester.widget<NowPlayingView>(find.byType(NowPlayingView));

NeupodRow _row(WidgetTester tester, String title) => tester.widget<NeupodRow>(
  find.byWidgetPredicate((w) => w is NeupodRow && w.title == title),
);

Future<void> _select(WidgetTester tester, ShellRig rig, Page2Row row) async {
  rig.step(row.index - _view(tester).page2Focus.index);
  await tester.pump();
  rig.press(WheelButton.centre);
  await settle(tester);
}

void main() {
  test('the rows and their order', () {
    expect(
      [for (final r in Page2Row.values) r.title],
      [
        'Rating',
        'Shuffle',
        'Repeat',
        'Gapless',
        'Add to On-The-Go',
        'Go to album',
        'Go to artist',
        'Up Next',
      ],
    );
  });

  testWidgets('page 2 draws every row in order, with the values', (
    tester,
  ) async {
    final song = (await gateLibrary.songs()).firstWhere((s) => s.playable);
    await _page2(tester, song);
    expect(_view(tester).mode, NowPlayingMode.page2);
    final titles = [
      for (final r in tester.widgetList<NeupodRow>(find.byType(NeupodRow)))
        r.title,
    ];
    // The Rating row's title is its own; the rest are the enum's.
    expect(titles.skip(1).take(4), [
      'Shuffle',
      'Repeat',
      'Gapless',
      'Add to On-The-Go',
    ]);
    expect(_row(tester, 'Gapless').value, 'On'); // the firmware's default
    expect(_row(tester, 'Add to On-The-Go').greyed, isFalse);
    expect(_row(tester, 'Up Next').chevron, isTrue);
  });

  testWidgets('Gapless goes through the queue controller and is shown', (
    tester,
  ) async {
    final song = (await gateLibrary.songs()).firstWhere((s) => s.playable);
    final rig = await _page2(tester, song);
    await _select(tester, rig, Page2Row.gapless);
    final controller = rig.container.read(queueControllerProvider);
    expect(controller.modes.gapless, isFalse);
    expect(_view(tester).data.gapless, isFalse);
    expect(_row(tester, 'Gapless').value, 'Off');
    await _select(tester, rig, Page2Row.gapless);
    expect(controller.modes.gapless, isTrue);
  });

  testWidgets("Go to album opens the song's album; Go to artist its artist", (
    tester,
  ) async {
    final albums = await gateLibrary.albums();
    final album = albums.firstWhere((a) => !a.compilation);
    final song = (await gateLibrary.album(album.id))!.songs.first;
    final rig = await _page2(tester, song);
    expect(_row(tester, 'Go to album').greyed, isFalse);
    expect(_row(tester, 'Go to artist').greyed, isFalse);
    await _select(tester, rig, Page2Row.goToAlbum);
    expect(
      tester.widget<AlbumScreen>(find.byType(AlbumScreen)).albumId,
      album.id,
    );
    rig.press(WheelButton.menu);
    await settle(tester);
    await _select(tester, rig, Page2Row.goToArtist);
    expect(find.byType(CollectionScreen), findsOneWidget);
    expect(rig.container.read(shellProvider).top?.name, album.artist);
  });

  testWidgets('a compilation song: Go to artist is greyed and does nothing', (
    tester,
  ) async {
    final comp = (await gateLibrary.compilations()).first;
    final song = (await gateLibrary.album(comp.id))!.songs.first;
    final rig = await _page2(tester, song);
    expect(_row(tester, 'Go to album').greyed, isFalse);
    expect(_row(tester, 'Go to artist').greyed, isTrue);
    rig.step(Page2Row.goToArtist.index);
    await tester.pump();
    // The screen reader hears that it is dimmed.
    expect(rig.bus.semantics.value.value, 'Go to artist, dimmed, 7 of 8');
    final pages = rig.container.read(shellProvider).pages.length;
    rig.press(WheelButton.centre);
    await tester.pump();
    expect(rig.container.read(shellProvider).pages, hasLength(pages));
    // The device's toast, in the status bar.
    expect(find.text(notInLibrary), findsOneWidget);
    await tester.pump(messageHold);
    expect(find.text(notInLibrary), findsNothing);
  });

  testWidgets('Shuffle reads Songs or Off, as the firmware', (tester) async {
    final song = (await gateLibrary.songs()).firstWhere((s) => s.playable);
    final rig = await _page2(tester, song);
    expect(_row(tester, 'Shuffle').value, 'Off');
    await _select(tester, rig, Page2Row.shuffle);
    expect(_row(tester, 'Shuffle').value, 'Songs');
  });

  testWidgets('two quick Selects on Gapless toggle it twice', (tester) async {
    final song = (await gateLibrary.songs()).firstWhere((s) => s.playable);
    final rig = await _page2(tester, song);
    rig.step(Page2Row.gapless.index);
    await tester.pump();
    final controller = rig.container.read(queueControllerProvider);
    rig
      ..press(WheelButton.centre)
      ..press(WheelButton.centre); // before the stream says anything
    expect(controller.modes.gapless, isTrue);
    rig.press(WheelButton.centre);
    expect(controller.modes.gapless, isFalse);
    await settle(tester);
  });

  testWidgets('Up Next opens its route: a stand-in until the screen is built', (
    tester,
  ) async {
    final song = (await gateLibrary.songs()).firstWhere((s) => s.playable);
    final rig = await _page2(tester, song);
    await _select(tester, rig, Page2Row.upNext);
    expect(
      rig.container.read(shellProvider).top?.name,
      ShellDestination.upNext.name,
    );
    expect(find.byType(StandInScreen), findsOneWidget);
    expect(find.text('Up Next'), findsWidgets);
  });

  testWidgets('the screen reader hears the row and its place of eight', (
    tester,
  ) async {
    final song = (await gateLibrary.songs()).firstWhere((s) => s.playable);
    final rig = await _page2(tester, song);
    rig.step(3);
    await tester.pump();
    expect(rig.bus.semantics.value.value, 'Gapless, 4 of 8');
  });
}
