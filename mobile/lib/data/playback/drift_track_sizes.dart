// SPDX-License-Identifier: MPL-2.0

import 'package:drift/drift.dart';
import 'package:neupod/data/db/library_database.dart';
import 'package:neupod/domain/playback/resume.dart' show ResumeFile;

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

/// A saved file looked for by where it was ([ResumeFile]): the track found,
/// or none; [pending] when none yet but one may still turn up (another
/// folder of that name not listed in full), so the song is not known yet.
typedef MovedFile = ({TrackFile? file, bool pending});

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

  /// Where the files of library tracks [trackIds] are ([ResumeFile]), as
  /// [trackIds], null for one not in the library. Throws if the database
  /// cannot be read.
  Future<List<ResumeFile?>> filesOf(List<String> trackIds) async {
    final ids = {for (final t in trackIds) ?int.tryParse(t)}.toList();
    final out = <int, ResumeFile>{};
    for (var i = 0; i < ids.length; i += _chunk) {
      final part = ids.sublist(
        i,
        i + _chunk > ids.length ? ids.length : i + _chunk,
      );
      final rows = await db
          .customSelect(
            'SELECT t.id AS id, t.rel_path AS path, t.size AS size, '
            's.uri_or_bookmark AS folder, s.kind AS kind, '
            's.display_name AS name FROM tracks t '
            'JOIN sources s ON s.id = t.source_id WHERE t.id IN '
            '(${List.filled(part.length, '?').join(', ')})',
            variables: [for (final id in part) Variable.withInt(id)],
            readsFrom: {db.tracks, db.sources},
          )
          .get();
      for (final r in rows) {
        out[r.read<int>('id')] = ResumeFile(
          folder: r.read<String>('folder'),
          kind: r.read<String>('kind'),
          name: r.read<String>('name'),
          path: r.read<String>('path'),
          size: r.read<int>('size'),
        );
      }
    }
    return [
      for (final t in trackIds)
        if (int.tryParse(t) case final id?) out[id] else null,
    ];
  }

  /// Saved files not found by URI, looked for by where they were
  /// (decision 0017), as [files]. Exactly one file must fit:
  ///
  /// - The same folder (by its folder-access id) is still in the library:
  ///   the file at the same path in it, or none.
  /// - That folder is gone (no row, or a row that has never been listed in
  ///   full and holds no songs: kept but never reached, such as a bookmark
  ///   restored to a new phone that no longer resolves): the file at the
  ///   same path in another folder of the same kind and name. Only when
  ///   there is exactly one such file, its size the same where both are
  ///   known, and every other folder of that kind and name has been listed
  ///   in full (one may otherwise still hold a second: [MovedFile.pending]).
  ///   Two or more: none, never a guess.
  ///
  /// Throws if the database cannot be read.
  Future<List<MovedFile>> moved(List<ResumeFile> files) async {
    const none = (file: null, pending: false);
    if (files.isEmpty) return const [];
    final sources = await db
        .customSelect(
          'SELECT s.id AS id, s.kind AS kind, s.uri_or_bookmark AS folder, '
          's.display_name AS name, s.last_complete_scan AS done, '
          '(SELECT COUNT(*) FROM tracks t WHERE t.source_id = s.id) AS n '
          'FROM sources s',
          readsFrom: {db.sources, db.tracks},
        )
        .get();
    final byFolder = {for (final r in sources) r.read<String>('folder'): r};
    // For each file, the folders to look in, and whether it is the same one.
    final looks = <(List<int>, bool)>[];
    final wanted = <int>{};
    final paths = <String>{};
    for (final f in files) {
      final same = byFolder[f.folder];
      if (same != null &&
          (same.read<int?>('done') != null || same.read<int>('n') > 0)) {
        looks.add(([same.read<int>('id')], true));
      } else {
        final sameId = same?.read<int>('id');
        looks.add((
          [
            for (final r in sources)
              if (r.read<int>('id') != sameId &&
                  r.read<String>('kind') == f.kind &&
                  r.read<String>('name') == f.name)
                r.read<int>('id'),
          ],
          false,
        ));
      }
      if (looks.last.$1.isNotEmpty) {
        wanted.addAll(looks.last.$1);
        paths.add(f.path);
      }
    }
    // (source, path) -> the track there.
    final at = <(int, String), (String, int)>{};
    if (wanted.isNotEmpty) {
      final ids = wanted.toList();
      final all = paths.toList();
      final step = ids.length < _chunk ? _chunk - ids.length : 1;
      for (var i = 0; i < all.length; i += step) {
        final part = all.sublist(
          i,
          i + step > all.length ? all.length : i + step,
        );
        final rows = await db
            .customSelect(
              'SELECT id, source_id, rel_path, size FROM tracks '
              'WHERE source_id IN (${List.filled(ids.length, '?').join(', ')})'
              ' AND rel_path IN (${List.filled(part.length, '?').join(', ')})',
              variables: [
                for (final id in ids) Variable.withInt(id),
                for (final p in part) Variable.withString(p),
              ],
              readsFrom: {db.tracks},
            )
            .get();
        for (final r in rows) {
          at[(r.read<int>('source_id'), r.read<String>('rel_path'))] = (
            '${r.read<int>('id')}',
            r.read<int>('size'),
          );
        }
      }
    }
    final done = {
      for (final r in sources) r.read<int>('id'): r.read<int?>('done') != null,
    };
    return [
      for (final (k, f) in files.indexed)
        _pick(f, looks[k].$1, same: looks[k].$2, at: at, done: done) ?? none,
    ];
  }

  static MovedFile? _pick(
    ResumeFile f,
    List<int> folders, {
    required bool same,
    required Map<(int, String), (String, int)> at,
    required Map<int, bool> done,
  }) {
    final hits = [for (final s in folders) ?at[(s, f.path)]];
    if (same) {
      if (hits.isEmpty) return null;
      return (file: (id: hits.single.$1, size: hits.single.$2), pending: false);
    }
    if (hits.length > 1) return null; // two candidates: never a guess
    final open = folders.any((s) => at[(s, f.path)] == null && done[s] != true);
    if (open) return (file: null, pending: true);
    if (hits.isEmpty) return null;
    final (id, size) = hits.single;
    if (f.size != 0 && size != 0 && f.size != size) return null;
    return (file: (id: id, size: size), pending: false);
  }
}
