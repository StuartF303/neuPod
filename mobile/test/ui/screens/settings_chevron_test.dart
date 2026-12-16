// SPDX-License-Identifier: MPL-2.0

// The firmware marks a row that opens a screen with a chevron
// (app/ui/ui_settings.c: about_get sets it on Licences, settings_get on the
// groups that open a list) and leaves a row that changes a value in place
// (Click, Gapless, Shuffle ...: a detail, no chevron) without. Settings here
// follows the same rule, row by row.

import 'package:flutter_test/flutter_test.dart';
import 'package:neupod/ui/components/list_row.dart';
import 'package:neupod/ui/screens/browse/settings_screen.dart';
import 'package:neupod/ui/style/neupod_style.dart';

import 'screens_harness.dart';

void main() {
  for (final family in StyleFamily.values) {
    testWidgets('$family: only the rows that open a screen have a chevron', (
      tester,
    ) async {
      final rig = await pumpShell(
        tester,
        family: family,
        home: (_) => const SettingsScreen(),
      );
      // The list is longer than the screen: walk it to build every row.
      final chevrons = <String, bool>{};
      for (var i = 0; i < 13; i++) {
        for (final r in tester.widgetList<NeupodRow>(find.byType(NeupodRow))) {
          chevrons[r.title] = r.chevron;
        }
        rig.step(1);
        await settle(tester);
      }
      expect(chevrons, {
        'About': true, // opens About
        'Style': false, // changes in place
        'Mode': false, // changes in place
        'Custom look': true, // opens the list of looks
        'Click sound': false, // changes in place
        'Haptics': false, // changes in place
        'Gapless playback': false, // changes in place
        'Shuffle': false, // changes in place
        'Repeat': false, // changes in place
        'Resume playing': false, // changes in place
        'Library': true, // opens Library
        resetStatsTitle: true, // opens the question, as Clear On-The-Go
        'Licences': true, // opens Licences
      });
    });
  }
}
