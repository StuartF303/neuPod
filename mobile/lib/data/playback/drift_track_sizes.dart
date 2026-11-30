// SPDX-License-Identifier: MPL-2.0

import 'package:drift/drift.dart';
import 'package:neupod/data/db/library_database.dart';

/// A track's file size from the library database, for the resume record
/// (`resume_state_t.size`: a different size means the file was replaced).
class DriftTrackSizes {
  DriftTrackSizes(this.db);

  final LibraryDatabase db;

  /// The size in bytes of library track [trackId], 0 when it is not known.
  Future<int> sizeOf(String trackId) async {
    final id = int.tryParse(trackId);
    if (id == null) return 0;
    try {
      final row = await db
          .customSelect(
            'SELECT size FROM tracks WHERE id = ?',
            variables: [Variable.withInt(id)],
            readsFrom: {db.tracks},
          )
          .getSingleOrNull();
      return row?.read<int>('size') ?? 0;
    } on Object {
      return 0;
    }
  }
}
