// SPDX-License-Identifier: MPL-2.0

// Settings > Reset ratings and play counts clears `stats.sqlite`
// (`DriftTrackStatsStore.clearAll`): every track's stars, plays and "last
// played" go, the serial starts again, and the library is not touched.

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neupod/data/db/drift_track_stats_store.dart';
import 'package:neupod/data/db/library_database.dart';
import 'package:neupod/data/db/stats_database.dart';
import 'package:neupod/domain/library/play_stats.dart';

import '../library_view/seed.dart' show addTrack;

void main() {
  late LibraryDatabase library;
  late StatsDatabase stats;
  late DriftTrackStatsStore store;

  setUp(() {
    library = LibraryDatabase(NativeDatabase.memory());
    stats = StatsDatabase(NativeDatabase.memory());
    store = DriftTrackStatsStore(library, stats);
  });
  tearDown(() async {
    await stats.close();
    await library.close();
  });

  test('every rating and play count goes; the library stays', () async {
    final source = await library
        .into(library.sources)
        .insert(
          SourcesCompanion.insert(
            kind: 'local_folder',
            uriOrBookmark: 'b',
            displayName: 'Music',
          ),
        );
    final id = await addTrack(library, sourceId: source, relPath: 'A/1.flac');
    await store.rate('$id', 4);
    await store.countPlay('$id');
    await store.rateAt('/elsewhere.flac', 10, 2);
    await store.touchAt('/played.flac', 20, played: true);
    expect(await stats.select(stats.trackStats).get(), hasLength(3));

    expect(await store.clearAll(), 3);

    expect(await stats.select(stats.trackStats).get(), isEmpty);
    expect(await store.watch('$id').first, PlayStats.none);
    expect(await store.statsAt('/elsewhere.flac', 10), PlayStats.none);
    expect(await library.select(library.tracks).get(), hasLength(1));

    // The serial starts again: the next play is the first.
    await store.touchAt('/played.flac', 20, played: true);
    expect(
      await store.statsAt('/played.flac', 20),
      const PlayStats(plays: 1, lastPlayed: 1, stamp: 1),
    );
  });

  test('on an empty database it does nothing', () async {
    expect(await store.clearAll(), 0);
  });
}
