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

import 'package:flutter/widgets.dart';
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
  const RowMenuSpec({required this.title, required this.entries});

  /// The row's name, at the top.
  final String title;

  /// The choices, top to bottom.
  final List<RowMenuEntry> entries;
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
                        Padding(
                          padding: EdgeInsets.symmetric(
                            horizontal: theme.style.list.padX,
                          ),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: rows,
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
