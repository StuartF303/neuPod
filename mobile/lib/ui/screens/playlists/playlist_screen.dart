// SPDX-License-Identifier: MPL-2.0

/// One list of Music > Playlists, as the device's
/// (`ui_screen_playlist_view_create` in `app/ui/ui_playlists.c`): two-line
/// rows, the title over the artist or the folder (`Artist · 12 plays` in
/// Most played, the stars at the right in Top rated); the count in the
/// status bar (`128+` when the list was cut); an empty list is the device's
/// full pane (`pv_pane`). Select on a song plays the whole list from it,
/// greyed rows left out (`play_from`). A greyed row carries its reason at the
/// right and Select opens nothing (owner decision 19, in place of the
/// device's toast).
///
/// **On-The-Go**, as the device's: holding Select on a song takes it off
/// (`UI_SELHOLD_MS`; the bar flashes with a tick, UI styles "Removed from
/// On-The-Go"), and a last row, `Clear On-The-Go`, asks first
/// (`Clear On-The-Go?`, `n songs come off the list.`, Select = Clear,
/// Menu = Keep). The app adds `Save as Playlist` (the name typed with the
/// wheel) and `Export Playlist` before it.
///
/// **A named playlist** (the app's own; the device only reads its playlist
/// files): holding Select on a song opens the row menu, Play Next, Add to
/// Queue, Add to On-The-Go (owner decision 22), then `Move` (the list's move
/// mode: the wheel moves it, Select drops it, Menu puts it back) and
/// `Remove`. The last rows are `Rename Playlist`, `Export Playlist` and
/// `Delete Playlist` (asks first).
///
/// **A smart list**: holding Select on a song opens the row menu; the last
/// row is `Export Playlist`.
library;

import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:neupod/app/library_view_providers.dart';
import 'package:neupod/app/playlist_providers.dart';
import 'package:neupod/domain/playlists/playlist.dart';
import 'package:neupod/ui/components/row_menu.dart';
import 'package:neupod/ui/device/device_feedback.dart';
import 'package:neupod/ui/screens/browse/browse_common.dart';
import 'package:neupod/ui/screens/browse/confirm_screen.dart';
import 'package:neupod/ui/screens/playlists/playlist_name_screen.dart';
import 'package:neupod/ui/screens/playlists/playlist_pane.dart';
import 'package:neupod/ui/screens/playlists/playlist_words.dart';
import 'package:neupod/ui/screens/shell/neupod_list.dart';
import 'package:neupod/ui/screens/shell/screen_scope.dart';
import 'package:neupod/ui/screens/shell/shell_frame.dart';
import 'package:neupod/ui/screens/shell/shell_state.dart';
import 'package:neupod/ui/screens/shell/status_message.dart';
import 'package:neupod/ui/style/icons/neupod_glyphs.dart';
import 'package:neupod/ui/style/neupod_style.dart';

/// What the On-The-Go list says after a song is taken off or the list is
/// cleared (`pv_tick`, `clear_yes`).
const String removedFromOnTheGo = 'Removed from On-The-Go';
const String onTheGoCleared = 'On-The-Go cleared';

/// One list.
class PlaylistScreen extends ConsumerStatefulWidget {
  /// The list [list], titled [name] until it is read.
  const PlaylistScreen({required this.list, required this.name, super.key});

  final PlaylistRef list;
  final String name;

  @override
  ConsumerState<PlaylistScreen> createState() => _PlaylistScreenState();
}

class _PlaylistScreenState extends ConsumerState<PlaylistScreen> {
  final NeupodListController _list = NeupodListController();
  PlaylistContents? _contents;
  StreamSubscription<void>? _changes;
  ScreenHandle? _handle;
  int _loads = 0;

  /// A remove or clear is out (`otg_pending`): one at a time.
  bool _busy = false;

  PlaylistKind get _kind => widget.list.kind;

  @override
  void initState() {
    super.initState();
    _changes = ref.read(playlistActionsProvider).changes.listen((_) {
      unawaited(_load());
    });
    unawaited(_load());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final handle = ScreenScope.maybeOf(context);
    if (handle != _handle) {
      _handle?.isTop.removeListener(_onTop);
      _handle = handle;
      handle?.isTop.addListener(_onTop);
    }
  }

  @override
  void dispose() {
    _handle?.isTop.removeListener(_onTop);
    unawaited(_changes?.cancel());
    super.dispose();
  }

  /// Back on top: read again (`pv_resume`: the plays or the library may have
  /// changed while Now Playing was on top).
  void _onTop() {
    if (_handle?.isTop.value ?? false) unawaited(_load());
  }

  Future<void> _load() async {
    final token = ++_loads;
    try {
      final c = await ref.read(playlistActionsProvider).open(widget.list);
      if (mounted && token == _loads) setState(() => _contents = c);
    } on Object catch (e) {
      debugPrint('neupod: playlist ${widget.list} not read: $e');
      // A screen on its way out (its list just deleted) says nothing.
      if (!mounted || token != _loads || !(_handle?.isTop.value ?? true)) {
        return;
      }
      unawaited(
        ref
            .read(shellProvider.notifier)
            .showPanel(title: openFailedTitle, message: openFailedMessage),
      );
    }
  }

