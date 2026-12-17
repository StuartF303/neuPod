// SPDX-License-Identifier: MPL-2.0

// The list's held Select, row menu, row flash and move mode (owner decision
// 22): the hold is the firmware's `UI_SELHOLD_MS`, only on a row that has
// something to do on a hold; Menu cancels the menu; a short Select still
// activates; a choice that worked flashes the row with a tick; move mode
// moves the picked row with the wheel and Select drops it.

import 'dart:async';

import 'package:flutter/semantics.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neupod/domain/wheel/feedback_ports.dart';
import 'package:neupod/domain/wheel/firmware_constants.dart';
import 'package:neupod/domain/wheel/wheel_events.dart';
import 'package:neupod/domain/wheel/wheel_input.dart';
import 'package:neupod/ui/components/list_row.dart';
import 'package:neupod/ui/components/row_menu.dart';
import 'package:neupod/ui/screens/shell/neupod_list.dart';
import 'package:neupod/ui/screens/shell/shell_frame.dart';
import 'package:neupod/ui/screens/shell/shell_state.dart';
import 'package:neupod/ui/screens/shell/stand_in_screen.dart';

import '../screens_harness.dart';

/// What the test list did.
class _Log {
  final List<String> calls = [];
  bool succeed = true;
}

/// A list of five rows: `A` to `E`. `B` and `C` have a menu; `D` a plain
/// hold; `A` and `E` nothing on a hold. Every row is movable but `E`.
Widget _list(
  _Log log, {
  NeupodListController? controller,
  List<String> rows = const ['A', 'B', 'C', 'D', 'E'],
}) => ShellFrame(
  title: 'Test',
  body: Builder(
    builder: (context) => NeupodList(
      indexed: false,
      controller: controller,
      onMove: (m) =>
          log.calls.add('move(${m.from}, ${m.to}, after ${m.afterId})'),
      items: [
        for (final r in rows)
          NeupodListItem.row(
            height: 56,
            title: r,
            id: r,
            movable: r != 'E',
            onActivate: () => log.calls.add('activate($r)'),
            onHold: r == 'D' ? () => log.calls.add('hold($r)') : null,
            menu: r == 'B' || r == 'C'
                ? RowMenuSpec(
                    title: r,
                    entries: [
                      RowMenuEntry(
                        'Play Next',
                        onSelect: () async {
                          log.calls.add('playNext($r)');
                          return log.succeed;
                        },
                      ),
                      RowMenuEntry(
                        'Add to Queue',
                        onSelect: () async {
                          log.calls.add('addToQueue($r)');
                          return log.succeed;
                        },
                      ),
                      const RowMenuEntry('Add to On-The-Go'),
                    ],
                  )
                : null,
          ),
      ],
    ),
  ),
);

Future<ShellRig> _pump(
  WidgetTester tester,
  _Log log, {
  NeupodListController? controller,
}) => pumpShell(tester, home: (_) => _list(log, controller: controller));

/// A hold of the centre, as the wheel sends it once held long enough.
Future<void> _hold(WidgetTester tester, ShellRig rig) async {
  rig.bus
    ..emit(const WheelButtonDown(WheelButton.centre))
    ..emit(const WheelHoldStart(WheelButton.centre));
  await tester.pump();
  rig.bus
    ..emit(const WheelButtonUp(WheelButton.centre))
    ..emit(const WheelHoldEnd(WheelButton.centre));
  await tester.pump();
}

Future<void> _step(WidgetTester tester, ShellRig rig, int n) async {
  rig.step(n);
  await tester.pump();
}

Future<void> _press(WidgetTester tester, ShellRig rig, WheelButton b) async {
  rig.press(b);
  await tester.pump();
  await tester.pump();
}

bool _menuOpen() => find.byType(RowMenu).evaluate().isNotEmpty;

NeupodRow _row(WidgetTester tester, String title) => tester.widget<NeupodRow>(
  find.descendant(
    of: find.byType(NeupodList),
    matching: find.byWidgetPredicate((w) => w is NeupodRow && w.title == title),
  ),
);

