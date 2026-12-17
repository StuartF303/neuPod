// SPDX-License-Identifier: MPL-2.0

/// An artist or a genre: **All Songs** first, then an artist's albums as
/// two-line rows with a cover thumbnail, in album-table order, or a genre's
/// artists, as on the device (LVW_ARTIST and LVW_GENRE in
/// `app/library/lib_view.c`): Select on one of a genre's artists opens that
/// artist's own screen, every album of theirs.
library;

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:neupod/domain/library_view/library_view.dart';
import 'package:neupod/ui/screens/browse/album_screen.dart';
import 'package:neupod/ui/screens/browse/browse_common.dart';
import 'package:neupod/ui/screens/browse/songs_screen.dart';
import 'package:neupod/ui/screens/shell/neupod_list.dart';
import 'package:neupod/ui/screens/shell/shell_frame.dart';
import 'package:neupod/ui/style/neupod_style.dart';

/// All Songs and the albums of an artist or genre.
class CollectionScreen extends ConsumerWidget {
  const CollectionScreen._({
    required this.title,
    required this.albums,
    required this.songs,
    required this.subtitle,
  });

  /// An artist's screen: their albums (year order) as `1993 · 10 songs`.
  factory CollectionScreen.artist(Artist artist) => CollectionScreen._(
    title: artist.name,
    albums: (library) => library.albumsOfArtist(artist.id),
    songs: (library) => library.songsOfArtist(artist.id),
    subtitle: (a) => albumDetails(a, length: false).join(' · '),
  );

  /// A genre's screen: All Songs, then its artists by name, each opening the
  /// artist's screen (`lib_view.c` LVW_GENRE: `lib_genre_artist_at`, child
  /// LVW_ARTIST). A genre of compilations only lists All Songs alone.
  static Widget genre(Genre genre) => _GenreScreen(genre);

  final String title;
  final Future<List<Album>> Function(LibraryView library) albums;
  final Future<List<Song>> Function(LibraryView library) songs;
  final String Function(Album album) subtitle;

  @override
  Widget build(BuildContext context, WidgetRef ref) =>
      LibraryLoader<List<Album>>(
        load: albums,
        builder: (context, list) => ShellFrame(
          title: title,
          context: list == null ? null : albumsLabel(list.length),
          body: list == null
              ? const SizedBox.shrink()
              : BrowseListBody(
                  child: Builder(
                    builder: (context) {
                      final h = NeupodTheme.of(context).tier.rowHeight;
                      return NeupodList(
                        indexed: false,
                        items: [
                          NeupodListItem.row(
                            height: h,
                            title: 'All Songs',
                            chevron: true,
                            onActivate: () => pushScreen(
                              ref,
                              'All Songs',
                              (_) => SongListScreen(
                                title: 'All Songs',
                                load: songs,
                                indexed: false,
                              ),
                            ),
                            // All Songs is the artist's or genre's songs.
                            menu: queueRowMenu(ref, title: title, songs: songs),
                          ),
                          for (final a in list)
                            albumItem(
                              context,
                              album: a,
                              subtitle: subtitle(a),
                              onActivate: () => pushScreen(
                                ref,
                                a.title,
                                (_) => AlbumScreen(albumId: a.id),
                              ),
                              menu: albumRowMenu(ref, a),
                            ),
                        ],
                      );
                    },
                  ),
                ),
        ),
      );
}

/// A genre: All Songs, then its artists (one-line rows with a chevron, as
/// the Artists list). The count is the rows', as the firmware's
/// `set_count_left` counts the list (All Songs included).
class _GenreScreen extends ConsumerWidget {
  const _GenreScreen(this.genre);

  final Genre genre;

  @override
  Widget build(BuildContext context, WidgetRef ref) =>
      LibraryLoader<List<Artist>>(
        load: (library) => library.artistsOfGenre(genre.id),
        builder: (context, list) => ShellFrame(
          title: genre.name,
          context: list == null ? null : groupedCount(list.length + 1),
          body: list == null
              ? const SizedBox.shrink()
              : BrowseListBody(
                  child: Builder(
                    builder: (context) {
                      final h = NeupodTheme.of(context).tier.rowHeight;
                      Future<List<Song>> songs(LibraryView library) =>
                          library.songsOfGenre(genre.id);
                      return NeupodList(
                        indexed: false,
                        items: [
                          NeupodListItem.row(
                            height: h,
                            title: 'All Songs',
                            chevron: true,
                            onActivate: () => pushScreen(
                              ref,
                              'All Songs',
                              (_) => SongListScreen(
                                title: 'All Songs',
                                load: songs,
                                indexed: false,
                              ),
                            ),
                            menu: queueRowMenu(
                              ref,
                              title: genre.name,
                              songs: songs,
                            ),
                          ),
                          for (final a in list)
                            NeupodListItem.row(
                              height: h,
                              title: a.name,
                              chevron: true,
                              onActivate: () => pushScreen(
                                ref,
                                a.name,
                                (_) => CollectionScreen.artist(a),
                              ),
                              menu: queueRowMenu(
                                ref,
                                title: a.name,
                                songs: (library) => library.songsOfArtist(a.id),
                              ),
                              id: a.id,
                            ),
                        ],
                      );
                    },
                  ),
                ),
        ),
      );
}
