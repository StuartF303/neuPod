# ui/screens: the device's screens

What runs inside the device view's 600x450 screen. `shell/` is the navigation the screens plug into; `browse/` is the
browsing half of the design gate (Home, Music, Songs, Artists, an artist, Albums, an album, Cover Flow, Genres, a genre,
Compilations, and a small Settings). Now Playing, the panel's content and Search are built by UI engineer B on top of
`shell/`.

## The shell (`shell/`)

| File | What |
| --- | --- |
| `shell_state.dart` | `shellProvider` (the stack and the panel), `ShellRegistry` / `shellRegistryProvider`, `ShellDestination` |
| `shell_root.dart` | `ShellRoot(home: ...)`: the stack, the 80 ms slide, wheel routing, the panel layer, `bus.atRoot` |
| `screen_scope.dart` | `ScreenScope` / `ScreenHandle`: `isTop` and the wheel handler of a screen |
| `shell_frame.dart` | `ShellFrame`: canvas + status bar + body, in the chosen style, mode and text tier |
| `shell_style.dart` | `styleChoiceProvider` (style, `ModeSetting`; the mode is saved), `activeLookProvider`, `deviceStatusProvider`, `ambientPaletteProvider`, `artPaletteProvider` |
| `neupod_list.dart` | `NeupodList`: rows, the sliding selection bar, wheel, touch, scroll bar, letter tile |
| `cover_art.dart` | `CoverArt(ArtRef)`: the cover file or the mock-ups' split-square placeholder |
| `stand_in_screen.dart` | A greyed "Not built yet" screen, shown until a destination registers |

### For Now Playing, the panel and Search (UI engineer B)

1. **Register your screens** once, before the first frame (an override of `shellRegistryProvider`, or in `NeuPodApp`):
   `ref.read(shellRegistryProvider).register(ShellDestination.nowPlaying, (context) => const NowPlayingScreen())`, and the
   same for `ShellDestination.search`. Until then the destinations open a stand-in. Home's Now Playing item and "Select on
   a song" open `ShellDestination.nowPlaying`; the Music menu's last item opens `ShellDestination.search`.
2. **Open and close.** `ref.read(shellProvider.notifier)`: `open(destination)`, `push(ShellPage(name:, builder:))`,
   `pop()`, `popToRoot()`, `showPanel(title:, message:, okLabel:)` (returns when dismissed; Select, Menu or a tap on OK).
3. **Build your screen with `ShellFrame(title: ..., context: ..., palette: ..., backdrop: ..., body: ...)`.** It is
   `NeupodScreen` plus the status bar (play state from the player, battery and output from `deviceStatusProvider`) in
   the style and mode the owner chose. Pass `palette` (an `ArtPalette`) when the screen shows an album of its own, as
   Cover Flow and an album do; otherwise Modern uses `ambientPaletteProvider`, the art of the song playing.
   `BackdropLayout.nowPlaying` is yours.
4. **Take the wheel.** In `didChangeDependencies`, `ScreenScope.maybeOf(context)` gives the screen's `ScreenHandle`:
   set `handle.wheel = (WheelEvent e) => ...` (return true when you used the event), clear it in `dispose` (only if it
   is still yours), and listen to `handle.isTop`: set `bus.semantics` (and `bus.holdMs`, `bus.screenGivesHoldHaptic`)
   when it turns true, and take your additions away when it turns false or you go. The shell reads the bus once;
   do not listen to `wheelBusProvider.events` yourself, or a screen under yours would hear the events too.
   What a screen does not take, the shell does: Menu pops, Previous, Next and Play/Pause drive the player. Search
   takes Menu itself (delete a character, clear on hold, leave on an empty field) and returns true.
5. **Lists** are `NeupodList(items: [...])` of `NeupodListItem.row(...)` (or `bandItem` for a heading the wheel skips).
   It does the wheel, the 80 ms bar, the whole-rows window, touch candidate 2, the scroll bar and the fast-scroll tile.
   Search's results can use it.
6. `bus.atRoot` is set by the shell (Home alone and no panel). Do not set it.

## What the browsing screens do

- **Home**: Music, Playlists, Settings, Shuffle Songs, and Now Playing only while the player has a current
  item. The right pane shows the cover, title, artist and progress of what is loaded, or the placeholder, `Nothing
  playing` and the song count (not drawn by the design; UI styles Open question 9).
- **Music**: Cover Flow, Playlists, Artists, Albums, Songs, Genres, Compilations, Search. The pane previews the item.
- **Playlists** (`playlists/`, `app/ui/ui_playlists.c`): On-The-Go, the smart lists, then the named playlists by name,
  with the device's counts, and `Import Playlist` last. On-The-Go: Select plays from the list, a held Select takes a
  song off, `Save as Playlist`, `Export Playlist`, and `Clear On-The-Go` (asks first). A named playlist: the row menu
  adds `Move` and `Remove`; `Rename Playlist`, `Export Playlist`, `Delete Playlist` (asks first). Names are typed with
  the wheel (`playlist_name_screen.dart`). `Add to On-The-Go` (row menu, Now Playing page 2) is in
  `playlists/on_the_go_add.dart`; its refusals go to the status bar (`shell/status_message.dart`).
- **Songs / All Songs**: two lines per row, the count in the status bar. **Select plays the song and queues the list it
  was chosen from** (`playFrom` in `browse/browse_common.dart`): the songs before it stay for Previous; greyed songs
  are left out of the queue; Now Playing opens at once.
- **Artists** then an artist: All Songs, then albums with cover, year and song count in year order. **Albums**,
  **Genres** then a genre (All Songs, then its albums), **Compilations**.
