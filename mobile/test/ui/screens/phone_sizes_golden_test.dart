// SPDX-License-Identifier: MPL-2.0

// The phase 5 sweep: every phase 5 screen at the largest text size, inside
// the whole device view, on the design's smallest and largest phones
// (375x667 and 440x956, `designPhones` in test/ui/device/
// device_test_harness.dart): Classic Light on the small phone, Modern Dark
// on the large one. The 600x450 goldens (screens_golden_test.dart and the
// others) check each screen in both styles; these check that the largest
// tier still fits once the screen is scaled to a phone's width. Made and
// compared in CI only (flutter_test_config.dart).

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neupod/app/playback_providers.dart';
import 'package:neupod/app/providers.dart';
import 'package:neupod/domain/library/library_folder.dart';
import 'package:neupod/domain/library_view/library_view.dart';
import 'package:neupod/domain/wheel/wheel_events.dart';
import 'package:neupod/ui/device/system_volume.dart';
import 'package:neupod/ui/screens/browse/album_screen.dart';
import 'package:neupod/ui/screens/browse/albums_screen.dart';
import 'package:neupod/ui/screens/browse/artists_screen.dart';
import 'package:neupod/ui/screens/browse/collection_screen.dart';
import 'package:neupod/ui/screens/browse/compilations_screen.dart';
import 'package:neupod/ui/screens/browse/cover_flow_screen.dart';
import 'package:neupod/ui/screens/browse/genres_screen.dart';
import 'package:neupod/ui/screens/browse/home_screen.dart';
import 'package:neupod/ui/screens/browse/library_screen.dart';
import 'package:neupod/ui/screens/browse/licences_screen.dart';
import 'package:neupod/ui/screens/browse/music_menu_screen.dart';
import 'package:neupod/ui/screens/browse/settings_screen.dart';
import 'package:neupod/ui/screens/browse/songs_screen.dart';
import 'package:neupod/ui/screens/now_playing/now_playing_screen.dart';
import 'package:neupod/ui/screens/search/search_screen.dart';
import 'package:neupod/ui/screens/up_next/up_next_screen.dart';
import 'package:neupod/ui/style/neupod_style.dart';

import '../../fakes/fake_folder_access.dart';
import '../../fakes/memory_settings_store.dart';
import '../components/golden_harness.dart' show withShadows;
import 'screens_harness.dart';
import 'screens_test_support.dart';
import 'up_next_golden_test.dart' show upNextQueue;

/// The design's smallest and largest phones, each with its style.
const _phones = <(String, ShellPhone, StyleFamily, bool)>[
  ('375x667', (w: 375, h: 667, top: 20, bottom: 0), StyleFamily.classic, false),
  ('440x956', (w: 440, h: 956, top: 62, bottom: 34), StyleFamily.modern, true),
];

typedef _Act = Future<void> Function(WidgetTester tester, ShellRig rig);

void _each(String name, WidgetBuilder home, {_Act? act, bool playing = true}) {
  for (final (size, phone, family, dark) in _phones) {
    final style = dark ? 'modern_dark' : 'classic_light';
    testWidgets('$name, $size, $style, largest', (tester) async {
      await withShadows(() async {
        final song = (await gateLibrary.songs()).firstWhere(
          (s) => s.title == 'Salt Road',
        );
        final rig = await pumpShell(
          tester,
          home: home,
          family: family,
          dark: dark,
          scale: tierScales['largest']!,
          status: mockStatus,
          phone: phone,
          playing: playing ? playingState(song) : null,
          overrides: [
            settingsStoreProvider.overrideWithValue(MemorySettingsStore()),
            queueActionsProvider.overrideWithValue(upNextQueue()),
            systemVolumeProvider.overrideWithValue(RecordingVolume()),
            folderAccessProvider.overrideWithValue(
              FakeFolderAccess(const [
                LibraryFolder(
                  id: 'content://tree/Music',
                  name: 'Music',
                  kind: FolderKind.pickedFolder,
                  available: true,
                ),
              ]),
            ),
          ],
        );
        if (act != null) {
          await act(tester, rig);
          await settle(tester);
        }
        await expectLater(
          find.byKey(const ValueKey('device')),
          matchesGoldenFile('goldens/phone_$name.$size.$style.largest.png'),
        );
      });
    });
  }
}

void main() {
  setUp(rootBundle.clear);

  _each('home', (_) => const HomeScreen());
  _each('home_idle', (_) => const HomeScreen(), playing: false);
  _each('music_menu', (_) => const MusicMenuScreen());
  _each('artists', (_) => const ArtistsScreen());
  _each('albums', (_) => const AlbumsScreen());
  _each('songs', (_) => const SongsScreen());
  _each('genres', (_) => const GenresScreen());
  _each('compilations', (_) => const CompilationsScreen());
  _each('cover_flow', (_) => const CoverFlowScreen(initialIndex: 2));
  _each('search', (_) => const SearchScreen());
  _each('now_playing', (_) => const NowPlayingScreen());
  _each(
    'now_playing_page2',
    (_) => const NowPlayingScreen(),
    act: (tester, rig) async => rig.press(WheelButton.centre),
  );
  _each('up_next', (_) => const UpNextScreen());
  _each(
    'up_next_clear',
    (_) => const UpNextScreen(),
    act: (tester, rig) async {
      rig.step(6);
      await settle(tester);
      rig.press(WheelButton.centre);
    },
  );
  _each('settings', (_) => const SettingsScreen());
  _each('library', (_) => const LibraryScreen());
  _each('licences', (_) => const LicencesScreen());

  _libraryScreens();
}

/// An artist, a genre and an album: the gate library's first of each.
void _libraryScreens() {
  late final Artist artist;
  late final Genre genre;
  late final String albumId;
  setUpAll(() async {
    artist = (await gateLibrary.artists()).first;
    genre = (await gateLibrary.genres()).first;
    albumId = (await gateLibrary.albums()).first.id;
  });
  _each('artist', (_) => CollectionScreen.artist(artist));
  _each('genre', (_) => CollectionScreen.genre(genre));
  _each('album', (_) => AlbumScreen(albumId: albumId));
}
