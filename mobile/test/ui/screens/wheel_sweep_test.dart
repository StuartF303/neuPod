// SPDX-License-Identifier: MPL-2.0

// Wheel differences from the device fixed in the sweep: Cover Flow moves at
// most three albums a step (`lib_scroll` in app/ui/ui_library.c), and the
// letter tile shows only on the top-level lists (`is_top`), so not on an
// artist's or genre's All Songs.

import 'package:flutter_test/flutter_test.dart';
import 'package:neupod/domain/wheel/wheel_events.dart';
import 'package:neupod/ui/screens/browse/collection_screen.dart';
import 'package:neupod/ui/screens/browse/cover_flow_screen.dart';
import 'package:neupod/ui/screens/browse/songs_screen.dart';
import 'package:neupod/ui/screens/shell/neupod_list.dart';

import 'screens_harness.dart';

void main() {
  testWidgets('Cover Flow: a fast step of 8 moves three albums', (
    tester,
  ) async {
    expect((await gateLibrary.albums()).length, greaterThan(4));
    final one = await pumpShell(tester, home: (_) => const CoverFlowScreen());
    for (var i = 0; i < 3; i++) {
      one.step(1);
      await tester.pump(const Duration(milliseconds: 200));
    }
    await settle(tester);
    final third = one.bus.semantics.value.value;

    final fast = await pumpShell(tester, home: (_) => const CoverFlowScreen());
    fast.step(8);
    await settle(tester);
    expect(fast.bus.semantics.value.value, third);
  });

  testWidgets("an artist's All Songs has no letter tile; Songs has", (
    tester,
  ) async {
    final artist = (await gateLibrary.artists()).first;
    final rig = await pumpShell(
      tester,
      home: (_) => CollectionScreen.artist(artist),
    );
    rig.press(WheelButton.centre); // All Songs
    await settle(tester);
    final list = tester.widget<NeupodList>(
      find.descendant(
        of: find.byType(SongListScreen),
        matching: find.byType(NeupodList),
      ),
    );
    expect(list.indexed, isFalse);

    await pumpShell(tester, home: (_) => const SongsScreen());
    expect(tester.widget<NeupodList>(find.byType(NeupodList)).indexed, isTrue);
  });
}