- **An album**: header (cover, artist, `year · N songs · total time`), then numbered tracks; `Disc n` headings only when
  the album has several discs; a track that cannot play is greyed with the reason at its right; on a compilation each
  track shows its own artist at the right.
- **Greyed songs** (Songs, an album, an artist's or genre's songs, Search results): the reason at the right (`Damaged
  file`, or `Opus, can't play` for a format the phone cannot decode; `domain/library_view/reason_words.dart`). The bar
  lands on them, as on the device (`ui_list.c` skips no row), and takes the bar's colours there; Select or a tap opens
  nothing; they are left out of every queue. The one exception is `Not downloaded` (iOS, an iCloud file that is not on
  the phone; owner decision 7): Select or a tap asks iOS to download it, the reason reads `Downloading` until the scan
  finds it on the phone (`app/icloud_download_providers.dart`), and then the row is an ordinary song. The screen reader
  hears the row as a button with the hint `Download`. A download iOS refuses gets the centred panel `Can't download`.
  Search results take the action and read `Downloading` too; their index is rebuilt after every finished scan.
- **Cover Flow**: the Albums list's albums in its order (owner decision 14); Classic angled with reflections, Modern
  flat; the wheel moves a cover per step, Select or a tap on the centre cover opens it, a drag moves the covers. Under
  the title, in both styles, the device's caption `Artist · Year · n songs` (`flow_texts` in `app/ui/ui_library.c`).
- **Settings**: Style (Classic or Modern), Mode (cycles Light, Dark, Auto, Custom), Custom look (always shown; opens the looks), Library and, last, Licences (`licences_screen.dart`: Montserrat, Lucide, then the Dart and Flutter packages from `LicenseRegistry`; Select opens a text the wheel scrolls); the rest is phase 6. `NeuPodApp` calls `registerBundledLicences()`.
- **Settings > Library** (`browse/library_screen.dart`): a row per folder (`On My iPhone` under the iOS Documents
  folder, whose Select explains how to fill it; a picked folder opens a screen with Remove), `Add Folder…` (the
  system picker; a refusal is a panel), and `Update Library`, which becomes `Building library` with `N found · N read
  · Select: cancel` while a scan runs. As on the firmware's Update Library: a cancel says nothing; an Update Library
  that finishes while the screen is up ends on the `Library updated` panel (`n songs · n artists · n albums`, Done);
  any failed scan shows the firmware's status text in a panel (`NeuPodApp`; `Card` reads `Storage`). Not designed:
  the simplest wheel list, for the owner to judge.
- **The scan** is one per app: `libraryScanProvider` (`app/library_scan_providers.dart`) owns it; any screen starts,
  watches or cancels it. `NeuPodApp` starts one at launch and on each return to the front when there is any folder
  (always on iOS), except on return to the front after the user cancelled one; adding or removing a folder restarts
  it. `libraryViewProvider` rebuilds when it finishes. On Android it survives the app being swiped away: a foreground
  service keeps the engine (and the scan) alive, with a `Building library` / `N found · N read` notification and a
  Cancel action (decision 0009).
- **An empty library**: Home's idle pane says `No songs yet` and `Settings > Library`; Songs shows one row saying the
  same, whose Select opens Library.

## Where the data comes from

`app/library_view_providers.dart` provides `libraryViewProvider` (a `LibraryView`, `domain/library_view/`): the adapter
over the scanned drift database, `data/library_view/drift_library_view.dart`, grouped and sorted as the firmware's
library builder does (albums under their album artist, compilations, discs, years, genres). Art is still a placeholder
cover until the art cache. The screens' tests and goldens and the gate-2 tool use
`test/support/manifest_library_view.dart`, a test-only fake over the generated test library's manifest.

## Custom mode's screens (`custom/`, AP-1)

Settings > Custom look > a look > a part, all ordinary device screens; the real body, wheel and centre button are the
live preview. Design: `docs/design/2026-11-25-app-custom-mode/`.

| File | What |
| --- | --- |
| `looks_screen.dart` | The looks, one row each (tick on the one in use), then `New look` (greyed `6 of 6`). Resting 250 ms on a look previews it (`lookPreviewProvider`, which `activeLookProvider` prefers); Select opens it, makes it in use and Mode Custom |
| `look_screen.dart` | `LookDetailScreen`: Body, Wheel, Centre (swatch, `Solid` or `55 % clear`), Board, Screen (cycles in place), Name, Reset or delete |
| `name_screen.dart` | The wheel text entry (letter ring, chips), 16 characters; Play keeps, Menu deletes one, on empty leaves and the old name stays |
| `reset_delete_screen.dart` | `Reset to default` and `Delete look`, each behind the centred panel (`showPanel(onConfirm:)`: Select or a tap answers yes, Menu keeps) |
| `board_screen.dart` | The board picker: boards at the left, a picture at the right (a placeholder tile until the transparency step), 250 ms preview, Select chooses |
| `part_picker_screen.dart`, `part_picker_view.dart`, `colour_wheel.dart` | The part editor: tabs, colour wheel, swatch and hex, four fields, legend note, hint; the wheel steps are `domain/style/look_edit.dart`'s `stepped` |
| `wheel_screen.dart` | `WheelScreenState` (take the wheel while on top) and `RestTimer` |

No scroll bar is drawn on these screens (`NeupodList(showScrollBar: false)`); at the Large and Largest tiers the rows move with the wheel. Looks are
saved on every change through `app/custom_look_actions.dart` (`customLookActionsProvider`; the highest look id ever made is kept in the settings
file, so an id is never reused). The boards list is `domain/style/board_list.dart`, a minimal list the transparency step replaces with `boards.json`.
