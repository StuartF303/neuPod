// SPDX-License-Identifier: MPL-2.0

// Settings (spec "Settings", owner decisions 13 and 23; the firmware's
// `app/ui/ui_settings.c`): the rows in the firmware's order, each switch
// kept across a restart, the haptics rule, Reset asking first, and About.

import 'package:flutter/widgets.dart' hide RepeatMode;
import 'package:flutter_test/flutter_test.dart';
import 'package:neupod/app/app_info.dart';
import 'package:neupod/app/playback_providers.dart';
import 'package:neupod/app/providers.dart';
import 'package:neupod/app/settings_providers.dart';
import 'package:neupod/data/playback/settings_playback_store.dart';
import 'package:neupod/data/settings/resume_playing_setting.dart';
import 'package:neupod/domain/library/play_stats.dart';
import 'package:neupod/domain/playback/player_state.dart';
import 'package:neupod/domain/wheel/wheel_events.dart';
import 'package:neupod/ui/components/list_row.dart';
import 'package:neupod/ui/device/device_options.dart';
import 'package:neupod/ui/screens/browse/about_screen.dart';
import 'package:neupod/ui/screens/browse/confirm_screen.dart';
import 'package:neupod/ui/screens/browse/licences_screen.dart';
import 'package:neupod/ui/screens/browse/settings_screen.dart';

import '../../fakes/fake_track_stats_store.dart';
import '../../fakes/memory_settings_store.dart';
import 'screens_harness.dart';

/// Settings' rows, top to bottom.
const _rows = [
  'About',
  'Style',
  'Mode',
  'Custom look',
  'Click sound',
  'Haptics',
  'Gapless playback',
  'Shuffle',
  'Repeat',
  'Resume playing',
  'Library',
  resetStatsTitle,
  'Licences',
];

int _at(String title) => _rows.indexOf(title);

/// Settings over [store] (the settings file); the rig.
Future<ShellRig> _settings(
  WidgetTester tester,
  MemorySettingsStore store, {
  FakeTrackStatsStore? stats,
  List<String>? resets,
}) async {
  final rig = await pumpShell(
    tester,
    home: (_) => const SettingsScreen(),
    playbackSettings: store,
    trackStats: stats,
    overrides: [
      settingsStoreProvider.overrideWithValue(store),
      if (stats != null)
        statsResetProvider.overrideWithValue(() async {
          resets?.add('reset');
          stats.stats.clear();
        }),
    ],
  );
  await settle(tester);
  return rig;
}

/// The row titled [title] as built now, on the screen on top ([SettingsScreen]
/// unless [on] says otherwise).
NeupodRow _row(WidgetTester tester, String title, {Type on = SettingsScreen}) =>
    _rowsOn(tester, on).firstWhere((r) => r.title == title);

Iterable<NeupodRow> _rowsOn(WidgetTester tester, Type screen) =>
    tester.widgetList<NeupodRow>(
      find.descendant(
        of: find.byType(screen),
        matching: find.byType(NeupodRow),
      ),
    );

/// Moves the selection [by] rows and presses Select.
Future<void> _select(WidgetTester tester, ShellRig rig, int by) async {
  if (by != 0) rig.step(by);
  await settle(tester);
  rig.press(WheelButton.centre);
  await settle(tester);
}

/// Every row's title, scrolling down through them all.
Future<List<String>> _allTitles(WidgetTester tester, ShellRig rig) async {
  final seen = <String>[];
  for (var i = 0; i < _rows.length; i++) {
    for (final r in tester.widgetList<NeupodRow>(find.byType(NeupodRow))) {
      if (!seen.contains(r.title)) seen.add(r.title);
    }
    rig.step(1);
    await settle(tester);
  }
  return seen;
}

