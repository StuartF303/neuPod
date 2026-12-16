// SPDX-License-Identifier: MPL-2.0

import 'package:neupod/domain/playback/player.dart';
import 'package:neupod/domain/playback/player_state.dart';
import 'package:neupod/domain/playback/queue_item.dart';

import 'fake_player.dart';

/// A [FakePlayer] that moves as an engine does (decision 0014): a new queue
/// starts at round 0 and counts a start, [skipTo] lands on the entry and
/// counts one, [setNextRound] answers from [nextRoundAnswers] (then true)
/// and keeps the order taken. The test plays the engine's own moves with
/// [advance], [wrap], [endTrack] and [stopAtEnd].
class EngineFakePlayer extends FakePlayer {
  EngineFakePlayer([super.initial]);

  /// What the next [setNextRound] calls answer; true once it is empty.
  final List<bool> nextRoundAnswers = [];

  /// The order taken for the next wrap, null for the same order.
  List<int>? handed;

  /// Every order given with [setNextRound], taken or not.
  final List<List<int>?> rounds = [];

  /// The position the player extrapolates while playing, when set: what
  /// [positions] gives, with no state sent (the engines send none for the
  /// position alone).
  Duration? clockPosition;

  /// States sent so far.
  int stateChanges = 0;

  /// [setQueue] throws (an engine that refuses the queue).
  bool failSetQueue = false;

  @override
  set state(PlayerState next) {
    stateChanges++;
    super.state = next;
  }

  @override
  Stream<Duration> positions({
    Duration interval = const Duration(milliseconds: 200),
  }) => Stream.value(clockPosition ?? state.position);

  PlayerState _at(int index, PlayerState s) => s.copyWith(
    index: () => index,
    position: Duration.zero,
    status: PlaybackStatus.ready,
    error: () => null,
    duration: () => s.queue[index].duration,
    startCount: s.startCount + 1,
    stopReason: () => null,
  );

  @override
  Future<void> setQueue(
    List<QueueItem> items, {
    int startIndex = 0,
    Duration startPosition = Duration.zero,
  }) async {
    calls.add('setQueue($startIndex, ${startPosition.inMilliseconds})');
    if (failSetQueue) throw StateError('the engine refused the queue');
    endedWhileAway = null;
    engineQueueId = 'fq${calls.length}';
    handed = null;
    state = state.copyWith(
      queue: List.unmodifiable(items),
      index: () => items.isEmpty ? null : startIndex,
      position: startPosition,
      status: items.isEmpty ? PlaybackStatus.idle : PlaybackStatus.ready,
      error: () => null,
      duration: () => items.isEmpty ? null : items[startIndex].duration,
      round: 0,
      startCount: state.startCount + 1,
      stopReason: () => null,
    );
  }

  @override
  Future<void> clear() async {
    handed = null;
    await super.clear();
    state = state.copyWith(round: 0);
  }

  @override
  Future<void> skipTo(int index) async {
    calls.add('skipTo($index)');
    state = _at(index, state);
  }

  @override
  Future<void> seek(Duration position) async {
    calls.add('seek(${position.inMilliseconds})');
    // A seek on an entry a command stopped loads it again (ready, paused),
    // which drops the reason; a failed entry refuses it.
    final stopped = state.stopReason != null && state.error == null;
    state = state.copyWith(
      position: position,
      status: stopped ? PlaybackStatus.ready : null,
      stopReason: stopped ? () => null : null,
    );
  }

  @override
  Future<bool> setNextRound(List<int>? order) async {
    calls.add('setNextRound');
    rounds.add(order);
    final ok = nextRoundAnswers.isEmpty || nextRoundAnswers.removeAt(0);
    if (ok) handed = order;
    return ok;
  }

  /// The engine went on to the next entry by itself (a track ended, the
  /// lock screen's Next).
  void advance() => state = _at(state.index! + 1, state);

  /// The engine's own state when it has moved on by itself and [state] has
  /// not shown it yet (an event still on its way): [advanceUnseen],
  /// [wrapUnseen]. A guarded queue edit is refused meanwhile, and the
  /// refusal reads the state in ([deliver]), as the real player does.
  PlayerState? _ahead;

  /// The engine went on to the next entry, the state not shown yet.
  void advanceUnseen() {
    final s = _ahead ?? state;
    _ahead = _at(s.index! + 1, s);
  }

  /// The engine wrapped (into the round handed over), the state not shown
  /// yet.
  void wrapUnseen() => _ahead = _wrapped(_ahead ?? state);

  /// Shows the moves not shown yet.
  void deliver() {
    final ahead = _ahead;
    _ahead = null;
    if (ahead != null) state = ahead;
  }

  /// Every guarded edit is refused (an engine that keeps moving on).
  bool refuseEdits = false;

  @override
  bool guardHolds(QueueGuard? guard) =>
      guard == null ||
      (!refuseEdits && _ahead == null && super.guardHolds(guard));

  @override
  Future<bool> refused() async {
    await super.refused();
    deliver();
    return false;
  }

  /// The engine moved back one entry by itself (the lock screen's
  /// Previous).
  void back() => state = _at(state.index! - 1, state);

  /// The engine wrapped (repeat all): into the round handed over, if any.
  void wrap() => state = _wrapped(state);

  PlayerState _wrapped(PlayerState s) {
    final order = handed;
    handed = null;
    final queue = order == null
        ? s.queue
        : List<QueueItem>.unmodifiable([for (final i in order) s.queue[i]]);
    return _at(0, s.copyWith(queue: queue, round: s.round + 1));
  }

  /// The last entry played out with nothing to follow.
  void endTrack() => state = state.copyWith(
    status: PlaybackStatus.ended,
    position: state.duration,
  );

  /// The engine stops on its own command, the queue kept: Next on the last
  /// entry from the lock screen, a headset or Bluetooth
  /// ([StopReason.nextAtEnd], the default), or a plain Stop
  /// ([StopReason.stop]).
  void stopAtEnd([StopReason reason = StopReason.nextAtEnd]) =>
      state = state.copyWith(
        status: PlaybackStatus.idle,
        playWhenReady: false,
        stopReason: () => reason,
      );
}
