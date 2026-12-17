// SPDX-License-Identifier: MPL-2.0

// Up Next (owner decision 22), built as the firmware's On-The-Go list
// (app/ui/ui_playlists.c): the song playing, then the songs to come; held
// Select on a song opens Move, Remove and Play Next; Move is the list's move
// mode and hands the row above the drop to QueueActions.move; a last row,
// Clear Queue, asks first with the firmware's question screen and keeps the
// song playing; an edit the engine gave up on says nothing.

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neupod/app/neupod_app.dart' show registerGateScreens;
import 'package:neupod/app/playback_providers.dart';
import 'package:neupod/domain/playback/queue_controller.dart'
    show QueueEditGaveUp;
import 'package:neupod/domain/wheel/wheel_events.dart';
import 'package:neupod/ui/components/list_row.dart';
import 'package:neupod/ui/components/row_menu.dart';
import 'package:neupod/ui/device/system_volume.dart';
import 'package:neupod/ui/screens/browse/confirm_screen.dart';
import 'package:neupod/ui/screens/now_playing/now_playing_screen.dart';
import 'package:neupod/ui/screens/shell/neupod_list.dart';
import 'package:neupod/ui/screens/shell/shell_frame.dart';
import 'package:neupod/ui/screens/shell/shell_state.dart';
import 'package:neupod/ui/screens/up_next/up_next_screen.dart';

import '../../../fakes/fake_up_next_queue.dart';
import '../screens_harness.dart';
import '../screens_test_support.dart';

Future<ShellRig> _pump(WidgetTester tester, FakeUpNextQueue queue) => pumpShell(
  tester,
  home: (_) => const UpNextScreen(),
  overrides: [queueActionsProvider.overrideWithValue(queue)],
);

/// The list's rows, top to bottom (not the menu's).
List<String> _rows(WidgetTester tester) => [
  for (final r in tester.widgetList<NeupodRow>(
    find.descendant(
      of: find.byType(NeupodList),
      matching: find.byType(NeupodRow),
    ),
  ))
    if (find
        .ancestor(of: find.byWidget(r), matching: find.byType(RowMenu))
        .evaluate()
        .isEmpty)
      r.title,
];

NeupodRow _row(WidgetTester tester, String title) => tester.widget<NeupodRow>(
  find.descendant(
    of: find.byType(NeupodList),
    matching: find.byWidgetPredicate((w) => w is NeupodRow && w.title == title),
  ),
);

/// The menu's rows, top to bottom, with whether each is greyed.
List<(String, bool)> _menu(WidgetTester tester) => [
  for (final r in tester.widgetList<NeupodRow>(
    find.descendant(of: find.byType(RowMenu), matching: find.byType(NeupodRow)),
  ))
    (r.title, r.disabledReason != null),
];

Future<void> _step(WidgetTester tester, ShellRig rig, int n) async {
  rig.step(n);
  await tester.pump();
}

Future<void> _press(WidgetTester tester, ShellRig rig, WheelButton b) async {
  rig.press(b);
  await settle(tester);
}

Future<void> _hold(WidgetTester tester, ShellRig rig) async {
  rig.bus
    ..emit(const WheelButtonDown(WheelButton.centre))
    ..emit(const WheelHoldStart(WheelButton.centre))
    ..emit(const WheelButtonUp(WheelButton.centre))
    ..emit(const WheelHoldEnd(WheelButton.centre));
  await settle(tester);
}

/// Holds Select on the row on the bar and chooses menu row [i] (0 Move,
/// 1 Remove, 2 Play Next).
Future<void> _choose(WidgetTester tester, ShellRig rig, int i) async {
  await _hold(tester, rig);
  if (i > 0) await _step(tester, rig, i);
  await _press(tester, rig, WheelButton.centre);
}

String? _slot(WidgetTester tester) =>
    tester.widget<ShellFrame>(find.byType(ShellFrame).last).context;

