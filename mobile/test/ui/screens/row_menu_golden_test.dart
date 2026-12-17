// SPDX-License-Identifier: MPL-2.0

// Goldens of the row menu (owner decision 22: held Select on a browse row)
// and of Now Playing's page 2 with the firmware's rows (Gapless, Add to
// On-The-Go, Go to album, Go to artist) and Up Next, in Classic Light and
// Modern Dark. Made and compared in CI only (flutter_test_config.dart).

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neupod/app/playback_providers.dart';
import 'package:neupod/domain/library_view/library_view.dart';
import 'package:neupod/domain/playback/queue_actions.dart';
import 'package:neupod/domain/wheel/wheel_events.dart';
import 'package:neupod/ui/screens/browse/songs_screen.dart';
import 'package:neupod/ui/screens/now_playing/now_playing_view.dart';
import 'package:neupod/ui/style/backdrop.dart';
import 'package:neupod/ui/style/neupod_style.dart';
import 'package:neupod/ui/style/text_tier.dart';

import '../components/golden_harness.dart';
import 'screens_harness.dart';
import 'screens_test_support.dart';

const _track = NowPlayingData(
  title: 'Harbour Lights',
  artist: 'Aurora Lane',
  album: 'First Light',
  year: 2019,
  formatLine: 'FLAC 16/44.1',
  position: Duration(minutes: 1, seconds: 32),
  duration: Duration(minutes: 4, seconds: 1),
  art: TestArt.harbour,
  queueLabel: '3 of 12',
  contextLabel: 'track 3 of 12',
  rating: 4,
  canGoToAlbum: true,
);

/// Queue actions that do nothing (the menu only has to show).
class _NoQueue implements QueueActions {
  @override
  Future<void> addToQueue(List<Song> songs) async {}
  @override
  Future<void> playNext(List<Song> songs) async {}
  @override
  Future<void> move(int entryId, {int? afterEntryId}) async {}
  @override
  Future<void> remove(int entryId) async {}
  @override
  Future<void> clearAfterCurrent() async {}
  @override
  UpNext get upNext => UpNext.empty;
  @override
  Stream<UpNext> get upNextChanges => const Stream.empty();
}

void main() {
  for (final MapEntry(key: name, value: style) in designedStyles.entries) {
    final (family, dark) = name == 'modern_dark'
        ? (StyleFamily.modern, true)
        : (StyleFamily.classic, false);

    for (final (tier, scale) in const [
      (TextTier.standard, 1.0),
      (TextTier.largest, 1.4),
    ]) {
      testWidgets('row menu over Songs, $name, ${tier.name}', (tester) async {
        await withShadows(() async {
          final rig = await pumpShell(
            tester,
            home: (_) => const SongsScreen(),
            family: family,
            dark: dark,
            scale: scale,
            status: mockStatus,
            overrides: [queueActionsProvider.overrideWithValue(_NoQueue())],
          );
          rig.step(1);
          await tester.pump();
          rig.bus
            ..emit(const WheelButtonDown(WheelButton.centre))
            ..emit(const WheelHoldStart(WheelButton.centre))
            ..emit(const WheelButtonUp(WheelButton.centre))
            ..emit(const WheelHoldEnd(WheelButton.centre));
          await settle(tester);
          rig.step(1); // the bar on Add to Queue
          await settle(tester);
          await expectGoldenWithShadows(
            tester,
            find.byKey(const ValueKey('device')),
            'goldens/row_menu.$name.${tier.name}.png',
          );
        });
      });
    }

    for (final tier in const [TextTier.standard, TextTier.largest]) {
      testWidgets('now playing page 2, firmware rows, $name, ${tier.name}', (
        tester,
      ) async {
        await pumpScreenCanvas(
          tester,
          style,
          tier,
          const NowPlayingView(
            data: _track,
            mode: NowPlayingMode.page2,
            page2Focus: Page2Row.gapless,
          ),
          backdrop: BackdropLayout.nowPlaying,
        );
        await expectGoldenWithShadows(
          tester,
          find.byKey(const ValueKey('screen')),
          'goldens/now_playing_page2_rows.$name.${tier.name}.png',
        );
      });
    }

    testWidgets('now playing page 2, Up Next, $name', (tester) async {
      await pumpScreenCanvas(
        tester,
        style,
        TextTier.standard,
        const NowPlayingView(
          data: _track,
          mode: NowPlayingMode.page2,
          page2Focus: Page2Row.upNext,
        ),
        backdrop: BackdropLayout.nowPlaying,
      );
      await expectGoldenWithShadows(
        tester,
        find.byKey(const ValueKey('screen')),
        'goldens/now_playing_page2_up_next.$name.standard.png',
      );
    });
  }
}
