// SPDX-License-Identifier: MPL-2.0

/// About, as the firmware's (`app/ui/ui_settings.c`, `about_get`): Licences,
/// then the build's facts, a label at the left and its value at the right.
///
/// | Firmware | Here |
/// | --- | --- |
/// | Licences | Licences (opens it) |
/// | Diagnostics | left out |
/// | Version (`NEUPOD_VERSION`) | Version, the app's version name |
/// | Build (`NEUPOD_GIT_HASH`) | Build, the build number and the commit when the build carries one |
/// | Platform (`hal_platform_name()`) | Platform, `iOS` or `Android` |
/// | Uptime | left out |
///
/// Diagnostics is left out: the device's are its boot checks, heap, audio
/// and Bluetooth counters, which on a phone belong to the system and which
/// the app does not collect (R1 keeps nothing to send, and sends nothing).
/// Uptime is left out: the phone suspends and ends the app as it likes, so
/// the app's running time says nothing about the phone.
library;

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:neupod/app/app_info.dart';
import 'package:neupod/ui/screens/browse/browse_common.dart';
import 'package:neupod/ui/screens/browse/licences_screen.dart';
import 'package:neupod/ui/screens/shell/neupod_list.dart';
import 'package:neupod/ui/screens/shell/shell_frame.dart';
import 'package:neupod/ui/style/neupod_style.dart';

/// About.
class AboutScreen extends ConsumerWidget {
  /// About.
  const AboutScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final info = ref.watch(appInfoProvider);
    return ShellFrame(
      title: 'About',
      body: BrowseListBody(
        child: Builder(
          builder: (context) {
            final h = NeupodTheme.of(context).tier.rowHeight;
            return NeupodList(
              indexed: false,
              items: [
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
                NeupodListItem.row(
                  height: h,
                  title: 'Version',
                  value: info.version,
                ),
                NeupodListItem.row(
                  height: h,
                  title: 'Build',
                  value: info.build,
                ),
                NeupodListItem.row(
                  height: h,
                  title: 'Platform',
                  value: info.platform,
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}
