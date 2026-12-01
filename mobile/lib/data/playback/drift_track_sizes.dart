// SPDX-License-Identifier: MPL-2.0

import 'package:drift/drift.dart';
import 'package:neupod/data/db/library_database.dart';
import 'package:neupod/domain/playback/resume.dart'
    show ResumeFile, ResumeFolder, ResumePlaces, ResumeWhere;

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

/// What a saved file looked for by where it was came to (decision 0017).
enum MovedState {
  /// Found: [MovedFile.file].
  found,

  /// Known to be gone: its folder, listed in full, has no file at its path.
  gone,

  /// Not known yet: a folder that could hold it has not been listed in
  /// full.
  pending,

  /// Not found this way; the rule for a file not found decides.
  none,
}

/// A saved file looked for by where it was ([ResumeWhere]).
final class MovedFile {
  const MovedFile.found(TrackFile this.file) : state = MovedState.found;
  const MovedFile._(this.state) : file = null;

  static const gone = MovedFile._(MovedState.gone);
  static const pending = MovedFile._(MovedState.pending);
  static const none = MovedFile._(MovedState.none);

  final MovedState state;
  final TrackFile? file;

  @override
  String toString() => 'MovedFile(${state.name}, $file)';
}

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

  /// Where the files of library tracks [trackIds] are, for the resume
  /// record: every folder of the library now, once (flagged
  /// [ResumeFolder.gone] when it is away, empty and never listed in full: a
  /// bookmark that no longer resolves), and each track's folder, path and
  /// size (null for one not in the library). Throws if the database cannot
  /// be read.
  Future<ResumePlaces> placesOf(List<String> trackIds) async {
    final sources = await db
        .customSelect(
          'SELECT s.id AS id, s.uri_or_bookmark AS uri_or_bookmark, '
          's.kind AS kind, s.display_name AS display_name, '
          's.away_since IS NOT NULL AND s.last_complete_scan IS NULL AND '
          'NOT EXISTS (SELECT 1 FROM tracks t WHERE t.source_id = s.id) '
          'AS gone FROM sources s ORDER BY s.id',
          readsFrom: {db.sources, db.tracks},
        )
        .get();
    final index = <int, int>{};
    final folders = <ResumeFolder>[];
    for (final r in sources) {
      index[r.read<int>('id')] = folders.length;
      folders.add(
        ResumeFolder(
          r.read<String>('uri_or_bookmark'),
          r.read<String>('kind'),
          r.read<String>('display_name'),
          gone: r.read<bool>('gone'),
        ),
      );
    }
    final ids = {for (final t in trackIds) ?int.tryParse(t)}.toList();
    final out = <int, ResumeFile>{};
    for (var i = 0; i < ids.length; i += _chunk) {
      final part = ids.sublist(
        i,
        i + _chunk > ids.length ? ids.length : i + _chunk,
      );
      final rows = await db
          .customSelect(
            'SELECT id, source_id, rel_path, size FROM tracks WHERE id IN '
            '(${List.filled(part.length, '?').join(', ')})',
            variables: [for (final id in part) Variable.withInt(id)],
            readsFrom: {db.tracks},
          )
          .get();
      for (final r in rows) {
        final folder = index[r.read<int>('source_id')];
        if (folder == null) continue; // its folder went meanwhile
        out[r.read<int>('id')] = ResumeFile(
          folder,
          r.read<String>('rel_path'),
          r.read<int>('size'),
        );
      }
    }
    return ResumePlaces(folders, [
      for (final t in trackIds)
        if (int.tryParse(t) case final id?) out[id] else null,
    ]);
  }

  /// Saved files not found by URI, looked for by where they were (decision
  /// 0017), as [files]:
  ///
  /// - **Its folder (by its folder-access id) is in the library** and not
  ///   gone (below): the file at the same path in it, found; else gone once
  ///   the folder has been listed in full, pending until then. A folder row
  ///   not walked yet (every folder held gets one when a scan starts) is
  ///   pending, not gone.
  /// - **Its folder is gone:** no row, or a row the last scan found away
  ///   (`sources.away_since`) that holds no songs and was never listed in
  ///   full (a bookmark restored to a new phone that no longer resolves).
  ///   Then the file at the same path in a folder of the same kind and name
  ///   that is new since the record was saved (not in [ResumeWhere.then]),
  ///   only when:
  ///   - its folder had no twin of that kind and name when saved
  ///     ([ResumeWhere.hadTwin]: a copy there all along is not it);
  ///   - exactly one such new folder has the path (two: none, never a
  ///     guess);
  ///   - every such new folder without it, and not away, has been listed
  ///     in full (one could still turn out to have it: pending); and
  ///   - the sizes agree where both are known (not 0).
  ///   Otherwise none: the caller's rule for a file not found decides.
  ///
  /// Throws if the database cannot be read.
  Future<List<MovedFile>> moved(List<ResumeWhere> files) async {
    if (files.isEmpty) return const [];
    final sources = await db
        .customSelect(
          'SELECT s.id AS id, s.kind AS kind, s.uri_or_bookmark AS folder, '
          's.display_name AS name, s.last_complete_scan AS done, '
          's.away_since AS away, '
          '(SELECT COUNT(*) FROM tracks t WHERE t.source_id = s.id) AS n '
          'FROM sources s',
          readsFrom: {db.sources, db.tracks},
        )
        .get();
    final rows = [
      for (final r in sources)
        (
          id: r.read<int>('id'),
          kind: r.read<String>('kind'),
          folder: r.read<String>('folder'),
          name: r.read<String>('name'),
          done: r.read<int?>('done') != null,
          away: r.read<int?>('away') != null,
          songs: r.read<int>('n'),
        ),
    ];
    final byFolder = {for (final r in rows) r.folder: r};
    // For each file: its own folder's row id, or the new folders to look in.
    final looks = <({int? own, List<int> fresh})>[];
    final wanted = <int>{};
    final paths = <String>{};
    for (final f in files) {
      final own = byFolder[f.folder.id];
      final gone = own == null || (own.away && !own.done && own.songs == 0);
      if (!gone) {
        looks.add((own: own.id, fresh: const []));
        wanted.add(own.id);
      } else if (f.hadTwin) {
        looks.add((own: null, fresh: const []));
      } else {
        final then = {for (final t in f.then) t.id};
        final fresh = [
          for (final r in rows)
            if (!then.contains(r.folder) &&
                r.kind == f.folder.kind &&
                r.name == f.folder.name)
              r.id,
        ];
        looks.add((own: null, fresh: fresh));
        wanted.addAll(fresh);
      }
      if (looks.last.own != null || looks.last.fresh.isNotEmpty) {
        paths.add(f.path);
      }
    }
    // (source, path) -> the track there.
    final at = <(int, String), TrackFile>{};
    if (wanted.isNotEmpty) {
      final ids = wanted.toList();
      final all = paths.toList();
      final step = ids.length < _chunk ? _chunk - ids.length : 1;
      for (var i = 0; i < all.length; i += step) {
        final part = all.sublist(
          i,
          i + step > all.length ? all.length : i + step,
        );
        final found = await db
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
        for (final r in found) {
          at[(r.read<int>('source_id'), r.read<String>('rel_path'))] = (
            id: '${r.read<int>('id')}',
            size: r.read<int>('size'),
          );
        }
      }
    }
    final done = {for (final r in rows) r.id: r.done};
    final away = {for (final r in rows) r.id: r.away};
    return [
      for (final (k, f) in files.indexed)
        _pick(f, looks[k].own, looks[k].fresh, at, done, away),
    ];
  }

  static MovedFile _pick(
    ResumeWhere f,
    int? own,
    List<int> fresh,
    Map<(int, String), TrackFile> at,
    Map<int, bool> done,
    Map<int, bool> away,
  ) {
    if (own != null) {
      final t = at[(own, f.path)];
      if (t != null) return MovedFile.found(t);
      if (done[own] == true) return MovedFile.gone;
      // Away (an unplugged drive) is not waited for: the URI rule decides.
      return away[own] == true ? MovedFile.none : MovedFile.pending;
    }
    final hits = [for (final s in fresh) ?at[(s, f.path)]];
    if (hits.length > 1) return MovedFile.none; // two candidates: no guess
    // A folder away (an unplugged drive) is not waited for: it may never
    // come back.
    if (fresh.any(
      (s) => at[(s, f.path)] == null && done[s] != true && away[s] != true,
    )) {
      return MovedFile.pending;
    }
    if (hits.isEmpty) return MovedFile.none;
    final t = hits.single;
    if (f.size != 0 && t.size != 0 && f.size != t.size) return MovedFile.none;
    return MovedFile.found(t);
  }
}
