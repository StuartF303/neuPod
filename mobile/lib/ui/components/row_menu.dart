// SPDX-License-Identifier: MPL-2.0

/// The row menu (owner decision 22): holding Select on a row opens a small
/// menu of what can be done with it, `Play Next`, `Add to Queue`,
/// `Add to On-The-Go` on a browse row, styled like the device's Now Playing
/// menu (page 2, `app/ui/ui_nowplaying.c`): the row's name over list rows
/// with the selection bar. It sits over the list on a scrim, in the panel's
/// box (the device view's centred panel), so the row it is about stays in
/// view under it.
///
/// Pure drawing: `NeupodList` holds the state, takes the wheel (it moves the
/// bar, Select chooses, Menu cancels) and draws this over itself.
library;

import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:neupod/domain/wheel/wheel_events.dart';
import 'package:neupod/ui/components/list_row.dart';
import 'package:neupod/ui/components/neupod_screen.dart';
import 'package:neupod/ui/style/neupod_style.dart';
import 'package:neupod/ui/style/neupod_type.dart';
import 'package:neupod/ui/style/skins.dart';

/// One choice of a row menu.
@immutable
class RowMenuEntry {
  /// A choice titled [title]; [onSelect] does it and returns whether it
  /// worked (the row then flashes with a tick, as the device confirms an
  /// add). Null [onSelect]: the choice is greyed and Select does nothing.
  const RowMenuEntry(this.title, {this.onSelect, this.startsMove = false});

  /// A choice that picks the row up to move it with the wheel (Up Next's
  /// `Move`, decision 22): the list's move mode.
  const RowMenuEntry.move(this.title) : onSelect = null, startsMove = true;

  /// The words.
  final String title;

  /// Does it; true when it worked.
  final Future<bool> Function()? onSelect;

  /// Picks the row up (move mode) instead of [onSelect].
  final bool startsMove;

  /// Whether Select does anything.
  bool get enabled => startsMove || onSelect != null;
}

/// What a row's hold opens: [title] (the row's name) over [entries].
@immutable
class RowMenuSpec {
  /// A menu.
  const RowMenuSpec({
    required this.title,
    required this.entries,
    this.available,
  });

  /// The row's name, at the top.
  final String title;

  /// The choices, top to bottom.
  final List<RowMenuEntry> entries;

  /// Asked when the hold takes effect; false: no menu (an album none of
  /// whose songs can play, as a song that cannot play has none). Null:
  /// always.
  final Future<bool> Function()? available;
}

/// The words of the screen reader's action that opens a row's menu, the
/// same menu a held Select opens.
const String rowMenuActionLabel = 'More options';

/// The state and the wheel rules of an open row menu, shared by the screens
/// that host one (the list, Search's results, Cover Flow): the wheel moves
/// the bar (a detent a step, the end haptic once), Select chooses, Menu
/// cancels, Play/Pause, Previous and Next are left to the shell.
class RowMenuDriver {
  /// A driver that calls [changed] whenever what it shows changes.
  RowMenuDriver({required this.changed});

  /// Redraw.
  final VoidCallback changed;

  RowMenuSpec? _spec;
  int _selected = 0;
  bool _busy = false;
  bool _atEnd = false;

  /// The open menu, or null.
  RowMenuSpec? get spec => _spec;

  /// Whether a menu is open.
  bool get isOpen => _spec != null;

  /// The choice on the bar.
  int get selected => _selected;

  /// A choice is being done.
  bool get busy => _busy;

  /// Opens [spec], after asking its `available`.
  Future<bool> open(RowMenuSpec spec) async {
    final ok = await (spec.available?.call() ?? Future.value(true));
    if (!ok) return false;
    _spec = spec;
    _selected = 0;
    _atEnd = false;
    changed();
    return true;
  }

  /// Closes it, with nothing done.
  void close() {
    if (_spec == null) return;
    _spec = null;
    _busy = false;
    changed();
  }

  /// A wheel event while open: true when used. A step moves the bar
  /// ([detent], [endReached]); Select chooses ([chosen] gets the outcome);
  /// Menu closes; Play/Pause, Previous and Next are not used (the shell
  /// drives the player); the rest (the release of the hold) is swallowed.
  bool onWheel(
    WheelEvent event, {
    required void Function() detent,
    required void Function() endReached,
    required void Function(RowMenuOutcome outcome) chosen,
  }) {
    final spec = _spec!;
    switch (event) {
      case WheelStep(:final steps):
        return _step(spec, steps, detent, endReached);
      case WheelPress(button: WheelButton.centre):
        unawaited(choose(_selected).then(chosen));
        return true;
      case WheelPress(button: WheelButton.menu):
        close();
        return true;
      case WheelPress():
        return false;
      case _:
        return true;
    }
  }

  bool _step(
    RowMenuSpec spec,
    int steps,
    void Function() detent,
    void Function() endReached,
  ) {
    final to = (_selected + steps).clamp(0, spec.entries.length - 1);
    if (to == _selected) {
      if (!_atEnd) endReached(); // once, as in a list
      _atEnd = true;
    } else {
      _atEnd = false;
      detent();
      _selected = to;
      changed();
    }
    return true;
  }

  /// Moves the bar [steps] choices (the wheel).
  bool step(
    int steps, {
    required void Function() detent,
    required void Function() endReached,
  }) => _step(_spec!, steps, detent, endReached);

