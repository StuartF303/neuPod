// SPDX-License-Identifier: MPL-2.0

import 'package:neupod/domain/playback/player_state.dart';
import 'package:neupod/domain/playback/queue_item.dart';

/// The player port (decision 0006): implemented by the audio layer, faked in
/// tests, read by the UI through `playerStateProvider`.
///
/// The player plays the queue in the order given: the shuffle order is a
/// domain rule applied before the queue is set (decision 0001). Repeat and
/// gapless are applied by the engine, so the lock screen's Next, the end of
/// a track and a repeat-all wrap follow them without Dart; a shuffled
/// round's order is handed over ahead of the wrap with [setNextRound]
/// (decision 0014).
abstract interface class Player {
  /// The latest snapshot.
  PlayerState get state;

  /// The current snapshot first, then every change.
  Stream<PlayerState> get states;

  /// The playback position, extrapolated while playing, every [interval].
  Stream<Duration> positions({
    Duration interval = const Duration(milliseconds: 200),
  });

  /// Replaces the queue and loads [startIndex] at [startPosition]. Playback
  /// continues if it was playing; otherwise call [play]. Any next round
  /// ([setNextRound]) is dropped; repeat and gapless are kept.
  Future<void> setQueue(
    List<QueueItem> items, {
    int startIndex = 0,
    Duration startPosition = Duration.zero,
  });

  /// Inserts [items] before queue entry [index] (the queue's length
  /// appends): Play Next and Add to Queue. The current entry plays on; into
  /// an empty queue the first inserted entry is loaded.
  Future<void> insert(int index, List<QueueItem> items);

  /// Removes queue entry [index]. Removing the current entry loads the one
  /// that takes its place, or ends on the new last entry.
  Future<void> removeAt(int index);

  /// Moves queue entry [from] so that it ends up at [to]. The current entry
  /// plays on wherever it moves.
  Future<void> move(int from, int to);

  /// Empties the queue and stops.
  Future<void> clear();

  /// Repeat, applied by the engine with the firmware's rules: repeat one
  /// replays only a track that ends by itself (Next still moves on); repeat
  /// all wraps at the end, Next on the last entry too.
  Future<void> setRepeatMode(RepeatMode mode);

  /// The order of the next repeat-all round, made by the shuffle rules
  /// ahead of the wrap: [order] lists every index of the current queue once,
  /// the first opening the round. At the wrap the queue takes that order.
  /// Null wraps in the same order (shuffle off). Any queue change drops it:
  /// give it again after one, and after every change of
  /// [PlayerState.round].
  ///
  /// True when the engine took it for the wrap out of the current round;
  /// false when that wrap already happened, or the queue was edited while
  /// the call was in flight (give a new order: for the following round once
  /// [PlayerState.round] has moved, or for the edited queue). Throws [ArgumentError] if
  /// [order] is not a permutation of the queue's indexes.
  Future<bool> setNextRound(List<int>? order);

  /// Gapless on (the default) or off. Off still moves on by itself, with an
  /// ordinary stop and start between tracks. Shown in [PlayerState.gapless].
  Future<void> setGapless(bool on);

  /// Takes over the queue the engine is already playing (one the Android
  /// service kept alive while the app was gone), so it becomes this
  /// player's queue. False, and nothing changes, when the engine has none.
  Future<bool> adoptQueue();

  /// The id the engine knows the current queue by, null for none: saved
  /// with the resume record, to match [queueEndedWhileAway] against it.
  String? get queueId;

  /// The id of the queue Next on its last entry ended
  /// ([StopReason.nextAtEnd]), when the engine has no queue now and nothing
  /// replaced or played that queue since: the process died in between (a
  /// Bluetooth Next with no Dart running, then the process killed). Null
  /// otherwise. [clear] forgets it.
  Future<String?> queueEndedWhileAway();

  Future<void> play();

  Future<void> pause();

  Future<void> seek(Duration position);

  /// Jumps to the start of queue entry [index].
  Future<void> skipTo(int index);

  Future<void> skipToNext();

  /// The skip-back rule (`pq_prev`): from 4.0 s into the track (whole
  /// seconds played > 3) it restarts the track, before that it goes to the
  /// previous one; on the first entry it restarts and never wraps, even
  /// under repeat all.
  Future<void> skipToPrevious();

  /// What the lock screen and notification show now.
  Future<MediaSessionSnapshot> sessionSnapshot();

  Future<void> dispose();
}
