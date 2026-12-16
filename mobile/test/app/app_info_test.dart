// SPDX-License-Identifier: MPL-2.0

// About's Version and Build are the pubspec's `version` (name + build
// number), kept by hand in `lib/app/app_info.dart`: this keeps the two the
// same.

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neupod/app/app_info.dart';

void main() {
  test('Version and Build match pubspec.yaml', () {
    final line = File('pubspec.yaml')
        .readAsLinesSync()
        .firstWhere((l) => l.startsWith('version:'));
    final version = line.substring('version:'.length).trim();
    expect(version, '$appVersionName+$appBuildNumber');
  });

  test('the Build row carries the commit only when the build passes one', () {
    expect(buildLine('7', ''), '7');
    expect(buildLine('7', 'c8f9048'), '7 (c8f9048)');
  });

  test('the platform names', () {
    expect(platformName(TargetPlatform.iOS), 'iOS');
    expect(platformName(TargetPlatform.android), 'Android');
  });
}