  /// Puts the bar on choice [i] (a tap).
  void select(int i) {
    final spec = _spec;
    if (spec == null || i < 0 || i >= spec.entries.length) return;
    _selected = i;
    changed();
  }

  /// Chooses choice [i] (Select or a tap). A greyed choice does nothing. A
  /// `Move` choice closes the menu and returns [RowMenuOutcome.move]; any
  /// other closes it when done and returns whether it worked.
  Future<RowMenuOutcome> choose(int i) async {
    final spec = _spec;
    if (spec == null || _busy || i < 0 || i >= spec.entries.length) {
      return RowMenuOutcome.nothing;
    }
    final entry = spec.entries[i];
    if (!entry.enabled) return RowMenuOutcome.nothing;
    if (entry.startsMove) {
      close();
      return RowMenuOutcome.move;
    }
    _busy = true;
    var worked = false;
    try {
      worked = await entry.onSelect!();
    } on Object catch (e) {
      debugPrint('neupod: row menu "${entry.title}" failed: $e');
    }
    _busy = false;
    if (_spec == spec) close();
    return worked ? RowMenuOutcome.worked : RowMenuOutcome.failed;
  }

  /// What the screen reader says about the wheel while it is open.
  ({String label, String value, String increased, String decreased})
  describe() {
    final spec = _spec!;
    final n = spec.entries.length;
    String say(int i) {
      final e = spec.entries[i];
      return '${e.title}${e.enabled ? '' : ', dimmed'}, ${i + 1} of $n';
    }

    return (
      label: spec.title,
      value: say(_selected),
      increased: _selected + 1 < n ? say(_selected + 1) : '',
      decreased: _selected > 0 ? say(_selected - 1) : '',
    );
  }
}

/// What choosing a row menu's choice came to.
enum RowMenuOutcome {
  /// Nothing (greyed, busy, or no menu).
  nothing,

  /// It worked: the row flashes with a tick.
  worked,

  /// It failed.
  failed,

  /// `Move`: pick the row up.
  move,
}

/// The menu drawn over a list: a scrim and a box with [spec]'s title and
/// rows, [selected] on the bar.
class RowMenu extends StatelessWidget {
  /// The menu for [spec].
  const RowMenu({
    required this.spec,
    required this.selected,
    this.onTap,
    this.onCancel,
    super.key,
  });

  /// What it shows.
  final RowMenuSpec spec;

  /// The row on the bar.
  final int selected;

  /// A tap on a choice (direct touch).
  final ValueChanged<int>? onTap;

  /// A tap on the scrim: the menu goes, as Menu does.
  final VoidCallback? onCancel;

  @override
  Widget build(BuildContext context) {
    final theme = NeupodTheme.of(context);
    final skin = theme.style.panel;
    final type = NeupodType(theme.tier);
    final n = spec.entries.length;
    final title = NeupodText(spec.title, type.body(skin.title));
    final heading = skin.titleStrip != null
        ? SkinBox(
            skin: skin.titleStrip!,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
              child: Center(child: title),
            ),
          )
        : Padding(
            padding: EdgeInsets.fromLTRB(
              skin.padding.left,
              skin.padding.top,
              skin.padding.right,
              skin.gap,
            ),
            child: Center(child: title),
          );
    final rows = [
      for (var i = 0; i < n; i++)
        NeupodRow(
          title: spec.entries[i].title,
          // Greyed as the device dims a row (`out->dim`): the bar still
          // lands on it, and Select does nothing.
          disabledReason: spec.entries[i].enabled ? null : '',
          selection: i == selected ? RowSelection.selected : RowSelection.none,
          position: '${i + 1} of $n',
          onTap: onTap == null ? null : () => onTap!(i),
        ),
    ];
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onCancel,
      child: ColoredBox(
        color: skin.scrim,
        child: Center(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () {},
            child: Semantics(
              scopesRoute: true,
              namesRoute: true,
              explicitChildNodes: true,
              label: spec.title,
              child: SizedBox(
                width: PanelSkin.width,
                child: SkinBox(
                  skin: skin.box,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(skin.box.radius),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        heading,
                        Flexible(
                          child: Padding(
                            padding: EdgeInsets.symmetric(
                              horizontal: theme.style.list.padX,
                            ),
                            child: _RowWindow(
                              rows: rows,
                              selected: selected,
                              rowHeight: theme.tier.rowHeight,
                            ),
                          ),
                        ),
                        SizedBox(height: theme.style.list.padX),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The menu's rows, or, when they do not all fit (a long menu at the larger
/// text tiers), as many whole rows as fit, moved to keep [selected] in view,
/// as a list shows whole rows only.
class _RowWindow extends StatelessWidget {
  const _RowWindow({
    required this.rows,
    required this.selected,
    required this.rowHeight,
  });

  final List<Widget> rows;
  final int selected;
  final double rowHeight;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, c) {
      final n = rows.length;
      final fit = (c.maxHeight / rowHeight).floor().clamp(1, n);
      if (fit >= n) {
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: rows,
        );
      }
      final first = (selected - fit + 1).clamp(0, n - fit);
      return SizedBox(
        height: fit * rowHeight,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: rows.sublist(first, first + fit),
        ),
      );
    },
  );
}
