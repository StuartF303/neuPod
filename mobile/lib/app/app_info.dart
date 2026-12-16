// SPDX-License-Identifier: MPL-2.0

/// What Settings > About shows, as the firmware's About shows
/// `NEUPOD_VERSION`, `NEUPOD_GIT_HASH` and `hal_platform_name()`
/// (`app/ui/ui_settings.c`, `about_get`).
library;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// The app's version name: `version` in `pubspec.yaml` before the `+`
/// (`test/app/app_info_test.dart` keeps the two the same).
const String appVersionName = '1.0.0';

/// The app's build number: `version` in `pubspec.yaml` after the `+`.
const String appBuildNumber = '1';

/// The commit the app was built from, when the build passes it
/// (`--dart-define=NEUPOD_GIT_HASH=<short hash>`); empty otherwise.
const String appGitHash = String.fromEnvironment('NEUPOD_GIT_HASH');

/// About's values.
@immutable
class AppInfo {
  /// The values.
  const AppInfo({
    required this.version,
    required this.build,
    required this.platform,
  });

  /// The version name (`1.0.0`).
  final String version;

  /// The build number, and the commit when the build carries one
  /// (`1 (c8f9048)`).
  final String build;

  /// The phone's system (`iOS`, `Android`), where the firmware names its
  /// board.
  final String platform;
}

/// The Build row for build [number] from commit [hash] (empty: none).
String buildLine(String number, String hash) =>
    hash.isEmpty ? number : '$number ($hash)';

/// The platform's name, as About shows it.
String platformName(TargetPlatform p) => switch (p) {
  TargetPlatform.iOS => 'iOS',
  TargetPlatform.android => 'Android',
  TargetPlatform.macOS => 'macOS',
  TargetPlatform.linux => 'Linux',
  TargetPlatform.windows => 'Windows',
  TargetPlatform.fuchsia => 'Fuchsia',
};

/// About's values for this build on this phone.
final appInfoProvider = Provider<AppInfo>(
  (ref) => AppInfo(
    version: appVersionName,
    build: buildLine(appBuildNumber, appGitHash),
    platform: platformName(defaultTargetPlatform),
  ),
);
