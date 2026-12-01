// SPDX-License-Identifier: MPL-2.0

import 'dart:io';

import 'package:flutter/foundation.dart';

/// Marks that the library database has been through at least one full scan,
/// so its tracks are the whole library, not the first batches of a scan.
/// The mark is a file beside the database, in the folder phone backups leave
/// out (with the database it describes): after a phone is restored from a
/// backup, both are gone until the first scan rebuilds them. Never throws.
class LibraryScanMarker {
  LibraryScanMarker(this.directory);

  /// The library database's folder (`neupod_storage`'s `appSupportPath`).
  final Future<String> Function() directory;

  static const fileName = 'library_scanned';

  Future<File> _file() async => File('${await directory()}/$fileName');

  /// A full scan has finished since the database was made.
  Future<bool> isSet() async {
    try {
      return await (await _file()).exists();
    } on Object {
      return false;
    }
  }

  /// Notes that a full scan has finished.
  Future<void> set() async {
    try {
      final file = await _file();
      if (await file.exists()) return;
      await file.parent.create(recursive: true);
      await file.writeAsString('1', flush: true);
    } on Object catch (e) {
      debugPrint('neupod: library scan mark not saved: $e');
    }
  }
}
