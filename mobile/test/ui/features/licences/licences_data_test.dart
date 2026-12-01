// SPDX-License-Identifier: MPL-2.0

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neupod/ui/features/licences/licences_data.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('every bundled licence text exists and is declared as an asset', () {
    final pubspec = File('pubspec.yaml').readAsStringSync();
    for (final l in bundledLicences) {
      expect(File(l.textAsset).existsSync(), isTrue, reason: l.textAsset);
      expect(pubspec, contains('- ${l.textAsset}'), reason: l.textAsset);
    }
  });

  test('the texts are the licences they claim', () async {
    final ofl = await loadLicenceText(bundledLicences[0]);
    expect(ofl, contains('SIL OPEN FONT LICENSE Version 1.1'));
    final lucide = await loadLicenceText(bundledLicences[1]);
    expect(lucide, contains('ISC License'));
    expect(lucide, contains('Cole Bemis')); // the Feather (MIT) part
  });

  test('the Xiph texts are the vendored COPYING files, unchanged', () {
    const vendored = 'packages/neupod_audio/ios/neupod_audio/Sources';
    const copies = {
      'libogg': 'XiphOgg',
      'libvorbis': 'XiphVorbis',
      'libopus': 'XiphOpus',
      'opusfile': 'XiphOpusfile',
    };
    for (final MapEntry(key: name, value: folder) in copies.entries) {
      final entry = bundledLicences.firstWhere((l) => l.name == name);
      expect(entry.spdx, 'BSD-3-Clause');
      expect(
        File(entry.textAsset).readAsStringSync(),
        File('$vendored/$folder/COPYING').readAsStringSync(),
        reason: name,
      );
      expect(
        File('../LICENSE.md').readAsStringSync(),
        contains('$name ${entry.version}'),
        reason: name,
      );
    }
  });

  test('the ALAC text is the firmware copy of the Apache licence', () {
    final alac = bundledLicences.firstWhere((l) => l.name.contains('ALAC'));
    expect(alac.spdx, 'Apache-2.0');
    expect(
      File(alac.textAsset).readAsStringSync(),
      File('../app/third_party/alac/LICENSE').readAsStringSync(),
    );
    final row = File('../LICENSE.md')
        .readAsLinesSync()
        .firstWhere((l) => l.contains('`app/third_party/alac/`'));
    expect(row, contains('libneupod_alac.so'));
  });

  test('LICENSE.md has a row for each bundled asset', () {
    final licence = File('../LICENSE.md').readAsStringSync();
    expect(licence, contains('mobile/assets/fonts'));
    expect(licence, contains('mobile/assets/icons'));
  });

  test('the assets reach the LicenseRegistry', () async {
    registerBundledLicences();
    final names = <String>{};
    await for (final e in LicenseRegistry.licenses) {
      names.addAll(e.packages);
    }
    expect(names, containsAll(['Montserrat', 'Lucide icons']));
  });

  test('the Lucide icon count matches the SVGs, LICENSE.md and the entry', () {
    final svgs = Directory('assets/icons/lucide')
        .listSync()
        .where((f) => f.path.endsWith('.svg'))
        .toList();
    final n = svgs.length;
    final lucide = bundledLicences[1];
    expect(lucide.version, contains('$n icons'));
    final row = File('../LICENSE.md')
        .readAsLinesSync()
        .firstWhere((l) => l.contains('mobile/assets/icons/lucide'));
    expect(row, contains('$n icons'));
    for (final f in svgs) {
      final name = f.uri.pathSegments.last.replaceAll('.svg', '');
      expect(lucide.use, contains(name));
      expect(row, contains(name));
    }
  });
}
