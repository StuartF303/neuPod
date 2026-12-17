// SPDX-License-Identifier: MPL-2.0

/// Settings, ported from the firmware's (`app/ui/ui_settings.c`, `k_group`):
/// its rows in its order, where the phone has them, with the specification's
/// own rows (owner decisions 13, 16, 21 and 23) in their places.
///
/// | Row | Firmware | Here |
/// | --- | --- | --- |
/// | About | About | opens About |
/// | Style, Mode, Custom look | Display (Theme) | change in place, or open the looks |
/// | Click sound | Click | Off, On (the design's words; a system sound) |
/// | Haptics | Haptics (a screen: the actuator) | Off, On (the phone has no actuator to set) |
/// | Gapless playback | Gapless playback | On, Off |
/// | Shuffle | Shuffle | Off, Songs |
/// | Repeat | Repeat | Off, One, All |
/// | Resume playing | Resume playing | On, Off (owner decision 23) |
/// | Library | Storage | opens the folders |
/// | Reset ratings and play counts | none | asks first (a chevron, as Clear On-The-Go's row), then clears them |
/// | Licences | in About | opens Licences (also in About, as on the device) |
///
/// The firmware's Speaker, Line out, Bluetooth, Wi-Fi and Battery rows are
/// the phone's own settings and are left out, as is a skip-back setting
/// (owner decision 23: Previous keeps the device's fixed rule).
///
/// A row that changes a value in place shows the value and no chevron; a row
/// that opens a screen has the chevron (the firmware's rule). Select on a
/// value row moves it on, as the firmware's `settings_button` does.
///
/// Classic Dark and Modern Light are not designed (UI styles Open question
/// 1): they show the style's designed mode while the body follows the mode.
library;

import 'dart:async';

import 'package:flutter/widgets.dart' hide RepeatMode;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:neupod/app/custom_looks_provider.dart';
import 'package:neupod/app/playback_providers.dart';
import 'package:neupod/app/settings_providers.dart';
import 'package:neupod/domain/playback/player_state.dart';
import 'package:neupod/domain/style/custom_look.dart';
import 'package:neupod/ui/device/device_feedback.dart';
import 'package:neupod/ui/device/device_options.dart';
import 'package:neupod/ui/screens/browse/about_screen.dart';
import 'package:neupod/ui/screens/browse/browse_common.dart';
import 'package:neupod/ui/screens/browse/confirm_screen.dart';
import 'package:neupod/ui/screens/browse/library_screen.dart';
import 'package:neupod/ui/screens/browse/licences_screen.dart';
import 'package:neupod/ui/screens/custom/looks_screen.dart';
import 'package:neupod/ui/screens/shell/neupod_list.dart';
import 'package:neupod/ui/screens/shell/shell_frame.dart';
import 'package:neupod/ui/screens/shell/shell_state.dart';
import 'package:neupod/ui/screens/shell/shell_style.dart';
import 'package:neupod/ui/style/neupod_style.dart';

/// The Reset row's title.
const String resetStatsTitle = 'Reset ratings and play counts';

/// The question before a reset, in the firmware's form for a question
/// (`ui_confirm_create`, as `Clear On-The-Go?` asks): the title, the large
/// line, the small line, and the two key words. The firmware has no reset,
/// so the words are new.
const String resetStatsHead = 'Reset Ratings and Play Counts?';

/// The small line under [resetStatsHead].
const String resetStatsSub = "Every song's stars and plays are cleared.";

/// On or Off, as the firmware writes a switch's value.
String onOff(bool on) => on ? 'On' : 'Off';

/// The firmware's Shuffle value (`shuffle_text`).
String shuffleText(bool on) => on ? 'Songs' : 'Off';

/// The firmware's Repeat value (`repeat_text`).
String repeatText(RepeatMode mode) => switch (mode) {
  RepeatMode.off => 'Off',
  RepeatMode.one => 'One',
  RepeatMode.all => 'All',
};