void main() {
  testWidgets('the rows, in the firmware\'s order, with their defaults', (
    tester,
  ) async {
    final rig = await _settings(tester, MemorySettingsStore());
    expect(_row(tester, 'About').chevron, isTrue);
    expect(_row(tester, 'Click sound').value, 'Off'); // decision 13
    expect(_row(tester, 'Haptics').value, 'On'); // the design's default
    expect(_row(tester, 'Gapless playback').value, 'On');
    expect(_row(tester, 'Shuffle').value, 'Off');
    expect(_row(tester, 'Repeat').value, 'Off');
    expect(await _allTitles(tester, rig), _rows);
    expect(_row(tester, 'Resume playing').value, 'On'); // decision 23
    expect(_row(tester, resetStatsTitle).chevron, isTrue);
    expect(find.textContaining('Skip'), findsNothing); // decision 23
  });

  group('each switch is kept across a restart', () {
    // The row, the values it shows as Select moves it on, and the settings
    // file's key and values.
    final cases = <(String, List<String>, String, List<Object>)>[
      ('Click sound', ['On'], clickSoundSettingKey, [true]),
      ('Haptics', ['Off'], hapticsSettingKey, [false]),
      ('Gapless playback', ['Off'], SettingsPlaybackStore.gaplessKey, [false]),
      ('Shuffle', ['Songs'], SettingsPlaybackStore.shuffleKey, [true]),
      // Off, One, All, Off: the firmware's cycle.
      (
        'Repeat',
        ['One', 'All'],
        SettingsPlaybackStore.repeatKey,
        ['one', 'all'],
      ),
      ('Resume playing', ['Off'], resumePlayingKey, [false]),
    ];
    for (final (title, shown, key, stored) in cases) {
      testWidgets(title, (tester) async {
        final store = MemorySettingsStore();
        var rig = await _settings(tester, store);
        rig.step(_at(title));
        await settle(tester);
        for (final (i, value) in shown.indexed) {
          rig.press(WheelButton.centre);
          await settle(tester);
          expect(_row(tester, title).value, value);
          expect(store.values[key], stored[i]);
        }

        // A restart: a new app over the same settings file.
        rig = await _settings(tester, store);
        rig.step(_at(title));
        await settle(tester);
        expect(_row(tester, title).value, shown.last);
      });
    }

    testWidgets('Click sound and Haptics set from the gate panel are kept '
        'too', (tester) async {
      final store = MemorySettingsStore();
      final rig = await _settings(tester, store);
      rig.container
          .read(deviceViewOptionsProvider.notifier)
          .set(const DeviceViewOptions(haptics: false, clickSound: true));
      await settle(tester);
      expect(store.values[hapticsSettingKey], false);
      expect(store.values[clickSoundSettingKey], true);
    });
  });

  testWidgets('Gapless, Shuffle and Repeat go through the queue controller', (
    tester,
  ) async {
    final rig = await _settings(tester, MemorySettingsStore());
    final c = rig.container.read(queueControllerProvider);
    await _select(tester, rig, _at('Gapless playback'));
    expect(c.modes.gapless, isFalse);
    await _select(tester, rig, 1); // Shuffle
    expect(c.modes.shuffle, isTrue);
    await _select(tester, rig, 1); // Repeat
    expect(c.modes.repeat, RepeatMode.one);
  });

  group('the haptics rule', () {
    testWidgets('On: the wheel ticks (the phone drops them when its own '
        'setting is off, decision 0007)', (tester) async {
      final rig = await _settings(tester, MemorySettingsStore());
      rig.haptics.played.clear();
      rig.step(1);
      await settle(tester);
      expect(rig.haptics.played, isNotEmpty);
    });

    testWidgets('Off: nothing reaches the phone, whatever its own setting', (
      tester,
    ) async {
      final store = MemorySettingsStore();
      var rig = await _settings(tester, store);
      await _select(tester, rig, _at('Haptics'));
      expect(_row(tester, 'Haptics').value, 'Off');
      rig.haptics.played.clear();
      rig.step(-1);
      await settle(tester);
      rig.press(WheelButton.menu);
      await settle(tester);
      expect(rig.haptics.played, isEmpty);

      // Still off after a restart.
      rig = await _settings(tester, store);
      rig.haptics.played.clear();
      rig.step(2);
      await settle(tester);
      expect(rig.haptics.played, isEmpty);
    });
  });

  group('Reset ratings and play counts', () {
    Future<(ShellRig, FakeTrackStatsStore, List<String>)> ask(
      WidgetTester tester,
    ) async {
      final stats = FakeTrackStatsStore();
      await stats.rate('1', 5);
      await stats.countPlay('2');
      final resets = <String>[];
      final rig = await _settings(
        tester,
        MemorySettingsStore(),
        stats: stats,
        resets: resets,
      );
      await _select(tester, rig, _at(resetStatsTitle));
      return (rig, stats, resets);
    }

    testWidgets('asks first, in the firmware\'s form', (tester) async {
      await ask(tester);
      final q = tester.widget<ConfirmScreen>(find.byType(ConfirmScreen));
      expect(q.title, 'Reset');
      expect(q.head, resetStatsHead);
      expect(find.text(resetStatsHead), findsOneWidget);
      expect(find.text(resetStatsSub), findsOneWidget);
      expect(find.text(confirmKeysLine('Reset', 'Keep')), findsOneWidget);
    });

    testWidgets('Keep (Menu) leaves every rating and play count', (
      tester,
    ) async {
      final (rig, stats, resets) = await ask(tester);
      rig.press(WheelButton.menu);
      await settle(tester);
      expect(find.byType(ConfirmScreen), findsNothing);
      expect(find.byType(SettingsScreen), findsOneWidget);
      expect(resets, isEmpty);
      expect(stats.stats['1']!.stars, 5);
      expect(stats.stats['2']!.plays, 1);
    });

    testWidgets('Reset (Select) clears them and goes back to Settings', (
      tester,
    ) async {
      final (rig, stats, resets) = await ask(tester);
      rig.press(WheelButton.centre);
      await settle(tester);
      expect(find.byType(ConfirmScreen), findsNothing);
      expect(find.byType(SettingsScreen), findsOneWidget);
      expect(resets, ['reset']);
      expect(stats.stats, isEmpty);
      expect(stats.stats['1'] ?? PlayStats.none, PlayStats.none);
    });
  });

  group('About', () {
    testWidgets('shows the version, the build and the platform', (
      tester,
    ) async {
      final rig = await _settings(tester, MemorySettingsStore());
      await _select(tester, rig, 0);
      expect(find.byType(AboutScreen), findsOneWidget);
      final titles = [for (final r in _rowsOn(tester, AboutScreen)) r.title];
      expect(titles, ['Licences', 'Version', 'Build', 'Platform']);
      expect(_row(tester, 'Version', on: AboutScreen).value, appVersionName);
      expect(
        _row(tester, 'Build', on: AboutScreen).value,
        buildLine(appBuildNumber, appGitHash),
      );
      // The test platform is Android.
      expect(_row(tester, 'Platform', on: AboutScreen).value, 'Android');
      expect(_row(tester, 'Licences', on: AboutScreen).chevron, isTrue);
      expect(_row(tester, 'Version', on: AboutScreen).chevron, isFalse);
    });

    testWidgets('Licences opens from About, as on the device', (tester) async {
      final rig = await _settings(tester, MemorySettingsStore());
      await _select(tester, rig, 0);
      await _select(tester, rig, 0);
      expect(find.byType(LicencesScreen), findsOneWidget);
      rig.press(WheelButton.menu);
      await settle(tester);
      expect(find.byType(AboutScreen), findsOneWidget);
    });
  });

  testWidgets('builds at the largest text tier without an overflow', (
    tester,
  ) async {
    await pumpShell(
      tester,
      home: (_) => const SettingsScreen(),
      scale: tierScales['largest']!,
    );
    expect(tester.takeException(), isNull);
    expect(find.byType(SettingsScreen), findsOneWidget);
    expect(find.byKey(const ValueKey('device')), findsOneWidget);
  });
}