void main() {
  testWidgets('the centre holds for UI_SELHOLD_MS (500 ms) on a row with a '
      'menu, and not at all on a row without', (tester) async {
    final log = _Log();
    final rig = await _pump(tester, log);
    expect(uiSelHoldMs, 500);
    // Row A has nothing on a hold: Select stays a plain press.
    expect(rig.bus.holdMs.containsKey(WheelButton.centre), isFalse);
    await _step(tester, rig, 1); // B: a menu
    expect(rig.bus.holdMs[WheelButton.centre], 500);

    // The wheel reads the same map: held 499 ms is nothing yet, 500 ms is
    // the hold.
    final wheel = WheelInput(holdMs: rig.bus.holdMs);
    for (final e in wheel.down(1, 0, 0, 0)) {
      rig.bus.emit(e);
    }
    expect(wheel.tick(499), isEmpty);
    final held = wheel.tick(500);
    expect(held, contains(const WheelHoldStart(WheelButton.centre)));
    for (final e in held) {
      rig.bus.emit(e);
    }
    await tester.pump();
    expect(_menuOpen(), isTrue);
    expect(find.text('Play Next'), findsOneWidget);
    expect(find.text('Add to Queue'), findsOneWidget);
    expect(find.text('Add to On-The-Go'), findsOneWidget);
    for (final e in wheel.up(1, 600)) {
      rig.bus.emit(e);
    }
    await tester.pump();
    expect(_menuOpen(), isTrue, reason: 'the release after a hold is no press');
    expect(log.calls, isEmpty);
    // While the menu is up, Select is a plain press again.
    expect(rig.bus.holdMs.containsKey(WheelButton.centre), isFalse);
  });

  testWidgets('a short Select still activates the row; no menu', (
    tester,
  ) async {
    final log = _Log();
    final rig = await _pump(tester, log);
    await _step(tester, rig, 1);
    await _press(tester, rig, WheelButton.centre);
    expect(log.calls, ['activate(B)']);
    expect(_menuOpen(), isFalse);
  });

  testWidgets('Menu cancels the menu: nothing is done and the screen stays', (
    tester,
  ) async {
    final log = _Log();
    final rig = await _pump(tester, log);
    rig.container
        .read(shellProvider.notifier)
        .push(ShellPage(name: 'list', builder: (_) => _list(log)));
    await settle(tester);
    await _step(tester, rig, 1);
    await _hold(tester, rig);
    expect(_menuOpen(), isTrue);
    await _press(tester, rig, WheelButton.menu);
    expect(_menuOpen(), isFalse);
    expect(log.calls, isEmpty);
    expect(rig.container.read(shellProvider).pages, hasLength(2));
    expect(rig.bus.holdMs[WheelButton.centre], 500, reason: 'back on B');
  });

  testWidgets('a row with a plain hold calls it', (tester) async {
    final log = _Log();
    final rig = await _pump(tester, log);
    await _step(tester, rig, 3); // D
    expect(rig.bus.holdMs[WheelButton.centre], 500);
    await _hold(tester, rig);
    expect(log.calls, ['hold(D)']);
    expect(_menuOpen(), isFalse);
  });

  testWidgets('in the menu the wheel moves the bar with detents and stops at '
      'the ends; a greyed choice does nothing', (tester) async {
    final log = _Log();
    final rig = await _pump(tester, log);
    await _step(tester, rig, 1);
    await _hold(tester, rig);
    await tester.pump(const Duration(milliseconds: 200)); // haptic rate
    final played = rig.haptics.played.length;
    await _step(tester, rig, 5); // to the last, Add to On-The-Go
    await _step(tester, rig, 1); // past the end
    await _step(tester, rig, 1); // the end haptic only once
    expect(rig.haptics.played.sublist(played), [
      FeedbackKind.detent,
      FeedbackKind.endReached,
    ]);
    final greyed = tester.widget<NeupodRow>(
      find.descendant(
        of: find.byType(RowMenu),
        matching: find.byWidgetPredicate(
          (w) => w is NeupodRow && w.title == 'Add to On-The-Go',
        ),
      ),
    );
    expect(greyed.greyed, isTrue);
    expect(greyed.selection, RowSelection.selected);
    await _press(tester, rig, WheelButton.centre);
    expect(_menuOpen(), isTrue);
    expect(log.calls, isEmpty);
  });

  testWidgets('a choice that worked closes the menu and flashes the row with '
      'a tick, until the hold ends', (tester) async {
    final log = _Log();
    final rig = await _pump(tester, log);
    await _step(tester, rig, 2); // C
    await _hold(tester, rig);
    await _step(tester, rig, 1); // Add to Queue
    await _press(tester, rig, WheelButton.centre);
    expect(log.calls, ['addToQueue(C)']);
    expect(_menuOpen(), isFalse);
    expect(_row(tester, 'C').selection, RowSelection.flash);
    expect(
      tester.widget<SelectionBar>(find.byType(SelectionBar)).flash,
      isTrue,
    );
    await tester.pump(rowFlashHold - const Duration(milliseconds: 10));
    expect(_row(tester, 'C').selection, RowSelection.flash);
    await tester.pump(const Duration(milliseconds: 20));
    expect(_row(tester, 'C').selection, RowSelection.selected);
    expect(
      tester.widget<SelectionBar>(find.byType(SelectionBar)).flash,
      isFalse,
    );
  });

  testWidgets('moving the selection ends the flash at once', (tester) async {
    final log = _Log();
    final rig = await _pump(tester, log);
    await _step(tester, rig, 1);
    await _hold(tester, rig);
    await _press(tester, rig, WheelButton.centre); // Play Next
    expect(log.calls, ['playNext(B)']);
    expect(_row(tester, 'B').selection, RowSelection.flash);
    await _step(tester, rig, 1);
    expect(_row(tester, 'B').selection, RowSelection.none);
    expect(_row(tester, 'C').selection, RowSelection.selected);
  });

  testWidgets('a choice that failed does not flash the row', (tester) async {
    final log = _Log()..succeed = false;
    final rig = await _pump(tester, log);
    await _step(tester, rig, 1);
    await _hold(tester, rig);
    await _press(tester, rig, WheelButton.centre);
    expect(log.calls, ['playNext(B)']);
    expect(_menuOpen(), isFalse);
    expect(_row(tester, 'B').selection, RowSelection.selected);
  });

  testWidgets('a tap on a choice chooses it; a tap on the scrim cancels', (
    tester,
  ) async {
    final log = _Log();
    final rig = await _pump(tester, log);
    await _step(tester, rig, 1);
    await _hold(tester, rig);
    await tester.tap(find.text('Add to Queue'));
    await tester.pump();
    expect(log.calls, ['addToQueue(B)']);
    await tester.pump(rowFlashHold);
    await _hold(tester, rig);
    await tester.tapAt(const Offset(10, 440));
    await tester.pump();
    expect(_menuOpen(), isFalse);
    expect(log.calls, ['addToQueue(B)']);
  });

  testWidgets('a screen pushed over the list takes the hold away and closes '
      'the menu; it comes back with the list', (tester) async {
    final log = _Log();
    final rig = await _pump(tester, log);
    await _step(tester, rig, 1);
    await _hold(tester, rig);
    rig.container
        .read(shellProvider.notifier)
        .push(ShellPage(name: 'x', builder: (_) => const StandInScreen('X')));
    await settle(tester);
    expect(rig.bus.holdMs.containsKey(WheelButton.centre), isFalse);
    rig.container.read(shellProvider.notifier).pop();
    await settle(tester);
    expect(_menuOpen(), isFalse);
    expect(rig.bus.holdMs[WheelButton.centre], 500);
  });

  testWidgets('a held Select dismisses a panel, as a press does', (
    tester,
  ) async {
    final log = _Log();
    final rig = await _pump(tester, log);
    await _step(tester, rig, 1); // B: the centre holds here
    unawaited(
      rig.container
          .read(shellProvider.notifier)
          .showPanel(title: "Can't add", message: 'x'),
    );
    await tester.pump();
    await _hold(tester, rig);
    expect(rig.container.read(shellProvider).panel, isNull);
    expect(_menuOpen(), isFalse, reason: 'the hold went to the panel');
  });

  testWidgets('the screen reader has More options on a row with a menu only', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    final log = _Log();
    await _pump(tester, log);
    final id = CustomSemanticsAction.getIdentifier(
      const CustomSemanticsAction(label: rowMenuActionLabel),
    );
    List<int> actionsOf(String title) =>
        tester
            .getSemantics(
              find.byWidgetPredicate((w) => w is NeupodRow && w.title == title),
            )
            .getSemanticsData()
            .customSemanticsActionIds ??
        const [];
    expect(actionsOf('B'), contains(id));
    expect(actionsOf('A'), isNot(contains(id)));
    handle.dispose();
  });

  group('move mode', () {
    List<String> shown(WidgetTester tester) {
      final rows = tester
          .widgetList<NeupodRow>(
            find.descendant(
              of: find.byType(NeupodList),
              matching: find.byType(NeupodRow),
            ),
          )
          .toList();
      final ys = {
        for (final r in rows) r.title: tester.getTopLeft(find.byWidget(r)).dy,
      };
      return ys.keys.toList()..sort((a, b) => ys[a]!.compareTo(ys[b]!));
    }

    testWidgets('the wheel moves the picked row; Select drops it', (
      tester,
    ) async {
      final log = _Log();
      final controller = NeupodListController();
      final rig = await _pump(tester, log, controller: controller);
      controller.startMove(1); // B
      await tester.pump();
      expect(controller.moving, isTrue);
      expect(rig.bus.holdMs.containsKey(WheelButton.centre), isFalse);
      final before = rig.haptics.played.length;
      await _step(tester, rig, 2);
      expect(shown(tester), ['A', 'C', 'D', 'B', 'E']);
      // The picked row is drawn lifted: the flash's bar, no tick.
      expect(_row(tester, 'B').selection, RowSelection.lifted);
      expect(
        tester.widget<SelectionBar>(find.byType(SelectionBar)).flash,
        isTrue,
      );
      expect(rig.bus.semantics.value.label, 'Moving');
      // E is not movable: B stops above it, with the end haptic once.
      await _step(tester, rig, 1);
      await _step(tester, rig, 1);
      expect(shown(tester), ['A', 'C', 'D', 'B', 'E']);
      expect(rig.haptics.played.sublist(before), [
        FeedbackKind.detent,
        FeedbackKind.endReached,
      ]);
      await _step(tester, rig, -3);
      expect(shown(tester), ['B', 'A', 'C', 'D', 'E']);
      await _press(tester, rig, WheelButton.centre);
      expect(log.calls, ['move(1, 0, after null)']);
      expect(controller.moving, isFalse);
      // This owner ignores the move: its own order comes back, with the bar
      // on the row, and move mode can start again.
      await tester.pump();
      expect(shown(tester), ['A', 'B', 'C', 'D', 'E']);
      expect(_row(tester, 'B').selection, RowSelection.selected);
      controller.startMove(1);
      await tester.pump();
      expect(controller.moving, isTrue);
    });

    testWidgets('an owner that applies the move keeps the new order', (
      tester,
    ) async {
      final controller = NeupodListController();
      final rig = await pumpShell(
        tester,
        home: (_) => _Reorderable(controller: controller),
      );
      controller.startMove(0); // A
      await tester.pump();
      await _step(tester, rig, 2);
      await _press(tester, rig, WheelButton.centre);
      // Until the owner answers, the new order shows.
      expect(shown(tester), ['B', 'C', 'A', 'D']);
      await tester.pump(const Duration(milliseconds: 20));
      await tester.pump();
      expect(shown(tester), ['B', 'C', 'A', 'D']);
      expect(_row(tester, 'A').selection, RowSelection.selected);
      // The owner is told the moved row and the row now above it: the
      // anchor `QueueActions.move(afterEntryId:)` takes.
      final owner = tester.state<_ReorderableState>(find.byType(_Reorderable));
      expect(owner.moves.single.id, 'A');
      expect(owner.moves.single.afterId, 'C');
      controller.startMove(2);
      await tester.pump();
      expect(controller.moving, isTrue);
    });

    testWidgets('an owner whose move fails gets its order back', (
      tester,
    ) async {
      final controller = NeupodListController();
      final rig = await pumpShell(
        tester,
        home: (_) => _Reorderable(controller: controller, fail: true),
      );
      controller.startMove(0);
      await tester.pump();
      await _step(tester, rig, 1);
      await _press(tester, rig, WheelButton.centre);
      expect(shown(tester), ['B', 'A', 'C', 'D']);
      await tester.pump(const Duration(milliseconds: 20));
      await tester.pump();
      expect(shown(tester), ['A', 'B', 'C', 'D']);
      expect(_row(tester, 'A').selection, RowSelection.selected);
    });

    testWidgets('a screen pushed mid-move puts the row back and moves '
        'nothing', (tester) async {
      final log = _Log();
      final controller = NeupodListController();
      final rig = await _pump(tester, log, controller: controller);
      controller.startMove(1);
      await tester.pump();
      await _step(tester, rig, 2);
      rig.container
          .read(shellProvider.notifier)
          .push(ShellPage(name: 'x', builder: (_) => const StandInScreen('X')));
      await settle(tester);
      rig.container.read(shellProvider.notifier).pop();
      await settle(tester);
      expect(controller.moving, isFalse);
      expect(shown(tester), ['A', 'B', 'C', 'D', 'E']);
      expect(log.calls, isEmpty);
      expect(_row(tester, 'B').selection, RowSelection.selected);
    });

    testWidgets('Menu puts the row back and moves nothing', (tester) async {
      final log = _Log();
      final controller = NeupodListController();
      final rig = await _pump(tester, log, controller: controller);
      controller.startMove(2); // C
      await tester.pump();
      await _step(tester, rig, -2);
      expect(shown(tester), ['C', 'A', 'B', 'D', 'E']);
      await _press(tester, rig, WheelButton.menu);
      expect(shown(tester), ['A', 'B', 'C', 'D', 'E']);
      expect(log.calls, isEmpty);
      expect(_row(tester, 'C').selection, RowSelection.selected);
      expect(rig.container.read(shellProvider).pages, hasLength(1));
    });

    testWidgets('dropped where it was picked up: no move', (tester) async {
      final log = _Log();
      final controller = NeupodListController();
      final rig = await _pump(tester, log, controller: controller);
      controller.startMove(0);
      await tester.pump();
      await _press(tester, rig, WheelButton.centre);
      expect(log.calls, isEmpty);
      expect(controller.moving, isFalse);
    });

    testWidgets('a row that is not movable is not picked up', (tester) async {
      final log = _Log();
      final controller = NeupodListController();
      final rig = await _pump(tester, log, controller: controller);
      controller.startMove(4); // E
      await tester.pump();
      expect(controller.moving, isFalse);
      await _step(tester, rig, 1);
      expect(_row(tester, 'B').selection, RowSelection.selected);
    });

    testWidgets('a Move choice in a row menu picks the row up', (tester) async {
      final log = _Log();
      final controller = NeupodListController();
      final rig = await pumpShell(
        tester,
        home: (_) => ShellFrame(
          title: 'Up Next',
          body: NeupodList(
            indexed: false,
            controller: controller,
            onMove: (m) =>
                log.calls.add('move(${m.from}, ${m.to}, after ${m.afterId})'),
            items: [
              for (final r in const ['A', 'B', 'C'])
                NeupodListItem.row(
                  height: 56,
                  title: r,
                  id: r,
                  movable: true,
                  menu: RowMenuSpec(
                    title: r,
                    entries: const [RowMenuEntry.move('Move')],
                  ),
                ),
            ],
          ),
        ),
      );
      await _hold(tester, rig);
      await _press(tester, rig, WheelButton.centre); // Move
      expect(_menuOpen(), isFalse);
      expect(controller.moving, isTrue);
      await _step(tester, rig, 2);
      await _press(tester, rig, WheelButton.centre);
      expect(log.calls, ['move(0, 2, after C)']);
    });
  });
}

/// An owner that applies a move to its rows (or fails to).
class _Reorderable extends StatefulWidget {
  const _Reorderable({required this.controller, this.fail = false});

  final NeupodListController controller;
  final bool fail;

  @override
  State<_Reorderable> createState() => _ReorderableState();
}

class _ReorderableState extends State<_Reorderable> {
  List<String> rows = ['A', 'B', 'C', 'D'];
  final List<NeupodMove> moves = [];

  Future<void> _move(NeupodMove m) async {
    moves.add(m);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    if (widget.fail) throw StateError('stale entry');
    setState(() {
      final next = [...rows];
      next.insert(m.to, next.removeAt(m.from));
      rows = next;
    });
  }

  @override
  Widget build(BuildContext context) => ShellFrame(
    title: 'Up Next',
    body: NeupodList(
      indexed: false,
      controller: widget.controller,
      onMove: _move,
      items: [
        for (final r in rows)
          NeupodListItem.row(height: 56, title: r, id: r, movable: true),
      ],
    ),
  );
}
