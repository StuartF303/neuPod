// SPDX-License-Identifier: MPL-2.0

/// The third-party assets bundled in the app, for the Licences screen
/// (specification, "Look and feel": "Every third-party asset and package is
/// listed on an in-app Licences screen"). Packages reach the screen through
/// Flutter's [LicenseRegistry], which collects their notices at build time;
/// assets do not, so they are listed here and added to the registry by
/// [registerBundledLicences]. Keep this list, `LICENSE.md` and the files under
/// `assets/` in step (`test/ui/features/licences/licences_data_test.dart`).
library;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

@immutable
final class BundledLicence {
  const BundledLicence({
    required this.name,
    required this.version,
    required this.spdx,
    required this.use,
    required this.textAsset,
  });

  final String name;
  final String version;

  /// SPDX identifier(s) of the licence.
  final String spdx;

  /// What the app uses it for.
  final String use;

  /// The licence text, bundled as an asset.
  final String textAsset;
}

const List<BundledLicence> bundledLicences = [
  BundledLicence(
    name: 'Montserrat',
    version: '9.000 (Medium)',
    spdx: 'OFL-1.1',
    use: 'The typeface of every screen.',
    textAsset: 'assets/fonts/OFL-Montserrat.txt',
  ),
  BundledLicence(
    name: 'Lucide icons',
    version: '1.72.0 (a subset of 21 icons)',
    spdx: 'ISC AND MIT',
    use:
        'Icons: chevron-right, check, headphones, bluetooth, '
        'bluetooth-connected, speaker, shuffle, repeat, repeat-1, volume, '
        'volume-2, lock, star, search, cloud-download, download, ellipsis, '
        'fast-forward, loader-circle, play-off and rewind; also skip-back and skip-forward '
        '(the wheel\'s Previous and Next). Some derive from Feather (MIT).',
    textAsset: 'assets/icons/lucide/LICENSE-Lucide.txt',
  ),
  // The Xiph decoders compiled into the iOS audio engine (owner decision 5,
  // docs/app/decisions/0015-ios-ogg-opus.md). The texts are copies of the
  // vendored COPYING files under packages/neupod_audio/ios/.
  BundledLicence(
    name: 'libogg',
    version: '1.3.6',
    spdx: 'BSD-3-Clause',
    use: 'Reads Ogg files, for Ogg Vorbis and Opus playback on iOS.',
    textAsset: 'assets/licences/libogg-COPYING.txt',
  ),
  BundledLicence(
    name: 'libvorbis',
    version: '1.3.7',
    spdx: 'BSD-3-Clause',
    use: 'Decodes Ogg Vorbis on iOS.',
    textAsset: 'assets/licences/libvorbis-COPYING.txt',
  ),
  BundledLicence(
    name: 'libopus',
    version: '1.6.1',
    spdx: 'BSD-3-Clause',
    use: 'Decodes Opus on iOS.',
    textAsset: 'assets/licences/libopus-COPYING.txt',
  ),
  BundledLicence(
    name: 'opusfile',
    version: '0.12',
    spdx: 'BSD-3-Clause',
    use: 'Reads Ogg Opus files on iOS.',
    textAsset: 'assets/licences/opusfile-COPYING.txt',
  ),
  // The ALAC decoder compiled into the Android audio engine (decision 0001,
  // the lead's decision of 2026-11-21): the firmware's C port of Apple's
  // decoder, under packages/neupod_audio/android/src/main/cpp/alac/.
  BundledLicence(
    name: 'Apple Lossless Audio Codec (ALAC) decoder',
    version: 'macosforge/alac c38887c, Copyright (c) 2011 Apple Inc.',
    spdx: 'Apache-2.0',
    use: 'Decodes ALAC on Android (modified: a C port of the decoder).',
    textAsset: 'assets/licences/alac-LICENSE.txt',
  ),
];

/// Reads the licence text of [licence].
Future<String> loadLicenceText(BundledLicence licence, {AssetBundle? bundle}) =>
    (bundle ?? rootBundle).loadString(licence.textAsset);

bool _registered = false;

/// Adds the bundled assets' licences to Flutter's [LicenseRegistry], next to
/// the packages'. Call once at start-up; later calls do nothing.
void registerBundledLicences({AssetBundle? bundle}) {
  if (_registered) return;
  _registered = true;
  LicenseRegistry.addLicense(() async* {
    for (final l in bundledLicences) {
      yield LicenseEntryWithLineBreaks([
        l.name,
      ], await loadLicenceText(l, bundle: bundle));
    }
  });
}