  void _say(String text) => ref.read(statusMessageProvider.notifier).say(text);

  /// A change that did not happen: a write that failed gets a panel, any
  /// other refusal the status bar (the device toasts them all).
  void _refused(PlaylistStatus s) {
    if (s == PlaylistStatus.error) {
      unawaited(
        ref
            .read(shellProvider.notifier)
            .showPanel(title: saveFailedTitle, message: s.text),
      );
    } else {
      _say(s.text);
    }
  }

  // ---- On-The-Go ---------------------------------------------------------

  /// Held Select on On-The-Go's song [i] (`pv_tick`): takes it off.
  Future<void> _removeFromOnTheGo(int i) async {
    if (_busy) return;
    _busy = true;
    final PlaylistStatus s;
    try {
      s = await ref.read(playlistActionsProvider).removeFromOnTheGo(i);
    } finally {
      _busy = false;
    }
    if (!mounted) return;
    if (s != PlaylistStatus.ok) return _refused(s);
    ref.read(deviceFeedbackProvider).detent(); // ui_feedback_step()
    await _load();
    if (!mounted) return;
    // The bar stays at the same place (`keep_sel`) and confirms there, once
    // the list shows the new rows.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _list.flash(i.clamp(0, (_contents?.items.length ?? 1) - 1));
    });
  }

  void _askClear(int n) => pushScreen(
    ref,
    'Clear',
    (_) => ConfirmScreen(
      title: 'Clear',
      head: clearOnTheGoHead,
      sub: clearOnTheGoSub(n),
      yesWord: 'Clear',
      noWord: 'Keep',
      onYes: () => unawaited(_clear()),
    ),
  );

  Future<void> _clear() async {
    final s = await ref.read(playlistActionsProvider).clearOnTheGo();
    if (!mounted) return;
    if (s != PlaylistStatus.ok) return _refused(s);
    _say(onTheGoCleared);
  }

  void _saveAs(int row) => pushScreen(
    ref,
    saveAsTitle,
    (_) => PlaylistNameScreen(
      title: saveAsTitle,
      onDone: (name) async =>
          (await ref.read(playlistActionsProvider).saveOnTheGoAs(name)).status,
      onSaved: () => _list.flash(row),
    ),
  );

  // ---- named playlists ---------------------------------------------------

  void _rename(String name) => pushScreen(
    ref,
    renameTitle,
    (_) => PlaylistNameScreen(
      title: renameTitle,
      initial: name,
      onDone: (n) =>
          ref.read(playlistActionsProvider).renamePlaylist(widget.list, n),
    ),
  );

  void _askDelete(String name) => pushScreen(
    ref,
    'Delete',
    (_) => ConfirmScreen(
      title: 'Delete',
      head: deleteHead,
      sub: deleteSub(name),
      yesWord: 'Delete',
      noWord: 'Keep',
      onYes: () => unawaited(_delete()),
    ),
  );

  /// Deletes the list. Its screen goes first (back to Playlists), so it
  /// never tries to read a list that is gone; a failure says so there.
  Future<void> _delete() async {
    final shell = ref.read(shellProvider.notifier);
    final actions = ref.read(playlistActionsProvider);
    final say = ref.read(statusMessageProvider.notifier);
    shell.pop();
    final s = await actions.deletePlaylist(widget.list);
    if (s == PlaylistStatus.ok) return;
    if (s == PlaylistStatus.error) {
      await shell.showPanel(title: saveFailedTitle, message: s.text);
    } else {
      say.say(s.text);
    }
  }

  Future<void> _export(int row) async {
    final PlaylistStatus? s;
    try {
      s = await ref.read(playlistActionsProvider).exportPlaylist(widget.list);
    } on Object catch (e) {
      debugPrint('neupod: export failed: $e');
      if (mounted) _exportFailed();
      return;
    }
    if (!mounted || s == null) return; // the save dialog was cancelled
    if (s == PlaylistStatus.ok) {
      _list.flash(row);
    } else {
      _exportFailed();
    }
  }

  void _exportFailed() => unawaited(
    ref
        .read(shellProvider.notifier)
        .showPanel(title: exportFailedTitle, message: exportFailedMessage),
  );

  /// The row menu of song [i] of a named playlist: the queue's and
  /// On-The-Go's (greyed on a row with nothing to play), Move and Remove.
  RowMenuSpec _namedMenu(PlaylistItem item, int i) {
    final song = item.song;
    final base = song != null && item.playable
        ? queueRowMenu(ref, title: item.title, songs: (_) async => [song])
        : null;
    return RowMenuSpec(
      title: item.title,
      entries: [
        ...?base?.entries,
        if (base == null) ...const [
          RowMenuEntry('Play Next'),
          RowMenuEntry('Add to Queue'),
          RowMenuEntry('Add to On-The-Go'),
        ],
        const RowMenuEntry.move('Move'),
        RowMenuEntry(
          'Remove',
          onSelect: () async {
            final s = await ref
                .read(playlistActionsProvider)
                .removeFromPlaylist(widget.list, i);
            if (s != PlaylistStatus.ok) _refused(s);
            return s == PlaylistStatus.ok;
          },
        ),
      ],
    );
  }

  // ---- build -------------------------------------------------------------

  /// Row ids that stay with an entry as the list changes: a song may be in a
  /// playlist twice, so the n-th time it is there is part of it.
  static List<Object> _ids(List<PlaylistItem> items) {
    final seen = <String, int>{};
    return [
      for (final (i, item) in items.indexed)
        () {
          final key =
              item.entry?.path ?? item.song?.id ?? (item.entry?.line ?? '#$i');
          final n = seen[key] = (seen[key] ?? 0) + 1;
          return 'e:$key:$n';
        }(),
    ];
  }

  List<NeupodListItem> _items(BuildContext context, PlaylistContents c) {
    final tier = NeupodTheme.of(context).tier;
    final items = c.items;
    final ids = _ids(items);
    final playable = c.playableSongs;
    final rows = <NeupodListItem>[];
    var before = 0; // playable songs before the row
    for (final (i, item) in items.indexed) {
      final song = item.song;
      final at = before;
      if (item.playable && song != null) before++;
      final subtitle = playlistSubtitle(_kind, item);
      rows.add(
        NeupodListItem.row(
          id: ids[i],
          height: tier.row2Height,
          title: item.title,
          subtitle: subtitle,
          disabledReason: item.playable ? null : playlistReason(item),
          reasonGlyph: song != null
              ? songReasonGlyph(song)
              : NeupodGlyph.playOff,
          rating: _kind == PlaylistKind.topRated ? item.stars : null,
          onActivate: song == null || !item.playable
              ? null
              : () => unawaited(playFrom(ref, playable, song, at: at)),
          onHold: _kind == PlaylistKind.onTheGo
              ? () => unawaited(_removeFromOnTheGo(i))
              : null,
          menu: switch (_kind) {
            PlaylistKind.onTheGo => null,
            PlaylistKind.named => _namedMenu(item, i),
            _ => song != null && item.playable ? songRowMenu(ref, song) : null,
          },
          movable: _kind == PlaylistKind.named,
        ),
      );
    }
    final h = tier.rowHeight;
    NeupodListItem action(String title, VoidCallback onActivate) =>
        NeupodListItem.row(
          id: title,
          height: h,
          title: title,
          chevron: true,
          onActivate: onActivate,
        );
    switch (_kind) {
      case PlaylistKind.onTheGo:
        if (items.isNotEmpty) {
          final saveRow = rows.length;
          rows
            ..add(action(saveAsRow, () => _saveAs(saveRow)))
            ..add(action(exportRow, () => unawaited(_export(saveRow + 1))))
            ..add(action(clearOnTheGoRow, () => _askClear(items.length)));
        }
      case PlaylistKind.named:
        if (items.isEmpty) {
          rows.add(
            NeupodListItem.row(
              height: h,
              title: emptyHeading(_kind),
              disabledReason: '',
            ),
          );
        }
        rows.add(action(renameRow, () => _rename(c.name)));
        if (items.isNotEmpty) {
          final exportAt = rows.length;
          rows.add(action(exportRow, () => unawaited(_export(exportAt))));
        }
        rows.add(action(deleteRow, () => _askDelete(c.name)));
      case _:
        if (items.isNotEmpty) {
          final exportAt = rows.length;
          rows.add(action(exportRow, () => unawaited(_export(exportAt))));
        }
    }
    return rows;
  }

  @override
  Widget build(BuildContext context) {
    // A finished scan rebuilds the library: read the list again, so its rows
    // show what the scan found.
    ref.listen(libraryViewProvider, (was, now) {
      if (was?.isLoading == true && !now.isLoading && now.hasValue) {
        unawaited(_load());
      }
    });
    final c = _contents;
    final n = c?.items.length ?? 0;
    return ShellFrame(
      title: c?.name ?? widget.name,
      context: n == 0 ? null : playlistCount(n, capped: c!.cut),
      body: c == null
          ? const SizedBox.shrink()
          : c.items.isEmpty && _kind != PlaylistKind.named
          ? PlaylistPane(
              heading: emptyHeading(_kind),
              lines: emptyLines(_kind),
              keys: emptyKeys,
            )
          : BrowseListBody(
              child: Builder(
                builder: (context) => NeupodList(
                  indexed: false,
                  controller: _list,
                  items: _items(context, c),
                  onMove: (m) => ref
                      .read(playlistActionsProvider)
                      .moveInPlaylist(widget.list, m.from, m.to),
                ),
              ),
            ),
    );
  }
}
