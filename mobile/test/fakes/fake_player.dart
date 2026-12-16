// SPDX-License-Identifier: MPL-2.0

import 'dart:async';

import 'package:neupod/domain/playback/player.dart';
import 'package:neupod/domain/playback/player_state.dart';
import 'package:neupod/domain/playback/queue_edits.dart';
import 'package:neupod/domain/playback/queue_item.dart';

/// A [Player] for widget tests: records commands, and the test sets [state].
/// Queue edits and the repeat mode change [state] as the engine would.
class FakePlayer implements Player {
  FakePlayer([PlayerState initial = PlayerState.empty]) : _state = initial;

  final _states = StreamController<PlayerState>.broadcast();
  final calls = <String>[];
  PlayerState _state;
  MediaSessionSnapshot session = const MediaSessionSnapshot();

  /// What [adoptQueue] finds in the engine; null for nothing.
  PlayerState? engineQueue;

  /// What [queueEndedWhileAway] says; [clear] forgets it, as the engines do.
  String? endedWhileAway;

  int _queues = 0;

  /// What [queueId] gives: a new id for each [setQueue] (and an [insert]
  /// into no queue), null after [clear]; [adoptQueue] keeps the engine's.
  String? engineQueueId;

  @override
  String? get queueId => engineQueueId;

  @override
  PlayerState get state => _state;

  set state(PlayerState next) {
    _state = next;
    _states.add(next);
  }

  @override
  Stream<PlayerState> get states async* {
    yield _state;
    yield* _states.stream;
  }

  /// A single value, so widget tests do not leave a periodic timer running.
  @override
  Stream<Duration> positions({
    Duration interval = const Duration(milliseconds: 200),
  }) => Stream.value(_state.position);

  @override
  Future<void> setQueue(
    List<QueueItem> items, {
    int startIndex = 0,
    Duration startPosition = Duration.zero,
  }) async {
    calls.add('setQueue(${items.map((i) => i.uri).join(', ')})');
    endedWhileAway = null;
    engineQueueId = 'fq${++_queues}';
    state = _state.copyWith(
      queue: items,
      index: () => startIndex,
      stopReason: () => null,
    );
  }

  /// The guard of a queue edit holds: the engine is where the caller saw
  /// it.
  bool guardHolds(QueueGuard? guard) =>
      guard == null ||
      (guard.index == _state.index && guard.round == _state.round);

  @override
  Future<bool> insert(
    int index,
    List<QueueItem> items, {
    QueueGuard? guard,
  }) async {
    if (!guardHolds(guard)) return refused();
    calls.add('insert($index, ${items.map((i) => i.uri).join(', ')})');
    final wasEmpty = _state.current == null;
    if (wasEmpty) {
      endedWhileAway = null;
      engineQueueId ??= 'fq${++_queues}';
    }
    state = _state.copyWith(
      queue: insertedAt(_state.queue, index, items),
      index: () => indexAfterInsert(_state.index, index, items.length),
      stopReason: wasEmpty ? () => null : null,
    );
    return true;
  }

  @override
  Future<bool> removeAt(int index, {QueueGuard? guard}) async {
    if (!guardHolds(guard)) return refused();
    calls.add('removeAt($index)');
    final rest = removedAt(_state.queue, index);
    state = _state.copyWith(
      queue: rest,
      index: () => indexAfterRemove(_state.index, index, rest.length),
    );
    return true;
  }

  @override
  Future<bool> removeRange(int start, int end, {QueueGuard? guard}) async {
    if (!guardHolds(guard)) return refused();
    calls.add('removeRange($start, $end)');
    final rest = removedRange(_state.queue, start, end);
    state = _state.copyWith(
      queue: rest,
      index: () => indexAfterRemoveRange(_state.index, start, end, rest.length),
    );
    return true;
  }

  @override
  Future<bool> move(int from, int to, {QueueGuard? guard}) async {
    if (!guardHolds(guard)) return refused();
    calls.add('move($from, $to)');
    state = _state.copyWith(
      queue: moved(_state.queue, from, to),
      index: () => indexAfterMove(_state.index, from, to),
    );
    return true;
  }

  /// A queue edit refused (its guard did not hold): logged, false.
  Future<bool> refused() async {
    calls.add('refused');
    return false;
  }

  @override
  Future<void> clear() async {
    calls.add('clear');
    endedWhileAway = null;
    engineQueueId = null;
    state = _state.copyWith(
      queue: const [],
      index: () => null,
      status: PlaybackStatus.idle,
      playWhenReady: false,
      stopReason: () => null,
    );
  }

  @override
  Future<void> setRepeatMode(RepeatMode mode) async {
    calls.add('setRepeatMode(${mode.name})');
    state = _state.copyWith(repeatMode: mode);
  }

  @override
  Future<bool> setNextRound(List<int>? order) async {
    calls.add('setNextRound($order)');
    return true;
  }

  @override
  Future<void> setGapless(bool on) async {
    calls.add('setGapless($on)');
    state = _state.copyWith(gapless: on);
  }

  @override
  Future<bool> adoptQueue() async {
    calls.add('adoptQueue');
    final found = engineQueue;
    if (found == null || found.queue.isEmpty) return false;
    engineQueueId ??= 'engine';
    state = found;
    return true;
  }

  @override
  Future<String?> queueEndedWhileAway() async {
    calls.add('queueEndedWhileAway');
    return endedWhileAway;
  }

  /// Play loads the entry again after a stop, which drops the stop reason.
  @override
  Future<void> play() async {
    calls.add('play');
    state = _state.copyWith(playWhenReady: true, stopReason: () => null);
  }

  @override
  Future<void> pause() async {
    calls.add('pause');
    state = _state.copyWith(playWhenReady: false);
  }

  @override
  Future<void> seek(Duration position) async =>
      calls.add('seek(${position.inMilliseconds})');

  @override
  Future<void> skipTo(int index) async => calls.add('skipTo($index)');

  @override
  Future<void> skipToNext() async => calls.add('skipToNext');

  @override
  Future<void> skipToPrevious() async => calls.add('skipToPrevious');

  @override
  Future<MediaSessionSnapshot> sessionSnapshot() async => session;

  @override
  Future<void> dispose() => _states.close();
}
