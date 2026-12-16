// SPDX-License-Identifier: MPL-2.0

import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:neupod/data/db/drift_track_stats_store.dart';
import 'package:neupod/data/db/library_database.dart';
import 'package:neupod/data/db/stats_database.dart';
import 'package:neupod/domain/library/collation.dart';
import 'package:neupod/domain/library_view/library_view.dart';
import 'package:neupod/domain/playlists/playlist_ports.dart';

/// The [PlaylistLibrary] over the library database (tracks and the folders
/// they are in), the library view (songs as the screens show them) and the
/// ratings and play counts database (decision 0011). Only the stats database
/// is written here, by [note], through the stats store's own rule.
final class DriftPlaylistLibrary implements PlaylistLibrary {
  DriftPlaylistLibrary({
    required LibraryDatabase library,
    required StatsDatabase stats,
    required this._view,
  }) : _library = library,
       _stats = stats,
       _statsStore = DriftTrackStatsStore(library, stats);

  final LibraryDatabase _library;
  final StatsDatabase _stats;
  final Future<LibraryView> Function() _view;
  final DriftTrackStatsStore _statsStore;

  @override
  Future<List<LibraryTrack>> tracks() async {
    final q = _library.select(_library.tracks).join([
      innerJoin(
        _library.sources,
        _library.sources.id.equalsExp(_library.tracks.sourceId),
      ),
    ]);
    final out = [
      for (final r in await q.get())
        _track(r.readTable(_library.tracks), r.readTable(_library.sources)),
    ];
    final parts = {for (final t in out) t.id: _segments(t.relPath)};
    // The app's walk order, as the library view's: folder by folder (in the
    // order they were added), each depth first with a folder's names in
    // byte order of their UTF-8.
    out.sort((a, b) {
      final c = a.folderOrder.compareTo(b.folderOrder);
      return c != 0 ? c : _compareSegments(parts[a.id]!, parts[b.id]!);
    });
    return out;
  }

  static LibraryTrack _track(TrackRow t, SourceRow s) => LibraryTrack(
    id: '${t.id}',
    folder: s.uriOrBookmark,
    folderOrder: s.id,
    relPath: t.relPath,
    size: t.size,
    mtime: t.mtime,
    title: t.title,
    artist: t.artist,
    durationMs: t.durationMs,
  );

  @override
  Future<List<Song>> songs() async => (await _view()).songs();

  @override
  Future<List<TrackStat>> stats() async => [
    for (final r in await _stats.select(_stats.trackStats).get())
      TrackStat(
        path: r.path,
        size: r.size,
        stars: r.rating,
        plays: r.plays,
        lastPlayed: r.lastPlayed,
        stamp: r.stamp,
      ),
  ];

  @override
  Future<void> note(String path, int size) =>
      _statsStore.touchAt(path, size, played: false);
}

List<List<int>> _segments(String relPath) => [
  for (final s in relPath.split('/'))
    if (s.isNotEmpty) utf8.encode(s),
];

int _compareSegments(List<List<int>> a, List<List<int>> b) {
  final n = a.length < b.length ? a.length : b.length;
  for (var i = 0; i < n; i++) {
    final c = compareKeys(a[i], b[i]);
    if (c != 0) return c;
  }
  return a.length.compareTo(b.length);
}
