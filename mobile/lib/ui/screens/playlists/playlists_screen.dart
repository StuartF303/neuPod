// SPDX-License-Identifier: MPL-2.0

/// Music > Playlists, the list of lists, as the device's
/// (`ui_screen_playlists_create` in `app/ui/ui_playlists.c`, the rows of
/// `do_catalog` in `app/runtime/playlist_service.c`): On-The-Go, Recently
/// added, Most played, Top rated, Unplayed, then the named playlists by name,
/// each with its count at the right (`128+` where the count is a floor, none
/// where it is not known) and a chevron; the number of lists in the status
/// bar. Select opens a list. The counts are read again whenever the screen
/// comes back to the top (`pc_resume`) and after every change to a kept
/// playlist.
///
/// The app's own: holding Select on a list opens the row menu (owner
/// decision 22: Play Next, Add to Queue, Add to On-The-Go, with the last
/// greyed on On-The-Go itself), and a last row, `Import Playlist`, reads a
/// `.m3u` / `.m3u8` file through the system's picker into a new named
/// playlist and opens it. Lines no song of the library matches are kept and
/// greyed (the domain's `PlaylistImport.unresolved`); the status bar says
/// how many. A file cut at the device's read limit gets a panel.
library;

import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:neupod/app/playlist_providers.dart';
import 'package:neupod/domain/playlists/playlist.dart';
import 'package:neupod/ui/screens/browse/browse_common.dart';
import 'package:neupod/ui/screens/playlists/playlist_screen.dart';
import 'package:neupod/ui/screens/playlists/playlist_words.dart';
import 'package:neupod/ui/screens/shell/neupod_list.dart';
import 'package:neupod/ui/screens/shell/screen_scope.dart';
import 'package:neupod/ui/screens/shell/shell_frame.dart';
import 'package:neupod/ui/screens/shell/shell_state.dart';
import 'package:neupod/ui/screens/shell/status_message.dart';
import 'package:neupod/ui/style/neupod_style.dart';

/// Opens [ref]'s list, titled [name].
void openPlaylist(WidgetRef ref, PlaylistRef list, String name) =>
    pushScreen(ref, name, (_) => PlaylistScreen(list: list, name: name));

/// The list of lists.
class PlaylistsScreen extends ConsumerStatefulWidget {
  /// Music > Playlists.
  const PlaylistsScreen({super.key});

  @override
  ConsumerState<PlaylistsScreen> createState() => _PlaylistsScreenState();
}

class _PlaylistsScreenState extends ConsumerState<PlaylistsScreen> {
  List<PlaylistSummary>? _catalog;
  StreamSubscription<void>? _changes;
  ScreenHandle? _handle;
  int _loads = 0;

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

  /// Back on top: the counts again (`pc_resume`); the old ones stay on show
  /// until the new ones arrive.
  void _onTop() {
    if (_handle?.isTop.value ?? false) unawaited(_load());
  }

  Future<void> _load() async {
    final token = ++_loads;
    try {
      final c = await ref.read(playlistActionsProvider).catalog();
      if (mounted && token == _loads) setState(() => _catalog = c);
    } on Object catch (e) {
      debugPrint('neupod: playlists not read: $e');
      if (!mounted || token != _loads) return;
      unawaited(
        ref
            .read(shellProvider.notifier)
            .showPanel(title: openFailedTitle, message: openFailedMessage),
      );
    }
  }

  Future<void> _import() async {
    final shell = ref.read(shellProvider.notifier);
    final PlaylistImport? r;
    try {
      r = await ref.read(playlistActionsProvider).importPlaylist();
    } on Object catch (e) {
      debugPrint('neupod: import failed: $e');
      await shell.showPanel(
        title: importFailedTitle,
        message: PlaylistStatus.error.text,
      );
      return;
    }
    if (r == null || !mounted) return; // the picker was cancelled
    final made = r.ref;
    if (r.status != PlaylistStatus.ok || made == null) {
      await shell.showPanel(
        title: importFailedTitle,
        message: r.status == PlaylistStatus.bad
            ? importNotPlaylist
            : r.status.text,
      );
      return;
    }
    openPlaylist(ref, made, r.name);
    if (r.unresolved > 0) {
      ref
          .read(statusMessageProvider.notifier)
          .say(importUnmatched(r.unresolved, r.entries));
    }
    if (r.cut) {
      await shell.showPanel(title: importCutTitle, message: importCutMessage);
    }
  }

  @override
  Widget build(BuildContext context) {
    final catalog = _catalog;
    return ShellFrame(
      title: 'Playlists',
      context: catalog == null || catalog.isEmpty ? null : '${catalog.length}',
      body: catalog == null
          ? const SizedBox.shrink()
          : BrowseListBody(
              child: Builder(
                builder: (context) {
                  final h = NeupodTheme.of(context).tier.rowHeight;
                  final actions = ref.read(playlistActionsProvider);
                  return NeupodList(
                    indexed: false,
                    items: [
                      for (final s in catalog)
                        NeupodListItem.row(
                          id: s.ref,
                          height: h,
                          title: s.name,
                          value: s.countKnown
                              ? playlistCount(s.count, capped: s.countCapped)
                              : null,
                          chevron: true,
                          onActivate: () => openPlaylist(ref, s.ref, s.name),
                          menu: queueRowMenu(
                            ref,
                            title: s.name,
                            songs: (_) async =>
                                (await actions.open(s.ref)).playableSongs,
                            onTheGo: s.ref.kind != PlaylistKind.onTheGo,
                          ),
                        ),
                      NeupodListItem.row(
                        id: importRow,
                        height: h,
                        title: importRow,
                        chevron: true,
                        onActivate: () => unawaited(_import()),
                      ),
                    ],
                  );
                },
              ),
            ),
    );
  }
}
