// SPDX-License-Identifier: MPL-2.0

import 'package:neupod/domain/library_view/library_view.dart';
import 'package:neupod/domain/playback/queue_actions.dart';
import 'package:neupod/domain/playback/queue_item.dart';

/// Records the queue actions the row menu calls.
class FakeQueueActions implements QueueActions {
  final List<String> calls = [];
  final List<List<String>> given = [];

  /// Thrown by every Play Next and Add to Queue, when set.
  Object? failWith;

  /// Whether there is a queue (something playing, or a kept queue after a
  /// Stop): [upNext] then has one entry, the song playing.
  bool hasQueue = false;

  Future<void> _record(String name, List<Song> songs) async {
    calls.add(name);
    given.add([for (final s in songs) s.id]);
    final e = failWith;
    if (e != null) throw e;
  }

  @override
  Future<void> playNext(List<Song> songs) => _record('playNext', songs);

  @override
  Future<void> addToQueue(List<Song> songs) => _record('addToQueue', songs);

  @override
  Future<void> move(int entryId, {int? afterEntryId}) async =>
      calls.add('move($entryId, after: $afterEntryId)');

  @override
  Future<void> remove(int entryId) async => calls.add('remove($entryId)');

  @override
  Future<void> clearAfterCurrent() async => calls.add('clearAfterCurrent');

  @override
  UpNext get upNext => hasQueue
      ? UpNext(
          (slot) => const UpNextEntry(
            id: 1,
            track: QueueItem(id: 'playing', uri: 'file:///playing'),
            isCurrent: true,
            added: false,
          ),
          length: 1,
          current: 0,
        )
      : UpNext.empty;

  @override
  Stream<UpNext> get upNextChanges => Stream.value(upNext);
}
