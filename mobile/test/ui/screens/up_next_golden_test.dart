// SPDX-License-Identifier: MPL-2.0

// Goldens of Up Next (owner decision 22) and of the screens that had none:
// Settings > Library, Licences and a licence's text, and the Clear Queue
// question (the firmware's confirm screen). Classic Light and Modern Dark,
// at the standard and largest text tiers. Made and compared in CI only
// (flutter_test_config.dart).

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neupod/app/playback_providers.dart';
import 'package:neupod/app/providers.dart';
import 'package:neupod/domain/library/library_folder.dart';
import 'package:neupod/domain/wheel/wheel_events.dart';
import 'package:neupod/ui/screens/browse/library_screen.dart';
import 'package:neupod/ui/screens/browse/licences_screen.dart';
import 'package:neupod/ui/screens/up_next/up_next_screen.dart';
import 'package:neupod/ui/style/neupod_style.dart';

import '../../fakes/fake_folder_access.dart';
import '../../fakes/memory_settings_store.dart';
import '../../fakes/fake_up_next_queue.dart';
import '../components/golden_harness.dart' show withShadows;
import 'screens_harness.dart';

const _styles = {
  'classic_light': (StyleFamily.classic, false),
  'modern_dark': (StyleFamily.modern, true),
};

/// The queue the Up Next goldens show: one song played, one playing, five
/// to come (one with a long title).
FakeUpNextQueue upNextQueue() => FakeUpNextQueue([
  'Morning Tide',
  'Harbour Lights',
  'Salt Road',
  'A Very Long Song Title That Runs Past The Edge',
  'Lanterns',
  'Low Water',
  'Northern Line',
], current: 1);

/// One folder, as the Library goldens show it.
final _folders = [
  const LibraryFolder(
    id: 'content://tree/Music',
    name: 'Music',
    kind: FolderKind.pickedFolder,
    available: true,
  ),
];

void _each(
  String name,
  WidgetBuilder home, {
  List<String> tiers = const ['standard', 'largest'],
  Future<void> Function(WidgetTester tester, ShellRig rig)? act,
}) {
  for (final MapEntry(key: style, value: (family, dark)) in _styles.entries) {
    for (final tier in tiers) {
      testWidgets('$name, $style, $tier', (tester) async {
        await withShadows(() async {
          final rig = await pumpShell(
            tester,
            home: home,
            family: family,
            dark: dark,
            scale: tierScales[tier]!,
            status: mockStatus,
            overrides: [
              settingsStoreProvider.overrideWithValue(MemorySettingsStore()),
              queueActionsProvider.overrideWithValue(upNextQueue()),
              folderAccessProvider.overrideWithValue(
                FakeFolderAccess(_folders),
              ),
            ],
          );
          if (act != null) {
            await act(tester, rig);
            await settle(tester);
          }
          await expectLater(
            find.byKey(const ValueKey('device')),
            matchesGoldenFile('goldens/$name.$style.$tier.png'),
          );
        });
      });
    }
  }
}

Future<void> _hold(WidgetTester tester, ShellRig rig) async {
  rig.bus
    ..emit(const WheelButtonDown(WheelButton.centre))
    ..emit(const WheelHoldStart(WheelButton.centre))
    ..emit(const WheelButtonUp(WheelButton.centre))
    ..emit(const WheelHoldEnd(WheelButton.centre));
  await settle(tester);
}

/// Lets an asset load finish (real time), then builds what it produced.
Future<void> _loaded(WidgetTester tester) async {
  for (var i = 0; i < 3; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump();
  }
}

void main() {
  setUp(rootBundle.clear);

  // The song playing first, then the songs to come, then Clear Queue.
  _each('up_next', (_) => const UpNextScreen());
  // The bar on a song to come with a long title: its ticker at the start.
  _each(
    'up_next_long',
    (_) => const UpNextScreen(),
    tiers: const ['largest'],
    act: (tester, rig) async => rig.step(2),
  );
  // Held Select on a song to come: Move, Remove, Play Next.
  _each(
    'up_next_menu',
    (_) => const UpNextScreen(),
    act: (tester, rig) async {
      rig.step(1);
      await settle(tester);
      await _hold(tester, rig);
    },
  );
  // On the song playing: Move and Play Next greyed.
  _each(
    'up_next_menu_playing',
    (_) => const UpNextScreen(),
    tiers: const ['standard'],
    act: (tester, rig) async => _hold(tester, rig),
  );
  // Move: the song picked up and moved down one.
  _each(
    'up_next_move',
    (_) => const UpNextScreen(),
    tiers: const ['standard'],
    act: (tester, rig) async {
      rig.step(1);
      await settle(tester);
      await _hold(tester, rig);
      rig.press(WheelButton.centre); // Move
      await settle(tester);
      rig.step(1);
    },
  );
  // Clear Queue's question.
  _each(
    'up_next_clear',
    (_) => const UpNextScreen(),
    act: (tester, rig) async {
      rig.step(6); // Clear Queue
      await settle(tester);
      rig.press(WheelButton.centre);
    },
  );
  // Settings > Library with one folder.
  _each('library', (_) => const LibraryScreen());
  // Licences, and Montserrat's text.
  _each('licences', (_) => const LicencesScreen());
  _each(
    'licence_text',
    (_) => const LicencesScreen(),
    act: (tester, rig) async {
      rig.press(WheelButton.centre);
      await _loaded(tester);
    },
  );
}
