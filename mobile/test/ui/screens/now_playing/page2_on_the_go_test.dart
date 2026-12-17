// SPDX-License-Identifier: MPL-2.0

// Now Playing page 2's Add to On-The-Go (`p2_add_otg` in
// app/ui/ui_nowplaying.c; owner decision 22): the song playing goes to
// On-The-Go and never to the queue; the row flashes with a tick; the
// device's refusals go to the status bar, a failed write to a panel.

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neupod/domain/library_view/library_view.dart';
import 'package:neupod/domain/playlists/playlist.dart';
import 'package:neupod/domain/wheel/wheel_events.dart';
import 'package:neupod/ui/components/list_row.dart';
import 'package:neupod/ui/components/status_bar.dart';
import 'package:neupod/ui/device/system_volume.dart';
import 'package:neupod/ui/screens/now_playing/now_playing_screen.dart'
    show NowPlayingScreen, messageHold;
import 'package:neupod/ui/screens/now_playing/now_playing_view.dart';
import 'package:neupod/ui/screens/playlists/on_the_go_add.dart';
import 'package:neupod/ui/screens/shell/neupod_list.dart' show rowFlashHold;
import 'package:neupod/ui/screens/shell/shell_state.dart';

import '../../../fakes/fake_playlists.dart';
import '../screens_harness.dart';
import '../screens_test_support.dart';

Future<ShellRig> _page2(
  WidgetTester tester,
  Song song,
  PlaylistRig playlists,
) async {
  final rig = await pumpShell(
    tester,
    home: (_) => const SizedBox(),
    playing: playingState(song),
    overrides: [
      systemVolumeProvider.overrideWithValue(RecordingVolume()),
      ...playlists.overrides,
    ],
  );
  rig.container
      .read(shellProvider.notifier)
      .push(ShellPage(name: 'np', builder: (_) => const NowPlayingScreen()));
  await settle(tester);
  rig.press(WheelButton.centre); // page 2
  await settle(tester);
  rig.step(Page2Row.addToOnTheGo.index);
  await tester.pump();
  return rig;
}

NeupodRow _otgRow(WidgetTester tester) => tester.widget<NeupodRow>(
  find.byWidgetPredicate(
    (w) => w is NeupodRow && w.title == Page2Row.addToOnTheGo.title,
  ),
);

String? _message(WidgetTester tester) =>
    tester.widget<StatusBar>(find.byType(StatusBar)).message;

void main() {
  testWidgets('adds the song playing; the row flashes with a tick; the '
      'queue is untouched', (tester) async {
    final songs = (await gateLibrary.songs()).where((s) => s.playable);
    final song = songs.first;
    final playlists = PlaylistRig(songs.toList());
    final rig = await _page2(tester, song, playlists);
    expect(_otgRow(tester).greyed, isFalse);
    rig.press(WheelButton.centre);
    await settle(tester);
    expect(playlists.store.otgPaths(), [gatePath(song)]);
    expect(rig.player.calls, isEmpty);
    expect(_otgRow(tester).selection, RowSelection.flash);
    await tester.pump(rowFlashHold);
    expect(_otgRow(tester).selection, RowSelection.selected);
  });

  testWidgets('a song already in says Already in On-The-Go in the status '
      'bar', (tester) async {
    final songs = (await gateLibrary.songs()).where((s) => s.playable);
    final song = songs.first;
    final playlists = PlaylistRig(songs.toList());
    await playlists.playlists.addToOnTheGo([song]);
    final rig = await _page2(tester, song, playlists);
    rig.press(WheelButton.centre);
    await settle(tester);
    expect(_message(tester), 'Already in On-The-Go');
    expect(_otgRow(tester).selection, RowSelection.selected);
    expect(playlists.store.otgPaths(), [gatePath(song)]);
    await tester.pump(messageHold);
  });

  testWidgets('a song the playlists cannot find says the device\'s Can\'t '
      'add this in the status bar', (tester) async {
    final songs = (await gateLibrary.songs()).where((s) => s.playable);
    final song = songs.first;
    final playlists = PlaylistRig(songs.skip(1).toList());
    final rig = await _page2(tester, song, playlists);
    rig.press(WheelButton.centre);
    await settle(tester);
    expect(_message(tester), PlaylistStatus.bad.text);
    expect(playlists.store.otg, isNull);
    await tester.pump(messageHold);
  });

  testWidgets('a write that fails shows a panel', (tester) async {
    final songs = (await gateLibrary.songs()).where((s) => s.playable);
    final song = songs.first;
    final playlists = PlaylistRig(songs.toList());
    playlists.store.failWrites = true;
    final rig = await _page2(tester, song, playlists);
    rig.press(WheelButton.centre);
    await settle(tester);
    expect(
      rig.container.read(shellProvider).panel?.title,
      onTheGoSaveFailedTitle,
    );
    expect(find.text(onTheGoSaveFailedMessage), findsOneWidget);
  });
}
