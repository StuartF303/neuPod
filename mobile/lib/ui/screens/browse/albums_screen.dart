// SPDX-License-Identifier: MPL-2.0

/// Albums, A to Z by title, with the fast-scroll letter; each row is the
/// cover, the title, and `Artist · Year`. `AlbumListScreen` also lists the
/// Compilations.
library;

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:neupod/domain/library_view/library_view.dart';
import 'package:neupod/domain/wheel/wheel_events.dart';
import 'package:neupod/ui/screens/browse/album_screen.dart';
import 'package:neupod/ui/screens/browse/browse_common.dart';
import 'package:neupod/ui/screens/browse/cover_flow_screen.dart';
import 'package:neupod/ui/screens/browse/songs_screen.dart';
import 'package:neupod/ui/screens/shell/neupod_list.dart';
import 'package:neupod/ui/screens/shell/screen_keys.dart';
import 'package:neupod/ui/screens/shell/shell_frame.dart';

/// A list of albums from [load], titled [title] (Albums, Compilations).
///
/// With [coverFlow] (Albums), Right (Next) opens Cover Flow on the album on
/// the bar, as on the device, where Cover Flow is the Albums list's second
/// view (`lib_button` and `flow_toggle` in `app/ui/ui_library.c`: Right
/// toggles it, and it shows the list's selection); leaving it with Left or
/// Right puts the bar on the album it had centred.
class AlbumListScreen extends ConsumerStatefulWidget {
  /// An album list.
  const AlbumListScreen({
    required this.title,
    required this.load,
    required this.subtitle,
    required this.emptyHeading,
    this.coverFlow = false,
    this.initialSelection,
    super.key,
  });

  /// The firmware's heading for the list when it is empty
  /// ([emptyLibraryItem]).
  final String emptyHeading;

  final String title;
  final Future<List<Album>> Function(LibraryView library) load;
  final String Function(Album album) subtitle;

  /// Right opens Cover Flow (the Albums list only).
  final bool coverFlow;

  /// The album the bar starts on.
  final int? initialSelection;

  @override
  ConsumerState<AlbumListScreen> createState() => _AlbumListScreenState();
}

class _AlbumListScreenState extends ConsumerState<AlbumListScreen> {
  late int _sel = widget.initialSelection ?? 0;

  /// Bumped when Cover Flow hands the bar back: the list starts again on it.
  int _back = 0;

  bool _keys(WheelEvent e, int count) {
    if (!widget.coverFlow || count == 0) return false;
    if (e is! WheelPress || e.button != WheelButton.next) return false;
    pushScreen(
      ref,
      'Cover Flow',
      (_) => CoverFlowScreen(
        initialIndex: _sel.clamp(0, count - 1),
        onLeave: (i) {
          if (!mounted) return;
          setState(() {
            _sel = i;
            _back++;
          });
        },
      ),
    );
    return true;
  }

  @override
  Widget build(BuildContext context) => LibraryLoader<List<Album>>(
    load: widget.load,
    builder: (context, albums) => ShellFrame(
      title: widget.title,
      // An empty list shows no count (`set_count_left`, ui_library.c).
      context: albums == null || albums.isEmpty
          ? null
          : groupedCount(albums.length),
      body: albums == null
          ? const SizedBox.shrink()
          : BrowseListBody(
              child: ScreenKeys(
                onWheel: (e) => _keys(e, albums.length),
                child: Builder(
                  builder: (context) => NeupodList(
                    key: ValueKey(_back),
                    initialSelection: _sel,
                    onSelectionChanged: (i) => _sel = i,
                    items: [
                      if (albums.isEmpty)
                        emptyLibraryItem(context, ref, widget.emptyHeading),
                      for (final a in albums)
                        albumItem(
                          context,
                          album: a,
                          subtitle: widget.subtitle(a),
                          onActivate: () => pushScreen(
                            ref,
                            a.title,
                            (_) => AlbumScreen(albumId: a.id),
                          ),
                          menu: albumRowMenu(ref, a),
                        ),
                    ],
                  ),
                ),
              ),
            ),
    ),
  );
}

/// Albums.
class AlbumsScreen extends StatelessWidget {
  /// Every album, by title; the bar on album [initialSelection].
  const AlbumsScreen({this.initialSelection, super.key});

  /// The album the bar starts on (Cover Flow hands it back).
  final int? initialSelection;

  @override
  Widget build(BuildContext context) => AlbumListScreen(
    title: 'Albums',
    load: (library) => library.albums(),
    subtitle: albumArtistYear,
    emptyHeading: 'No albums yet',
    coverFlow: true,
    initialSelection: initialSelection,
  );
}
