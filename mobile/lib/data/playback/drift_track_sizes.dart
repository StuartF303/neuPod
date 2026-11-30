// SPDX-License-Identifier: MPL-2.0

import 'package:drift/drift.dart';
import 'package:neupod/data/db/library_database.dart';

/// A track's id and file size as the library database has them.
typedef TrackFile = ({String id, int size});

/// Tracks found by file, and whether every source has been listed in full
/// (only then is a file not found known to be gone).
typedef TrackLookup = ({
  Map<String, TrackFile> files,
  bool everySourceComplete,
});

/// Tracks' files in the library database, for the resume record
/// (`resume_state_t.size`: a different size means the file was replaced).
class DriftTrackSizes {
  DriftTrackSizes(this.db);

  final LibraryDatabase db;

  /// URIs per query: well under SQLite's limit on bound variables.
  static const _chunk = 500;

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

  /// The tracks whose file is one of [uris], by URI: their ids and sizes,
  /// in a few queries however many there are. A URI not in the library is
  /// not in the answer. Also whether every source has had a complete scan
  /// (and there is one). Throws if the database cannot be read.
  Future<TrackLookup> byUris(List<String> uris) async {
    final incomplete = await db
        .customSelect(
          'SELECT COUNT(*) AS n, '
          'SUM(CASE WHEN last_complete_scan IS NULL THEN 1 ELSE 0 END) AS open '
          'FROM sources',
          readsFrom: {db.sources},
        )
        .getSingle();
    final sources = incomplete.read<int>('n');
    final open = incomplete.read<int?>('open') ?? 0;
    final out = <String, TrackFile>{};
    final distinct = uris.toSet().toList();
    for (var i = 0; i < distinct.length; i += _chunk) {
      final part = distinct.sublist(
        i,
        i + _chunk > distinct.length ? distinct.length : i + _chunk,
      );
      final rows = await db
          .customSelect(
            'SELECT id, uri, size FROM tracks WHERE uri IN '
            '(${List.filled(part.length, '?').join(', ')})',
            variables: [for (final u in part) Variable.withString(u)],
            readsFrom: {db.tracks},
          )
          .get();
      for (final r in rows) {
        out[r.read<String>('uri')] = (
          id: '${r.read<int>('id')}',
          size: r.read<int>('size'),
        );
      }
    }
    return (files: out, everySourceComplete: sources > 0 && open == 0);
  }
}
