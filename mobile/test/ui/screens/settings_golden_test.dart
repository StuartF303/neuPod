// SPDX-License-Identifier: MPL-2.0

// Goldens of Settings (its first rows and its last), About and the Reset
// question, in Classic Light and Modern Dark, at the standard and largest
// text tiers. About's values are fixed here (the build's own would change
// with every version).
//
// macOS only: see ../components/flutter_test_config.dart.

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neupod/app/app_info.dart';
import 'package:neupod/app/providers.dart';
import 'package:neupod/domain/wheel/wheel_events.dart';
import 'package:neupod/ui/screens/browse/about_screen.dart';
import 'package:neupod/ui/screens/browse/settings_screen.dart';
import 'package:neupod/ui/style/neupod_style.dart';

import '../../fakes/memory_settings_store.dart';
import '../components/golden_harness.dart' show withShadows;
import 'screens_harness.dart';

const _styles = {
  'classic_light': (StyleFamily.classic, false),
  'modern_dark': (StyleFamily.modern, true),
};

const _tiers = ['standard', 'largest'];

const _info = AppInfo(version: '1.0.0', build: '1', platform: 'iOS');

void _each(
  String name,
  WidgetBuilder home, {
  Future<void> Function(WidgetTester tester, ShellRig rig)? act,
}) {
  for (final MapEntry(key: style, value: (family, dark)) in _styles.entries) {
    for (final tier in _tiers) {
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
              appInfoProvider.overrideWithValue(_info),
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

void main() {
  // The first rows: About, then the style rows.
  _each('settings_rows', (_) => const SettingsScreen());
  // The last rows: the playback switches, Library, Reset and Licences.
  _each(
    'settings_rows_end',
    (_) => const SettingsScreen(),
    act: (tester, rig) async => rig.step(12),
  );
  _each('about', (_) => const AboutScreen());
  _each(
    'settings_reset',
    (_) => const SettingsScreen(),
    act: (tester, rig) async {
      rig.step(11); // Reset ratings and play counts
      await settle(tester);
      rig.press(WheelButton.centre);
    },
  );
}
