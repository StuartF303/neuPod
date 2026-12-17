// SPDX-License-Identifier: MPL-2.0

/// Songs: two lines per row (title over `Artist · Album`), the count in the
/// status bar, the fast-scroll letter on the title. Select plays the song
/// and queues the list it was chosen from; on an iCloud song that is not on
/// the phone (greyed `Not downloaded`) it asks iOS to download it. The same screen lists an artist's
/// or a genre's All Songs. Every song, when there are none, points to
/// Settings > Library.
library;

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:neupod/app/icloud_download_providers.dart';
import 'package:neupod/domain/library_view/library_view.dart';
import 'package:neupod/ui/screens/browse/browse_common.dart';
import 'package:neupod/ui/screens/browse/library_screen.dart';
import 'package:neupod/ui/screens/shell/neupod_list.dart';
import 'package:neupod/ui/screens/shell/shell_frame.dart';
import 'package:neupod/ui/style/neupod_style.dart';

/// Every song.
class SongsScreen extends StatelessWidget {
  /// Every song, by title.
  const SongsScreen({super.key});

  @override
  Widget build(BuildContext context) => SongListScreen(
    title: 'Songs',
    load: (library) => library.songs(),
    emptyHint: true,
  );
}

/// A list of songs from [load]. [title] is the status bar's.
class SongListScreen extends ConsumerWidget {
  /// A song list.
  const SongListScreen({
    required this.title,
    required this.load,
    this.emptyHint = false,
    this.indexed = true,
    super.key,
  });

  /// Whether the fast-scroll letter tile shows. The device shows it only on
  /// the top-level lists (`ui_library.c`, `is_top`); an artist's or genre's
  /// All Songs is in album order, where the letters mean nothing.
  final bool indexed;

  final String title;
  final Future<List<Song>> Function(LibraryView library) load;

  /// An empty list says `No songs yet` and opens Settings > Library (the
  /// firmware's empty heading, with the app's place to add music), rather
  /// than `None yet`.
  final bool emptyHint;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final downloading = ref.watch(icloudDownloadsProvider);
    return LibraryLoader<List<Song>>(
      load: load,
      builder: (context, songs) => ShellFrame(
        title: title,
        // An empty list shows no count (`set_count_left`, ui_library.c).
        context: songs == null || songs.isEmpty
            ? null
            : groupedCount(songs.length),
        body: songs == null
            ? const SizedBox.shrink()
            : BrowseListBody(
                child: Builder(
                  builder: (context) => NeupodList(
                    indexed: indexed,
                    items: [
                      if (songs.isEmpty && emptyHint) noSongsItem(context, ref),
                      for (final song in songs)
                        songItem(
                          context,
                          song: song,
                          onActivate: () => playFrom(ref, songs, song),
                          downloading: downloading,
                          menu: songRowMenu(ref, song),
                        ),
                    ],
                  ),
                ),
              ),
      ),
    );
  }
}

/// `No songs yet` over `Settings > Library`; Select opens Library.
NeupodListItem noSongsItem(BuildContext context, WidgetRef ref) =>
    emptyLibraryItem(context, ref, noSongsTitle);

/// A top-level library list with nothing in it: the firmware's empty
/// heading for the list ([heading]: `No artists yet`, `No albums yet`,
/// `No songs yet`, `No genres yet`, `No compilations`; `empty_heading` in
/// `app/ui/ui_library.c`) over where music is added in the app, `Settings >
/// Library`. Select opens Library, as Select on the device's empty list
/// opens Update Library (`select_row`: `if (s->info.count == 0)`).
NeupodListItem emptyLibraryItem(
  BuildContext context,
  WidgetRef ref,
  String heading,
) => NeupodListItem.row(
  height: NeupodTheme.of(context).tier.row2Height,
  title: heading,
  subtitle: addMusicHint,
  chevron: true,
  onActivate: () => pushScreen(ref, 'Library', (_) => const LibraryScreen()),
);