void main() {
  testWidgets('the song playing, then the songs to come, then Clear Queue; '
      'the songs played are not listed; the count in the status bar', (
    tester,
  ) async {
    final q = FakeUpNextQueue(['A', 'B', 'C', 'D'], current: 1);
    await _pump(tester, q);
    expect(_rows(tester), ['B', 'C', 'D', clearQueueTitle]);
    expect(_row(tester, 'B').subtitle, 'Aurora Lane · First Light');
    expect(_row(tester, clearQueueTitle).chevron, isTrue);
    expect(_slot(tester), '3');
    expect(find.text('Up Next'), findsOneWidget);
    // The bar starts on the song playing.
    expect(_row(tester, 'B').selection, RowSelection.selected);
  });

  testWidgets('no Clear Queue row while nothing comes after the song '
      'playing', (tester) async {
    await _pump(tester, FakeUpNextQueue(['A', 'B'], current: 1));
    expect(_rows(tester), ['B']);
  });

  testWidgets('no queue: the empty list, no count', (tester) async {
    await _pump(tester, FakeUpNextQueue([], current: null));
    expect(_rows(tester), ['None yet']);
    expect(_slot(tester), isNull);
  });

  testWidgets('the list follows the queue: a song ends, the next is first', (
    tester,
  ) async {
    final q = FakeUpNextQueue(['A', 'B', 'C']);
    await _pump(tester, q);
    q.advance();
    await settle(tester);
    expect(_rows(tester), ['B', 'C', clearQueueTitle]);
    q
      ..advance()
      ..advance();
    await settle(tester);
    expect(_rows(tester), ['None yet']);
  });

  testWidgets('held Select on a song to come opens Move, Remove, Play Next; '
      'Menu cancels', (tester) async {
    final q = FakeUpNextQueue(['A', 'B', 'C']);
    final rig = await _pump(tester, q);
    await _step(tester, rig, 1);
    await _hold(tester, rig);
    expect(_menu(tester), [
      ('Move', false),
      ('Remove', false),
      ('Play Next', false),
    ]);
    await _press(tester, rig, WheelButton.menu);
    expect(find.byType(RowMenu), findsNothing);
    expect(q.calls, isEmpty);
    // Menu closed the menu only: Up Next is still on top.
    expect(find.byType(UpNextScreen), findsOneWidget);
  });

  testWidgets('a short Select on a song does nothing', (tester) async {
    final q = FakeUpNextQueue(['A', 'B', 'C']);
    final rig = await _pump(tester, q);
    await _step(tester, rig, 1);
    await _press(tester, rig, WheelButton.centre);
    expect(q.calls, isEmpty);
    expect(find.byType(RowMenu), findsNothing);
    expect(rig.container.read(shellProvider).pages, hasLength(1));
  });

  testWidgets('Remove takes the song off; the bar stays in its place', (
    tester,
  ) async {
    final q = FakeUpNextQueue(['A', 'B', 'C', 'D']);
    final rig = await _pump(tester, q);
    await _step(tester, rig, 1);
    await _choose(tester, rig, 1);
    expect(q.calls, ['remove(${q.idOf('B')})']);
    expect(_rows(tester), ['A', 'C', 'D', clearQueueTitle]);
    expect(_row(tester, 'C').selection, isNot(RowSelection.none));
  });

  testWidgets('Play Next moves the song right after the song playing and '
      'flashes it with a tick', (tester) async {
    final q = FakeUpNextQueue(['A', 'B', 'C', 'D']);
    final rig = await _pump(tester, q);
    await _step(tester, rig, 3); // D
    await _hold(tester, rig);
    await _step(tester, rig, 2);
    rig.press(WheelButton.centre);
    await tester.pump();
    await tester.pump();
    expect(q.calls, ['move(${q.idOf('D')}, after: null)']);
    expect(_rows(tester), ['A', 'D', 'B', 'C', clearQueueTitle]);
    expect(_row(tester, 'D').selection, RowSelection.flash);
    await settle(tester);
  });

  testWidgets('Move: the wheel moves the song, Select drops it after the row '
      'above it', (tester) async {
    final q = FakeUpNextQueue(['A', 'B', 'C', 'D', 'E']);
    final rig = await _pump(tester, q);
    await _step(tester, rig, 1); // B
    await _choose(tester, rig, 0); // Move
    expect(_row(tester, 'B').selection, RowSelection.lifted);
    await _step(tester, rig, 2);
    expect(_rows(tester), ['A', 'C', 'D', 'B', 'E', clearQueueTitle]);
    await _press(tester, rig, WheelButton.centre);
    expect(q.calls, ['move(${q.idOf('B')}, after: ${q.idOf('D')})']);
    expect(q.rows, ['A*', 'C', 'D', 'B', 'E']);
    expect(_rows(tester), ['A', 'C', 'D', 'B', 'E', clearQueueTitle]);
  });

  testWidgets('Move to the top of the songs to come drops it after the song '
      'playing; it never goes above it or below Clear Queue', (tester) async {
    final q = FakeUpNextQueue(['A', 'B', 'C', 'D']);
    final rig = await _pump(tester, q);
    await _step(tester, rig, 3); // D
    await _choose(tester, rig, 0);
    await _step(tester, rig, -5); // stops under the song playing
    expect(_rows(tester), ['A', 'D', 'B', 'C', clearQueueTitle]);
    await _press(tester, rig, WheelButton.centre);
    expect(q.calls, ['move(${q.idOf('D')}, after: ${q.idOf('A')})']);
    expect(q.rows, ['A*', 'D', 'B', 'C']);

    // And down: it stops above Clear Queue.
    q.calls.clear();
    await _choose(tester, rig, 0); // D is still on the bar
    await _step(tester, rig, 9);
    expect(_rows(tester), ['A', 'B', 'C', 'D', clearQueueTitle]);
    await _press(tester, rig, WheelButton.centre);
    expect(q.calls, ['move(${q.idOf('D')}, after: ${q.idOf('C')})']);
  });

  testWidgets('Menu while moving puts the song back and changes nothing', (
    tester,
  ) async {
    final q = FakeUpNextQueue(['A', 'B', 'C']);
    final rig = await _pump(tester, q);
    await _step(tester, rig, 1);
    await _choose(tester, rig, 0);
    await _step(tester, rig, 1);
    await _press(tester, rig, WheelButton.menu);
    expect(q.calls, isEmpty);
    expect(_rows(tester), ['A', 'B', 'C', clearQueueTitle]);
    expect(find.byType(UpNextScreen), findsOneWidget);
  });

  testWidgets('on the song playing, Move and Play Next are greyed; Remove '
      'moves on as Next does', (tester) async {
    final q = FakeUpNextQueue(['A', 'B', 'C']);
    final rig = await _pump(tester, q);
    await _hold(tester, rig);
    expect(_menu(tester), [
      ('Move', true),
      ('Remove', false),
      ('Play Next', true),
    ]);
    // A greyed choice does nothing.
    await _press(tester, rig, WheelButton.centre);
    expect(q.calls, isEmpty);
    expect(find.byType(RowMenu), findsOneWidget);
    await _step(tester, rig, 1);
    await _press(tester, rig, WheelButton.centre);
    expect(q.calls, ['remove(${q.idOf('A')})']);
    expect(_rows(tester), ['B', 'C', clearQueueTitle]);
  });

  testWidgets('Clear Queue asks first: Menu keeps the queue', (tester) async {
    final q = FakeUpNextQueue(['A', 'B', 'C', 'D']);
    final rig = await _pump(tester, q);
    await _step(tester, rig, 4);
    await _press(tester, rig, WheelButton.centre);
    final ask = tester.widget<ConfirmScreen>(find.byType(ConfirmScreen));
    expect(ask.title, 'Clear');
    expect(ask.head, 'Clear Queue?');
    expect(ask.sub, '3 songs come off the queue.');
    expect(find.text('Select = Clear  ·  Menu = Keep'), findsOneWidget);
    await _press(tester, rig, WheelButton.menu);
    expect(find.byType(ConfirmScreen), findsNothing);
    expect(q.calls, isEmpty);
    expect(_rows(tester), ['A', 'B', 'C', 'D', clearQueueTitle]);
  });

  testWidgets('Clear Queue: Select clears what comes after the song playing, '
      'which stays', (tester) async {
    final q = FakeUpNextQueue(['A', 'B', 'C'], current: 1);
    final rig = await _pump(tester, q);
    await _step(tester, rig, 2);
    await _press(tester, rig, WheelButton.centre);
    expect(
      tester.widget<ConfirmScreen>(find.byType(ConfirmScreen)).sub,
      '1 song come off the queue.',
    );
    await _press(tester, rig, WheelButton.centre);
    expect(q.calls, ['clearAfterCurrent']);
    expect(find.byType(ConfirmScreen), findsNothing);
    expect(_rows(tester), ['B']);
    expect(q.rows, ['A', 'B*']);
  });

  testWidgets('an edit the engine gave up on (QueueEditGaveUp) says nothing '
      'and leaves the list as the queue is', (tester) async {
    final q = FakeUpNextQueue(['A', 'B', 'C', 'D'])
      ..failWith = const QueueEditGaveUp();
    final rig = await _pump(tester, q);
    await _step(tester, rig, 1);
    await _choose(tester, rig, 1); // Remove
    expect(rig.container.read(shellProvider).panel, isNull);
    expect(_row(tester, 'B').selection, RowSelection.selected);
    // A move given up on comes back to the queue's order.
    await _choose(tester, rig, 0);
    await _step(tester, rig, 1);
    await _press(tester, rig, WheelButton.centre);
    await settle(tester);
    expect(rig.container.read(shellProvider).panel, isNull);
    expect(_rows(tester), ['A', 'B', 'C', 'D', clearQueueTitle]);
    // And Clear Queue.
    await _step(tester, rig, 3);
    await _press(tester, rig, WheelButton.centre);
    await _press(tester, rig, WheelButton.centre);
    expect(rig.container.read(shellProvider).panel, isNull);
    expect(q.calls, [
      'remove(${q.idOf('B')})',
      'move(${q.idOf('B')}, after: ${q.idOf('C')})',
      'clearAfterCurrent',
    ]);
  });

  testWidgets('any other failure is the centred panel', (tester) async {
    final q = FakeUpNextQueue(['A', 'B', 'C'])
      ..failWith = StateError('engine gone');
    final rig = await _pump(tester, q);
    await _step(tester, rig, 1);
    await _choose(tester, rig, 1);
    expect(rig.container.read(shellProvider).panel?.title, "Can't change");
  });

  testWidgets("Now Playing's Up Next row opens the screen", (tester) async {
    final q = FakeUpNextQueue(['A', 'B']);
    final song = (await gateLibrary.songs()).firstWhere((s) => s.playable);
    final rig = await pumpShell(
      tester,
      home: (_) => const SizedBox(),
      playing: playingState(song),
      registry: (c) => registerGateScreens(c.read(shellRegistryProvider)),
      overrides: [
        queueActionsProvider.overrideWithValue(q),
        systemVolumeProvider.overrideWithValue(RecordingVolume()),
      ],
    );
    rig.container
        .read(shellProvider.notifier)
        .open(ShellDestination.nowPlaying);
    await settle(tester);
    expect(find.byType(NowPlayingScreen), findsOneWidget);
    await _press(tester, rig, WheelButton.centre); // page 2
    await _step(tester, rig, 20); // Up Next is the last row
    await _press(tester, rig, WheelButton.centre);
    expect(find.byType(UpNextScreen), findsOneWidget);
    expect(_rows(tester), ['A', 'B', clearQueueTitle]);
  });
}
