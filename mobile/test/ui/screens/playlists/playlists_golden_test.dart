// SPDX-License-Identifier: MPL-2.0

// Goldens of Music > Playlists (app/ui/ui_playlists.c): the list of lists,
// On-The-Go with a greyed song and its last rows, On-The-Go empty (the
// device's pane), a named playlist with a song picked up to move, and the
// name entry, in Classic Light and Modern Dark at the standard and largest
// text. Made and compared in CI only (flutter_test_config.dart).

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neupod/domain/library_view/library_view.dart';
import 'package:neupod/domain/playlists/playlist.dart';
import 'package:neupod/domain/wheel/wheel_events.dart';
import 'package:neupod/ui/screens/playlists/playlist_name_screen.dart';
import 'package:neupod/ui/screens/playlists/playlist_screen.dart';
import 'package:neupod/ui/screens/playlists/playlists_screen.dart';
import 'package:neupod/ui/style/neupod_style.dart';
import 'package:neupod/ui/style/text_tier.dart';

import '../../../fakes/fake_playlists.dart';
import '../../components/golden_harness.dart';
import '../screens_harness.dart';

void main() {
  late List<Song> playable;
  late Song greyed;

  setUpAll(() async {
    final songs = await gateLibrary.songs();
    playable = songs.where((s) => s.playable).take(4).toList();
    greyed = songs.firstWhere((s) => !s.playable);
  });

  for (final name in designedStyles.keys) {
    final (family, dark) = name == 'modern_dark'
        ? (StyleFamily.modern, true)
        : (StyleFamily.classic, false);

    for (final (tier, scale) in const [
      (TextTier.standard, 1.0),
      (TextTier.largest, 1.4),
    ]) {
      Future<ShellRig> pump(
        WidgetTester tester,
        PlaylistRig p,
        WidgetBuilder home,
      ) => pumpShell(
        tester,
        home: home,
        family: family,
        dark: dark,
        scale: scale,
        status: mockStatus,
        overrides: p.overrides,
      );

      Future<void> golden(WidgetTester tester, String screen) =>
          expectGoldenWithShadows(
            tester,
            find.byKey(const ValueKey('device')),
            'goldens/$screen.$name.${tier.name}.png',
          );

      testWidgets('playlists, $name, ${tier.name}', (tester) async {
        await withShadows(() async {
          final p = PlaylistRig([...playable, greyed]);
          await p.playlists.addToOnTheGo([playable[0], playable[1]]);
          await p.named('Night drive', [playable[2], playable[3]]);
          await p.named('Sunday', [playable[0]]);
          await pump(tester, p, (_) => const PlaylistsScreen());
          await golden(tester, 'playlists');
        });
      });

      testWidgets('on-the-go, $name, ${tier.name}', (tester) async {
        await withShadows(() async {
          final p = PlaylistRig([...playable, greyed]);
          await p.playlists.addToOnTheGo([playable[0], greyed, playable[1]]);
          final rig = await pump(
            tester,
            p,
            (_) => const PlaylistScreen(
              list: PlaylistRef.onTheGo,
              name: 'On-The-Go',
            ),
          );
          rig.step(1); // the bar on the greyed song
          await settle(tester);
          await golden(tester, 'on_the_go');
        });
      });

      testWidgets('on-the-go empty, $name, ${tier.name}', (tester) async {
        await withShadows(() async {
          await pump(
            tester,
            PlaylistRig(playable),
            (_) => const PlaylistScreen(
              list: PlaylistRef.onTheGo,
              name: 'On-The-Go',
            ),
          );
          await golden(tester, 'on_the_go_empty');
        });
      });

      testWidgets('named playlist, moving, $name, ${tier.name}', (
        tester,
      ) async {
        await withShadows(() async {
          final p = PlaylistRig(playable);
          final ref = await p.named('Night drive', [...playable]);
          final rig = await pump(
            tester,
            p,
            (_) => PlaylistScreen(list: ref, name: 'Night drive'),
          );
          rig.bus
            ..emit(const WheelButtonDown(WheelButton.centre))
            ..emit(const WheelHoldStart(WheelButton.centre))
            ..emit(const WheelButtonUp(WheelButton.centre))
            ..emit(const WheelHoldEnd(WheelButton.centre));
          await settle(tester);
          rig.step(3); // Move
          await settle(tester);
          rig.press(WheelButton.centre);
          await settle(tester);
          rig.step(1); // the song one down
          await settle(tester);
          await golden(tester, 'playlist_moving');
        });
      });

      testWidgets('playlist name, $name, ${tier.name}', (tester) async {
        await withShadows(() async {
          await pump(
            tester,
            PlaylistRig(playable),
            (_) => PlaylistNameScreen(
              title: 'Save as',
              initial: 'Night drive',
              onDone: (_) async => PlaylistStatus.ok,
            ),
          );
          await golden(tester, 'playlist_name');
        });
      });
    }
  }
}
