// SPDX-License-Identifier: MPL-2.0

/// Up Next, the queue (owner decision 22): opened from Now Playing's page 2
/// (its last row). The device has no queue screen, so it is built as the
/// device's nearest list, On-The-Go's (`ui_screen_playlist_view_create` in
/// `app/ui/ui_playlists.c`):
///
/// - two-line rows, the title over `Artist · Album`, as a playlist's songs;
///   the song playing first, then the songs to come in the order they will
///   play ([UpNext.upcoming]); the songs already played are not listed;
/// - the count of songs listed in the status bar's left slot, as a
///   playlist's (`fmt_count`);
/// - a last row, `Clear Queue`, with a chevron, only while there is
///   something after the song playing (On-The-Go's `Clear On-The-Go` row is
///   there only while the list has songs). Select asks first with the
///   firmware's question screen (`ui_confirm_create("Clear", ...)`,
///   Select = Clear, Menu = Keep); yes clears everything after the song
///   playing, which plays on ([QueueActions.clearAfterCurrent]);
/// - holding Select on a song (`UI_SELHOLD_MS`) opens `Move`, `Remove` and
///   `Play Next` (decision 22). Move picks the row up: the wheel moves it
///   among the songs to come, Select drops it after the row above it
///   ([NeupodMove.afterId], [QueueActions.move]), Menu puts it back. Play
///   Next moves it right after the song playing. On the song playing, Move
///   and Play Next are greyed (it is already playing); Remove moves on as
///   Next does.
///
/// A queue edit the engine gave up on ([QueueEditGaveUp]) says nothing and
/// leaves the list as the queue is, as the browse rows' menu does (#216);
/// any other failure is the centred panel.
library;

import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:neupod/app/playback_providers.dart';
import 'package:neupod/domain/playback/queue_actions.dart';
import 'package:neupod/domain/playback/queue_controller.dart'
    show QueueEditGaveUp;
import 'package:neupod/ui/components/row_menu.dart';
import 'package:neupod/ui/screens/browse/browse_common.dart';
import 'package:neupod/ui/screens/browse/confirm_screen.dart';
import 'package:neupod/ui/screens/shell/neupod_list.dart';
import 'package:neupod/ui/screens/shell/shell_frame.dart';
import 'package:neupod/ui/screens/shell/shell_state.dart';
import 'package:neupod/ui/style/neupod_style.dart';
import 'package:neupod/ui/style/text_tier.dart';

/// The words of the last row.
const String clearQueueTitle = 'Clear Queue';

/// The question's large line (as `Clear On-The-Go?`).
const String clearQueueHead = 'Clear Queue?';

/// The question's small line: what comes off (as On-The-Go's
/// `%u %s come off the list.`).
String clearQueueSub(int n) =>
    '$n ${n == 1 ? 'song' : 'songs'} come off the queue.';

/// The id of the Clear Queue row in the list (the songs' ids are ints).
const Object _clearRowId = 'clear-queue';

/// The queue screen.
class UpNextScreen extends ConsumerStatefulWidget {
  /// Up Next.
  const UpNextScreen({super.key});

  @override
  ConsumerState<UpNextScreen> createState() => _UpNextScreenState();
}

class _UpNextScreenState extends ConsumerState<UpNextScreen> {
  final NeupodListController _list = NeupodListController();

  // The rows are made again only when the queue (or the text tier) changes:
  // new items put a picked-up row back and close an open menu, so a rebuild
  // for anything else must hand the list the same items.
  UpNext? _builtFor;
  TextTier? _builtTier;
  List<NeupodListItem> _items = const [];

  QueueActions get _actions => ref.read(queueActionsProvider);

  @override
  Widget build(BuildContext context) {
    final upNext =
        ref.watch(upNextProvider).value ??
        ref.read(queueActionsProvider).upNext;
    final current = upNext.current;
    final upcoming = upNext.upcoming.length;
    final listed = current == null ? 0 : 1 + upcoming;
    return ShellFrame(
      title: ShellDestination.upNext.title,
      context: listed == 0 ? null : groupedCount(listed),
      body: BrowseListBody(
        child: Builder(
          builder: (context) {
            final tier = NeupodTheme.of(context).tier;
            if (!identical(upNext, _builtFor) || tier != _builtTier) {
              _builtFor = upNext;
              _builtTier = tier;
              _items = _rows(upNext, tier);
            }
            return NeupodList(
              indexed: false,
              controller: _list,
              onMove: _onMove,
              items: _items,
            );
          },
        ),
      ),
    );
  }

  List<NeupodListItem> _rows(UpNext upNext, TextTier tier) {
    final current = upNext.current;
    if (current == null) return const [];
    final upcoming = upNext.upcoming.toList();
    return [
      _song(upNext[current], tier),
      for (final e in upcoming) _song(e, tier),
      if (upcoming.isNotEmpty)
        NeupodListItem.row(
          id: _clearRowId,
          height: tier.rowHeight,
          title: clearQueueTitle,
          chevron: true,
          onActivate: () => _askClear(upcoming.length),
        ),
    ];
  }

  NeupodListItem _song(UpNextEntry e, TextTier tier) {
    final t = e.track;
    final artist = t.artist ?? '';
    final album = t.album ?? '';
    return NeupodListItem.row(
      id: e.id,
      height: tier.row2Height,
      title: t.title ?? '',
      subtitle: '$artist · $album',
      movable: !e.isCurrent,
      menu: RowMenuSpec(
        title: t.title ?? '',
        entries: [
          if (e.isCurrent)
            const RowMenuEntry('Move')
          else
            const RowMenuEntry.move('Move'),
          RowMenuEntry('Remove', onSelect: () => _edit(_actions.remove(e.id))),
          RowMenuEntry(
            'Play Next',
            onSelect: e.isCurrent ? null : () => _edit(_actions.move(e.id)),
          ),
        ],
      ),
    );
  }

  /// A drop: after the row above it (the song playing, or a song to come).
  Future<void> _onMove(NeupodMove m) async {
    final id = m.id;
    if (id is! int) return;
    final after = m.afterId;
    await _edit(_actions.move(id, afterEntryId: after is int ? after : null));
  }

  /// Runs a queue edit: true when it was made.
  Future<bool> _edit(Future<void> edit) async {
    try {
      await edit;
      return true;
    } on QueueEditGaveUp catch (e) {
      // The engine kept moving on while the edit was made; nothing changed.
      // The firmware has no message for it: no panel, and no flash.
      debugPrint('neupod: queue edit not applied: $e');
      return false;
    } on Object catch (e) {
      debugPrint('neupod: queue edit failed: $e');
      if (mounted) {
        unawaited(
          ref
              .read(shellProvider.notifier)
              .showPanel(
                title: "Can't change",
                message: "The queue couldn't be changed.",
              ),
        );
      }
      return false;
    }
  }

  void _askClear(int n) => pushScreen(
    ref,
    'Clear',
    (_) => ConfirmScreen(
      title: 'Clear',
      head: clearQueueHead,
      sub: clearQueueSub(n),
      yesWord: 'Clear',
      noWord: 'Keep',
      onYes: () => unawaited(_edit(_actions.clearAfterCurrent())),
    ),
  );
}