/// Settings.
class SettingsScreen extends ConsumerWidget {
  /// Settings.
  const SettingsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final choice = ref.watch(styleChoiceProvider);
    final notifier = ref.read(styleChoiceProvider.notifier);
    final lookName =
        ref.watch(customLooksProvider.select((l) => l.inUse?.name)) ?? 'None';
    final options = ref.watch(deviceViewOptionsProvider);
    final controller = ref.watch(queueControllerProvider);
    final modes = ref.watch(playbackModesProvider).value ?? controller.modes;
    final resume = ref.watch(resumePlayingProvider);
    return ShellFrame(
      title: 'Settings',
      body: BrowseListBody(
        child: Builder(
          builder: (context) {
            final h = NeupodTheme.of(context).tier.rowHeight;
            return NeupodList(
              indexed: false,
              items: [
                // First, as on the device.
                NeupodListItem.row(
                  height: h,
                  title: 'About',
                  chevron: true,
                  onActivate: () =>
                      pushScreen(ref, 'About', (_) => const AboutScreen()),
                ),
                NeupodListItem.row(
                  height: h,
                  title: 'Style',
                  value: choice.family == StyleFamily.classic
                      ? 'Classic'
                      : 'Modern',
                  onActivate: () => _changed(
                    ref,
                    () => notifier.set(
                      StyleChoice(
                        family: choice.family == StyleFamily.classic
                            ? StyleFamily.modern
                            : StyleFamily.classic,
                        mode: choice.mode,
                      ),
                    ),
                  ),
                ),
                NeupodListItem.row(
                  height: h,
                  title: 'Mode',
                  value: switch (choice.mode) {
                    ModeSetting.auto => 'Auto',
                    ModeSetting.light => 'Light',
                    ModeSetting.dark => 'Dark',
                    ModeSetting.custom => 'Custom',
                  },
                  onActivate: () => _changed(
                    ref,
                    () => notifier.set(
                      StyleChoice(
                        family: choice.family,
                        // The owner's order: Light, Dark, Auto, Custom.
                        mode: switch (choice.mode) {
                          ModeSetting.light => ModeSetting.dark,
                          ModeSetting.dark => ModeSetting.auto,
                          ModeSetting.auto => ModeSetting.custom,
                          ModeSetting.custom => ModeSetting.light,
                        },
                      ),
                    ),
                  ),
                ),
                // Always shown (owner decision, 28 Nov 2026); it keeps the
                // last look's name when Mode is not Custom.
                NeupodListItem.row(
                  height: h,
                  title: 'Custom look',
                  value: lookName,
                  chevron: true,
                  onActivate: () => pushScreen(
                    ref,
                    'Custom look',
                    (_) => const LooksScreen(),
                  ),
                ),
                // Off by default; a system sound, so it follows the ringer
                // switch (owner decision 13).
                NeupodListItem.row(
                  height: h,
                  title: 'Click sound',
                  value: onOff(options.clickSound),
                  onActivate: () => _changed(
                    ref,
                    () => ref
                        .read(deviceViewOptionsProvider.notifier)
                        .update((o) => o.copyWith(clickSound: !o.clickSound)),
                  ),
                ),
                // On by default; the phone's own setting, when off, turns
                // them off whatever this says (decision 0007).
                NeupodListItem.row(
                  height: h,
                  title: 'Haptics',
                  value: onOff(options.haptics),
                  onActivate: () => _changed(
                    ref,
                    () => ref
                        .read(deviceViewOptionsProvider.notifier)
                        .update((o) => o.copyWith(haptics: !o.haptics)),
                  ),
                ),
                NeupodListItem.row(
                  height: h,
                  title: 'Gapless playback',
                  value: onOff(modes.gapless),
                  onActivate: () => _changed(
                    ref,
                    () => unawaited(
                      controller.setGapless(!controller.modes.gapless),
                    ),
                  ),
                ),
                NeupodListItem.row(
                  height: h,
                  title: 'Shuffle',
                  value: shuffleText(modes.shuffle),
                  onActivate: () => _changed(
                    ref,
                    () => unawaited(
                      controller.setShuffle(!controller.modes.shuffle),
                    ),
                  ),
                ),
                NeupodListItem.row(
                  height: h,
                  title: 'Repeat',
                  value: repeatText(modes.repeat),
                  // Off, One, All, Off: the firmware's cycle.
                  onActivate: () =>
                      _changed(ref, () => unawaited(controller.cycleRepeat())),
                ),
                NeupodListItem.row(
                  height: h,
                  title: 'Resume playing',
                  value: onOff(resume),
                  onActivate: () => _changed(
                    ref,
                    () => ref.read(resumePlayingProvider.notifier).set(!resume),
                  ),
                ),
                NeupodListItem.row(
                  height: h,
                  title: 'Library',
                  chevron: true,
                  onActivate: () =>
                      pushScreen(ref, 'Library', (_) => const LibraryScreen()),
                ),
                NeupodListItem.row(
                  height: h,
                  title: resetStatsTitle,
                  // It opens the question, as Clear On-The-Go's row does
                  // on the device (`ui_playlists.c`: a chevron).
                  chevron: true,
                  onActivate: () => _askReset(ref),
                ),
                // Last, where the specification lists it ("About;
                // Licences"); the device has it in About, which has it too.
                NeupodListItem.row(
                  height: h,
                  title: 'Licences',
                  chevron: true,
                  onActivate: () => pushScreen(
                    ref,
                    'Licences',
                    (_) => const LicencesScreen(),
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  /// A row changed its value in place (Style, Mode, Click sound, Haptics,
  /// Gapless, Shuffle, Repeat, Resume playing): the change, then the haptic
  /// tick, as the firmware's `toggled()` and the Display list do
  /// (`app/ui/ui_settings.c`: `ui_feedback_step()` after the change, so
  /// turning Haptics off is silent, as turning Click off is there).
  static void _changed(WidgetRef ref, void Function() change) {
    change();
    ref.read(deviceFeedbackProvider).detent();
  }

  /// Asks first (Select = Reset, Menu = Keep); Reset clears every rating and
  /// play count.
  static void _askReset(WidgetRef ref) => pushScreen(
    ref,
    'Reset',
    (_) => ConfirmScreen(
      title: 'Reset',
      head: resetStatsHead,
      sub: resetStatsSub,
      yesWord: 'Reset',
      noWord: 'Keep',
      onYes: () => unawaited(_reset(ref)),
    ),
  );

  static Future<void> _reset(WidgetRef ref) async {
    final shell = ref.read(shellProvider.notifier);
    try {
      await ref.read(statsResetProvider)();
    } on Object catch (e) {
      debugPrint('neupod: ratings and play counts not reset: $e');
      await shell.showPanel(
        title: "Can't reset",
        message: "neuPod couldn't clear the ratings and play counts.",
      );
    }
  }
}
