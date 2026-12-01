// SPDX-License-Identifier: MPL-2.0

import 'package:drift/drift.dart';
import 'package:neupod/data/db/library_database.dart';

/// A track's id and file size as the library database has them.
typedef TrackFile = ({String id, int size});

/// Tracks found by file; whether every source has been listed in full; and
/// the URI roots of the sources that have, so that a file not found under
/// one of them is known to be gone even while another source has not been.
typedef TrackLookup = ({
  Map<String, TrackFile> files,
  bool everySourceComplete,
  List<String> completeRoots,
});

/// Whether [uri], not found in the library, is known to be gone: every
/// source has been listed in full, or it lies under the root of one that
/// has.
bool goneIfMissing(TrackLookup lookup, String uri) =>
    lookup.everySourceComplete ||
    lookup.completeRoots.any((root) => uri.startsWith(root));

/// The URI root shared by a source's tracks, from the first and last of
/// them in byte order (their common prefix is every track's), cut back to
/// its last `/` so that it names a folder, not the start of a file name.
/// Null when the source has no tracks or the root would be a bare scheme.
String? sourceRoot(String? first, String? last) {
  if (first == null || last == null) return null;
  var n = 0;
  final end = first.length < last.length ? first.length : last.length;
  while (n < end && first.codeUnitAt(n) == last.codeUnitAt(n)) {
    n++;
  }
  final slash = first.lastIndexOf('/', n == 0 ? 0 : n - 1);
  if (slash < 0) return null;
  final root = first.substring(0, slash + 1);
  // `file:///` or `content://` alone would claim every file.
  final afterScheme = root.indexOf('://');
  if (afterScheme < 0 || root.length <= afterScheme + 4) return null;
  return root;
}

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
  /// (and there is one), and the roots of those that have. Throws if the
  /// database cannot be read.
  Future<TrackLookup> byUris(List<String> uris) async {
    final sourceRows = await db
        .customSelect(
          'SELECT s.last_complete_scan AS done, MIN(t.uri) AS lo, '
          'MAX(t.uri) AS hi FROM sources s '
          'LEFT JOIN tracks t ON t.source_id = s.id GROUP BY s.id',
          readsFrom: {db.sources, db.tracks},
        )
        .get();
    var open = 0;
    final roots = <String>[];
    for (final r in sourceRows) {
      if (r.read<int?>('done') == null) {
        open++;
        continue;
      }
      final root = sourceRoot(r.read<String?>('lo'), r.read<String?>('hi'));
      if (root != null) roots.add(root);
    }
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
    return (
      files: out,
      everySourceComplete: sourceRows.isNotEmpty && open == 0,
      completeRoots: roots,
    );
  }
}
