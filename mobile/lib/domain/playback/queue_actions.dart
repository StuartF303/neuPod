// SPDX-License-Identifier: MPL-2.0

/// The queue actions of spec owner decision 22 (`docs/app/README.md`): Play
/// Next, Add to Queue, Move, Remove and Clear Queue, and the Up Next view of
/// the queue that is playing. The device has none of them (its queue is the
/// list played from); the app adds them on top of the firmware's play queue
/// without changing what the device already does (`play_queue.dart`).
///
/// The rules (decision 22):
///
/// - **Play Next** puts the songs right after the song playing, in the play
///   order in use (shuffled or not), in the order given.
/// - **Add to Queue** puts them at the end of the play order in use.
/// - **Nothing playing** (no queue): both start playing the songs, as if
///   Select had been pressed on the first of them.
/// - **Shuffle** on or off never moves a song the owner added (or moved):
///   only the list that was played is reshuffled or restored around them. A
///   repeat-all round reshuffles the same way. Songs added with Add to Queue
///   stay at the end; songs added with Play Next, or moved, keep their
///   place relative to the song playing (owner, 16 December 2026).
/// - **Clear Queue** ([QueueActions.clearAfterCurrent]) keeps the song
///   playing and removes everything after it: that song plays to its end,
///   then playback stops, whatever repeat says.
/// - **Remove** of the song playing moves on as Next does: the next song
///   starts playing, even from pause.
/// - **Stop keeps the queue**: the queue, Up Next and the place stay; Play
///   Next and Add to Queue add to it, and nothing starts.
/// - **The engine may move on meanwhile** (a song ends while the owner
///   acts): Play Next and Clear Queue act on the song playing when they
///   run, and Move places a song by its neighbour's id, never by an index
///   that may no longer mean the same place.
///
/// Songs that cannot be played are left out (owner decision 19), as Play
/// leaves them out.
library;

import 'package:neupod/domain/library_view/library_view.dart';
import 'package:neupod/domain/playback/queue_item.dart';

/// One row of [UpNext].
final class UpNextEntry {
  const UpNextEntry({
    required this.id,
    required this.track,
    required this.isCurrent,
    required this.added,
  });

  /// The entry's id: stable while it is in the queue, through every edit,
  /// shuffle and repeat-all round, and unique within the queue (the same
  /// song queued twice is two entries). [QueueActions.move] and
  /// [QueueActions.remove] name an entry by it. A new queue (Play) gives
  /// new ids.
  final int id;

  /// What plays: the title, artist, album, artwork and length for the row.
  final QueueItem track;

  /// The song playing (or paused, or stopped on) now.
  final bool isCurrent;

  /// The owner put it here: added with Play Next or Add to Queue, or moved.
  /// Shuffle never moves it.
  final bool added;

  @override
  bool operator ==(Object other) =>
      other is UpNextEntry &&
      other.id == id &&
      other.track == track &&
      other.isCurrent == isCurrent &&
      other.added == added;

  @override
  int get hashCode => Object.hash(id, track, isCurrent, added);

  @override
  String toString() =>
      'UpNextEntry($id, ${track.id}${isCurrent ? ', current' : ''}'
      '${added ? ', added' : ''})';
}

/// The whole queue in play order, read-only: slot 0 is the first song of
/// the order in use, [current] the slot playing. The songs already played
/// come before [current], Up Next after it ([upcoming]). A snapshot: an edit
/// or a move gives a new one ([QueueActions.upNextChanges]).
///
/// Rows are made when read, so a queue of a whole library costs nothing
/// until a screen shows part of it.
final class UpNext {
  /// [_entryAt] gives the entry at a slot of the play order.
  UpNext(this._entryAt, {required this.length, required this.current}) {
    RangeError.checkNotNegative(length, 'length');
    final c = current;
    if (c != null) RangeError.checkValidIndex(c, null, 'current', length);
    if (c == null && length != 0) {
      throw ArgumentError.value(current, 'current', 'a queue has one');
    }
  }

  /// No queue: nothing playing.
  static final UpNext empty = UpNext(
    (slot) => throw RangeError.index(slot, null, 'slot', null, 0),
    length: 0,
    current: null,
  );

  final UpNextEntry Function(int slot) _entryAt;

  /// Entries in the queue.
  final int length;

  /// The slot of the song playing; null only when the queue is empty.
  final int? current;

  bool get isEmpty => length == 0;

  /// The entry at [slot] of the play order.
  UpNextEntry operator [](int slot) {
    RangeError.checkValidIndex(slot, null, 'slot', length);
    return _entryAt(slot);
  }

  /// Every entry, in play order.
  Iterable<UpNextEntry> get entries sync* {
    for (var s = 0; s < length; s++) {
      yield _entryAt(s);
    }
  }

  /// The entries after the song playing, in the order they will play
  /// (before any repeat-all wrap).
  Iterable<UpNextEntry> get upcoming sync* {
    final c = current;
    if (c == null) return;
    for (var s = c + 1; s < length; s++) {
      yield _entryAt(s);
    }
  }

  /// The slot of the entry [id], or null when it is not in the queue.
  int? slotOf(int id) {
    for (var s = 0; s < length; s++) {
      if (_entryAt(s).id == id) return s;
    }
    return null;
  }

  @override
  String toString() => 'UpNext($length, current: $current)';
}

/// What the screens call to change the queue playing (decision 22). The
/// app's implementation goes through the queue controller
/// (`queueActionsProvider` in `app/playback_providers.dart`), which keeps
/// the engine, the gapless look-ahead and the resume record in step.
///
/// Every action runs after the commands before it (Play, Next, a mode
/// change), in order. An entry id that is not in the queue (it changed
/// meanwhile) changes nothing. An edit the engine kept refusing (it moved on
/// by itself each time the edit was worked out) completes with an error,
/// `QueueEditGaveUp` (`queue_controller.dart`), and changes nothing.
abstract interface class QueueActions {
  /// The queue now, in play order.
  UpNext get upNext;

  /// [upNext] now, then every change of it: an edit, a song change, a new
  /// queue, shuffle on or off, a repeat-all round, the queue ending.
  Stream<UpNext> get upNextChanges;

  /// Play Next: [songs], in this order, right after the song playing. With
  /// nothing playing, plays them from the first.
  Future<void> playNext(List<Song> songs);

  /// Add to Queue: [songs], in this order, at the end of the play order in
  /// use. With nothing playing, plays them from the first.
  Future<void> addToQueue(List<Song> songs);

  /// Moves entry [entryId] to just after entry [afterEntryId]: the row
  /// above where the owner dropped it. Null, the song playing, or a song
  /// already played (the engine moved on while the owner was moving it)
  /// puts it right after the song playing: it plays next. The song playing
  /// plays on wherever it moves. The entry becomes the owner's
  /// ([UpNextEntry.added]): shuffle never moves it again.
  Future<void> move(int entryId, {int? afterEntryId});

  /// Removes entry [entryId]. Removing the song playing moves on as Next
  /// does (the firmware's skip): the next song starts playing, even from
  /// pause; under repeat all on the last song, the start of a new round; on
  /// the last song otherwise, the end of the queue (nothing playing).
  Future<void> remove(int entryId);

  /// Clear Queue: keeps the song playing and removes every entry after it,
  /// without touching the song playing; it plays to its end and playback
  /// stops, whatever repeat says (repeat has nothing left to repeat). The
  /// songs before it stay, for Previous. Adding songs afterwards lifts the
  /// stop.
  Future<void> clearAfterCurrent();
}
