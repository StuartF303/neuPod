// SPDX-License-Identifier: MPL-2.0

import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:neupod/domain/playback/player.dart';
import 'package:neupod/domain/playback/player_state.dart';
import 'package:neupod/domain/playback/queue_edits.dart';
import 'package:neupod/domain/playback/queue_item.dart';
import 'package:neupod_audio/neupod_audio.dart';

/// The [Player] port on the in-repo engine plugin `neupod_audio` (decisions
/// 0001, 0002 and 0014).
///
/// The native queue mirrors [PlayerState.queue] index for index. Every
/// [setQueue] gets a fresh random queue id, and only engine events carrying
/// that id are applied. So an event about an earlier queue is never applied
/// to the current one: not one still in flight when the queue changed, not
/// an empty-queue snapshot answering an earlier request, and not one about a
/// queue an earlier Flutter engine set while the Android service lived on.
///
/// Each entry has an id, `<queueId>:<n>`, n counting every entry ever added
/// to the queue, so it survives inserts, removes, moves and wraps. An event
/// is placed in the mirror by its entry id; one naming an entry the mirror
/// does not have, or a repeat-all wrap the mirror cannot follow, makes the
/// player read the engine's queue back.
class NeupodPlayer implements Player {
  NeupodPlayer(
    this._audio, {
    Duration Function()? clock,
    String Function()? newQueueId,
  }) : _clock = clock ?? _monotonic,
       _newQueueId = newQueueId ?? _randomQueueId {
    _subscription = _audio.events.listen(_onEvent);
    unawaited(_audio.getState().then(_onEvent, onError: (Object _) {}));
  }

  final NeupodAudio _audio;
  final Duration Function() _clock;
  final String Function() _newQueueId;
  late final StreamSubscription<EngineEvent> _subscription;
  final _states = StreamController<PlayerState>.broadcast();

  PlayerState _state = PlayerState.empty;

  /// The id of the queue this player last set; null until it sets one.
  String? _queueId;

  /// The entry id of each entry of [PlayerState.queue], index for index.
  List<String> _entryIds = const [];

  /// The n of the next entry id of this queue.
  int _nextEntry = 0;

  /// The engine's repeat-all round for this queue, as last applied.
  int _round = 0;

  /// The next round's order (entry ids) as last handed to the engine; null
  /// for the same order.
  List<String>? _nextRound;

  /// Counts this player's own queue edits (setQueue, insert, removeAt,
  /// move, clear, adoptQueue). A read-back of the engine's queue taken
  /// before the latest edit is out of date and is not applied.
  int _edits = 0;

  /// A read-back of the engine's queue is in flight.
  bool _reconciling = false;

  /// Another read-back was asked for while one was in flight.
  bool _reconcileAgain = false;

  /// When [_state] was taken, on [_clock]; the base of [currentPosition].
  Duration _stateTakenAt = Duration.zero;

  /// The entry (queue id and item id) an error was last handled for.
  String? _skippedAfterError;

  @override
  PlayerState get state => _state;

  @override
  Stream<PlayerState> get states async* {
    yield _state;
    yield* _states.stream;
  }

  /// The position now: the last reported one, plus the time since while
  /// sound is playing, never past the end. Without a known duration (or a
  /// current item) it is not extrapolated, so it cannot run on unbounded.
  Duration get currentPosition {
    final duration = _state.duration;
    if (!_state.isPlaying || duration == null || _state.current == null) {
      return _state.position;
    }
    final position = _state.position + (_clock() - _stateTakenAt);
    return position > duration ? duration : position;
  }

  @override
  Stream<Duration> positions({
    Duration interval = const Duration(milliseconds: 200),
  }) async* {
    yield currentPosition;
    await for (final _ in Stream<void>.periodic(interval)) {
      yield currentPosition;
    }
  }

  @override
  Future<void> setQueue(
    List<QueueItem> items, {
    int startIndex = 0,
    Duration startPosition = Duration.zero,
  }) async {
    if (items.isNotEmpty) RangeError.checkValidIndex(startIndex, items);
    final queueId = _newQueueId();
    _queueId = queueId;
    _edits++;
    _nextEntry = 0;
    _round = 0;
    _nextRound = null;
    _skippedAfterError = null;
    final ids = _newEntryIds(items.length);
    _entryIds = ids;
    _publish(
      _state.copyWith(
        queue: List.unmodifiable(items),
        index: () => items.isEmpty ? null : startIndex,
        position: startPosition,
        status: items.isEmpty ? PlaybackStatus.idle : PlaybackStatus.loading,
        suppressed: false,
        duration: () => items.isEmpty ? null : items[startIndex].duration,
        format: () => null,
        error: () => null,
        round: 0,
        stopReason: () => null,
      ),
    );
    await _audio.setQueue(
      queueId,
      [for (final (i, item) in items.indexed) _engineItem(ids[i], item)],
      startIndex: startIndex,
      startPositionMs: startPosition.inMilliseconds,
    );
  }

  @override
  Future<bool> insert(
    int index,
    List<QueueItem> items, {
    QueueGuard? guard,
  }) async {
    if (items.isEmpty) return true;
    if (_queueId == null) {
      // No queue of this player's own yet: inserting makes one.
      RangeError.checkValueInInterval(index, 0, 0, 'index');
      await setQueue(items);
      return true;
    }
    RangeError.checkValueInInterval(index, 0, _state.queue.length, 'index');
    final ids = _newEntryIds(items.length);
    final ok = await _edit(
      guard,
      (id, round) => _audio.insert(
        index,
        [for (final (i, item) in items.indexed) _engineItem(ids[i], item)],
        expectedItemId: id,
        expectedRound: round,
      ),
    );
    if (!ok) return false;
    final wasEmpty = _state.current == null;
    _entryIds = insertedAt(_entryIds, index, ids);
    _publish(
      _state.copyWith(
        queue: insertedAt(_state.queue, index, items),
        index: () => indexAfterInsert(_state.index, index, items.length),
        status: wasEmpty ? PlaybackStatus.loading : null,
        duration: wasEmpty ? () => items.first.duration : null,
        stopReason: wasEmpty ? () => null : null,
      ),
    );
    return true;
  }

  @override
  Future<bool> removeAt(int index, {QueueGuard? guard}) async {
    RangeError.checkValidIndex(index, _state.queue);
    final ok = await _edit(
      guard,
      (id, round) =>
          _audio.remove(index, expectedItemId: id, expectedRound: round),
    );
    if (!ok) return false;
    _entryIds = removedAt(_entryIds, index);
    final rest = removedAt(_state.queue, index);
    _publish(
      _state.copyWith(
        queue: rest,
        index: () => indexAfterRemove(_state.index, index, rest.length),
      ),
    );
    return true;
  }

  @override
  Future<bool> removeRange(int start, int end, {QueueGuard? guard}) async {
    RangeError.checkValidRange(start, end, _state.queue.length);
    // An empty range with a guard still asks the engine: the caller wants to
    // know it is where it was seen (Clear Queue on the last song).
    if (start == end && guard == null) return true;
    final ok = await _edit(
      guard,
      (id, round) => _audio.removeRange(
        start,
        end,
        expectedItemId: id,
        expectedRound: round,
      ),
    );
    if (!ok) return false;
    if (start == end) return true;
    _entryIds = removedRange(_entryIds, start, end);
    final rest = removedRange(_state.queue, start, end);
    _publish(
      _state.copyWith(
        queue: rest,
        index: () =>
            indexAfterRemoveRange(_state.index, start, end, rest.length),
      ),
    );
    return true;
  }

  @override
  Future<bool> move(int from, int to, {QueueGuard? guard}) async {
    final queue = _state.queue;
    RangeError.checkValidIndex(from, queue, 'from');
    RangeError.checkValidIndex(to, queue, 'to');
    if (from == to) return true;
    final ok = await _edit(
      guard,
      (id, round) =>
          _audio.move(from, to, expectedItemId: id, expectedRound: round),
    );
    if (!ok) return false;
    _entryIds = moved(_entryIds, from, to);
    _publish(
      _state.copyWith(
        queue: moved(_state.queue, from, to),
        index: () => indexAfterMove(_state.index, from, to),
      ),
    );
    return true;
  }

  /// Sends a queue edit with [guard] given as the engine's entry id and
  /// round (decision 0014's ids); the mirror takes the edit only once the
  /// engine has. False when the engine refused it (`stale-queue`: it has
  /// moved on by itself) or the guard names no entry: the engine's state
  /// is read in first, so the caller sees where it is.
  Future<bool> _edit(
    QueueGuard? guard,
    Future<void> Function(String? itemId, int? round) send,
  ) async {
    String? id;
    int? round;
    if (guard != null) {
      if (guard.index < 0 || guard.index >= _entryIds.length) {
        await _catchUp();
        return false;
      }
      id = _entryIds[guard.index];
      round = guard.round;
    }
    // Counted before it is sent, so that a read-back of the engine's queue
    // overlapping the edit is taken again: one answered after the engine
    // made the edit but before this returns would otherwise be applied, and
    // the edit applied to the mirror a second time. A refused edit leaves an
    // overlapping read-back to be taken again, nothing worse.
    _edits++;
    final handed = _nextRound;
    try {
      await send(id, round);
    } on PlatformException catch (e) {
      if (e.code != 'stale-queue') rethrow;
      // The engine kept its next round (it refused the edit): so does the
      // mirror.
      await _catchUp();
      return false;
    }
    // Made: the engine dropped its next round with the edit.
    if (identical(_nextRound, handed)) _nextRound = null;
    return true;
  }

  /// Takes in the engine's state now (an edit was refused as stale).
  Future<void> _catchUp() async {
    try {
      _onEvent(await _audio.getState());
    } on Object {
      // The next event brings it.
    }
  }

  @override
  Future<void> clear() async {
    // The engine's queue id becomes null, and so does ours: its events
    // about the emptied queue are then this player's own.
    _queueId = null;
    _edits++;
    _entryIds = const [];
    _nextEntry = 0;
    _round = 0;
    _nextRound = null;
    _skippedAfterError = null;
    _publish(
      _state.copyWith(
        queue: const [],
        index: () => null,
        position: Duration.zero,
        status: PlaybackStatus.idle,
        playWhenReady: false,
        suppressed: false,
        duration: () => null,
        format: () => null,
        error: () => null,
        round: 0,
        stopReason: () => null,
      ),
    );
    await _audio.clear();
  }

  @override
  Future<void> setRepeatMode(RepeatMode mode) async {
    _publish(_state.copyWith(repeatMode: mode));
    await _audio.setRepeatMode(_engineRepeat(mode));
  }

  @override
  Future<bool> setNextRound(List<int>? order) async {
    List<String>? ids;
    if (order != null) {
      final n = _entryIds.length;
      final seen = <int>{};
      if (order.length != n ||
          !order.every((i) => i >= 0 && i < n && seen.add(i))) {
        throw ArgumentError.value(
          order,
          'order',
          'must list every index of the queue (0 to ${n - 1}) once',
        );
      }
      ids = List.unmodifiable([for (final i in order) _entryIds[i]]);
    }
    final round = _round;
    final edits = _edits;
    // Not the mirror's next round until the engine has taken it.
    _nextRound = null;
    try {
      await _audio.setNextRound(round, ids);
    } on PlatformException catch (e) {
      // The wrap it was meant for has happened: the round moved on.
      if (e.code == 'stale-round') return false;
      rethrow;
    }
    // Taken; unless the round or the queue changed while the call was in
    // flight: the engine then dropped it (an edit) or used it at the wrap
    // (sorted out by the read-back after a wrap). Either way it is not the
    // next round any more: false, and the caller gives a new one.
    if (_round != round || _edits != edits) return false;
    _nextRound = ids;
    return true;
  }

  @override
  Future<void> setGapless(bool on) async {
    _publish(_state.copyWith(gapless: on));
    await _audio.setGapless(on);
  }

  @override
  Future<bool> adoptQueue() async {
    final q = await _audio.getQueue();
    final queueId = q.queueId;
    if (queueId == null || q.items.isEmpty) return false;
    _queueId = queueId;
    _edits++;
    _skippedAfterError = null;
    _applyEngineQueue(q);
    // A next round the earlier player handed over is not known here: drop
    // it, so the engine's plan and the mirror agree (the queue controller
    // gives a new one).
    try {
      await _audio.setNextRound(q.round, null);
    } on PlatformException {
      // The round moved on meanwhile; the event and its read-back follow.
    }
    // The transport (status, position, format) comes with the snapshot.
    _onEvent(await _audio.getState());
    return true;
  }

  @override
  String? get queueId => _queueId;

  @override
  Future<String?> queueEndedWhileAway() async {
    final q = await _audio.getQueue();
    return q.items.isEmpty ? q.endedQueueId : null;
  }

  @override
  Future<void> play() => _audio.play();

  @override
  Future<void> pause() => _audio.pause();

  @override
  Future<void> seek(Duration position) =>
      _audio.seekTo(position.inMilliseconds);

  @override
  Future<void> skipTo(int index) => _audio.skipTo(index);

  @override
  Future<void> skipToNext() => _audio.skipToNext();

  @override
  Future<void> skipToPrevious() => _audio.skipToPrevious();

  @override
  Future<MediaSessionSnapshot> sessionSnapshot() async {
    final info = await _audio.getSessionInfo();
    Duration? ms(int? v) => v == null ? null : Duration(milliseconds: v);
    return MediaSessionSnapshot(
      title: info.title,
      artist: info.artist,
      album: info.album,
      duration: ms(info.durationMs),
      position: ms(info.positionMs),
      playbackRate: info.playbackRate,
      hasArtwork: info.hasArtwork,
      commands: {...?info.commands},
    );
  }

  /// Stops listening and unregisters the event handler. The native engine
  /// keeps playing (on Android it belongs to the media session service).
  @override
  Future<void> dispose() async {
    // First, before any await: a player created meanwhile registers its own
    // handler, which this must not clear afterwards.
    final audio = _audio.dispose();
    await _subscription.cancel();
    await _states.close();
    await audio;
  }

  void _onEvent(EngineEvent event) {
    if (_states.isClosed) return;
    // The engine lost this player's queue: a fresh engine (Android's service
    // recreated under the live app) reports no queue id, nothing queued and
    // its start count from the start. Shown as the queue emptied, with the
    // new count, so the queue controller sees it (it restores from its
    // record). The count must have dropped too, so a late answer about the
    // empty engine from before this player's first queue is not taken for
    // it.
    if (_queueId != null &&
        event.queueId == null &&
        event.queueLength == 0 &&
        event.startCount < _state.startCount) {
      _queueId = null;
      _edits++;
      _entryIds = const [];
      _nextEntry = 0;
      _round = 0;
      _nextRound = null;
      _skippedAfterError = null;
    }
    // Ours: the queue this player set. Before it has set one (both ids
    // null), only an empty engine counts as ours; a non-empty queue nobody
    // here set is someone else's.
    final ours =
        event.queueId == _queueId &&
        (event.queueId != null || event.queueLength == 0);
    final wrapped = ours && event.round != _round;
    final reordered = wrapped ? _wrapped(event) : null;
    // After every wrap the queue is read back once: an order handed over
    // just before the wrap may or may not have been used for it.
    if (wrapped) unawaited(_reconcile());
    // Engine-wide, whoever's queue it is.
    final engine = _state.copyWith(
      repeatMode: _repeat(event.repeatMode),
      output: _output(event.output),
    );
    if (!ours) {
      // About another queue. Before this player has set one, show what an
      // engine that is already playing is doing (adoptQueue takes its
      // queue); after that, ignore all but the engine-wide fields.
      _publish(
        _queueId == null
            ? engine.copyWith(
                status: _status(event.status),
                playWhenReady: event.playWhenReady,
                suppressed: _suppressed(event),
              )
            : engine,
      );
      return;
    }
    final emptied = event.queueLength == 0;
    final format = event.format;
    _publish(
      engine.copyWith(
        status: _status(event.status),
        playWhenReady: event.playWhenReady,
        suppressed: _suppressed(event),
        queue: emptied ? const [] : reordered,
        index: () => emptied ? null : _placed(event, exact: wrapped),
        position: Duration(milliseconds: event.positionMs),
        duration: () => event.durationMs == null
            ? null
            : Duration(milliseconds: event.durationMs!),
        format: () => format == null
            ? null
            : StreamFormat(
                codec: format.codec,
                sampleRate: format.sampleRate,
                channelCount: format.channelCount,
                bitsPerSample: format.bitsPerSample,
              ),
        error: () => event.errorMessage,
        startCount: event.startCount,
        round: event.round,
        stopReason: () => _stopReason(event.stopReason),
      ),
    );
    if (emptied) _entryIds = const [];
    _skipIfUnplayable(event);
  }

  /// The engine wrapped (repeat all): the queue took the next round's
  /// order, the one handed over, or the same order if none was. Applied to
  /// the mirror at once; [_placed] checks it against the event's entry.
  /// Returns the reordered queue, or null if the order stays.
  List<QueueItem>? _wrapped(EngineEvent event) {
    final order = _nextRound;
    _round = event.round;
    _nextRound = null;
    if (order == null || order.length != _entryIds.length) return null;
    final byId = {for (final (i, id) in _entryIds.indexed) id: _state.queue[i]};
    if (!order.every(byId.containsKey)) return null;
    _entryIds = List.unmodifiable(order);
    return List.unmodifiable([for (final id in order) byId[id]!]);
  }

  /// The event's current index in the mirror, found by its entry id (an
  /// event sent before an edit the engine has not seen yet still lands on
  /// the right entry). An entry the mirror does not have means the two
  /// differ: the engine's queue is read back. Just after a wrap ([exact])
  /// the entry must be at the event's index, or the round's order is not
  /// the one the mirror took, and the queue is read back too.
  int? _placed(EngineEvent event, {required bool exact}) {
    final id = event.itemId;
    final index = event.index;
    if (id == null || index == null) return index;
    if (index < _entryIds.length && _entryIds[index] == id) return index;
    final found = exact ? -1 : _entryIds.indexOf(id);
    if (found >= 0) return found;
    // Not in the mirror: keep the index shown until the read-back says.
    unawaited(_reconcile());
    return _state.index;
  }

  /// Reads the engine's queue back and makes the mirror match it. A
  /// read-back taken before one of this player's own edits is out of date
  /// (the engine may not have had the edit yet), so it is dropped and taken
  /// again; one asked for while another is in flight runs after it.
  Future<void> _reconcile() async {
    if (_reconciling) {
      _reconcileAgain = true;
      return;
    }
    _reconciling = true;
    try {
      for (var attempt = 0; attempt < _maxReadBacks; attempt++) {
        _reconcileAgain = false;
        final edits = _edits;
        final queueId = _queueId;
        if (queueId == null) return;
        final EngineQueue q;
        try {
          q = await _audio.getQueue();
        } on Object {
          return; // The next event that needs it asks again.
        }
        if (_states.isClosed || _queueId != queueId) return;
        // Taken before an edit of ours: out of date, take it again.
        if (_edits != edits) continue;
        // The engine holds another queue (one set after it, or none): the
        // events about it are not this player's.
        if (q.queueId != queueId) return;
        _applyEngineQueue(q);
        if (!_reconcileAgain) return;
      }
      // Every read-back crossed an edit of ours: give up until the next
      // event that needs one. Rare enough to be worth a line in debug.
      assert(() {
        debugPrint(
          'NeupodPlayer: queue read-back gave up after $_maxReadBacks '
          'out-of-date answers (queue $_queueId)',
        );
        return true;
      }());
    } finally {
      _reconciling = false;
    }
  }

  /// Read-backs in a row before giving up until the next event asks.
  static const _maxReadBacks = 8;

  /// Makes the mirror the engine's queue [q]: entries this player knows
  /// keep their [QueueItem]; others are rebuilt from the engine's items.
  ///
  /// It also clears the mirror's next round ([_nextRound]): the read-back
  /// does not say whether the engine still holds one, so until the next
  /// wrap the mirror does not reorder from it, and that wrap is placed by
  /// its own read-back instead (the engine's order may still be in force).
  void _applyEngineQueue(EngineQueue q) {
    final known = {
      for (final (i, id) in _entryIds.indexed) id: _state.queue[i],
    };
    _entryIds = List.unmodifiable([for (final item in q.items) item.id]);
    _nextEntry = _entryIds.fold(q.items.length, (next, id) {
      final n = _entryNumber(id);
      return n != null && n >= next ? n + 1 : next;
    });
    _round = q.round;
    _nextRound = null;
    _publish(
      _state.copyWith(
        queue: List.unmodifiable([
          for (final item in q.items) known[item.id] ?? _queueItem(item),
        ]),
        index: () => q.index,
        repeatMode: _repeat(q.repeatMode),
        round: q.round,
        gapless: q.gapless,
      ),
    );
  }

  /// The n of an entry id of the current queue, `<queueId>:<n>`.
  int? _entryNumber(String id) {
    final prefix = '$_queueId:';
    return id.startsWith(prefix)
        ? int.tryParse(id.substring(prefix.length))
        : null;
  }

  List<String> _newEntryIds(int count) => [
    for (var i = 0; i < count; i++) '$_queueId:${_nextEntry++}',
  ];

  /// An unplayable file never stops the queue (spec, Formats): go on to the
  /// next entry, once per failed entry, and only if the queue is still the
  /// one that failed when the skip is sent.
  ///
  /// Only for an engine that does not apply the rule itself
  /// ([EngineEvent.skipsUnplayable]); one that does skips (or keeps the
  /// error) by the firmware's rule, and this never acts.
  void _skipIfUnplayable(EngineEvent event) {
    final index = event.index;
    if (event.skipsUnplayable) return;
    if (event.errorMessage == null || index == null) return;
    final entry = '${event.queueId}/${event.itemId}';
    if (_skippedAfterError == entry) return;
    _skippedAfterError = entry;
    if (index + 1 >= event.queueLength) return;
    final queueId = event.queueId;
    // After the current turn, so a queue replaced meanwhile is seen.
    unawaited(
      Future.microtask(() async {
        if (_queueId != queueId) return;
        await _audio.skipTo(index + 1);
        if (event.playWhenReady && _queueId == queueId) await _audio.play();
      }),
    );
  }

  void _publish(PlayerState next) {
    _stateTakenAt = _clock();
    if (next == _state) return;
    _state = next;
    _states.add(next);
  }

  static EngineItem _engineItem(String id, QueueItem item) => EngineItem(
    id: id,
    uri: item.uri,
    trackId: item.id,
    title: item.title,
    artist: item.artist,
    album: item.album,
    artUri: item.artUri,
    durationMs: item.duration?.inMilliseconds,
  );

  static QueueItem _queueItem(EngineItem item) => QueueItem(
    id: item.trackId ?? item.id,
    uri: item.uri,
    title: item.title,
    artist: item.artist,
    album: item.album,
    artUri: item.artUri,
    duration: item.durationMs == null
        ? null
        : Duration(milliseconds: item.durationMs!),
  );

  static bool _suppressed(EngineEvent e) =>
      e.playWhenReady && e.status == EngineStatus.ready && !e.isPlaying;

  static PlaybackStatus _status(EngineStatus status) => switch (status) {
    EngineStatus.idle => PlaybackStatus.idle,
    EngineStatus.loading => PlaybackStatus.loading,
    EngineStatus.ready => PlaybackStatus.ready,
    EngineStatus.ended => PlaybackStatus.ended,
  };

  static StopReason? _stopReason(EngineStopReason? reason) => switch (reason) {
    null => null,
    EngineStopReason.stop => StopReason.stop,
    EngineStopReason.nextAtEnd => StopReason.nextAtEnd,
  };

  static RepeatMode _repeat(EngineRepeatMode mode) => switch (mode) {
    EngineRepeatMode.off => RepeatMode.off,
    EngineRepeatMode.one => RepeatMode.one,
    EngineRepeatMode.all => RepeatMode.all,
  };

  static EngineRepeatMode _engineRepeat(RepeatMode mode) => switch (mode) {
    RepeatMode.off => EngineRepeatMode.off,
    RepeatMode.one => EngineRepeatMode.one,
    RepeatMode.all => EngineRepeatMode.all,
  };

  static AudioOutput _output(EngineOutput o) => AudioOutput(
    route: switch (o.route) {
      EngineRoute.unknown => OutputRoute.unknown,
      EngineRoute.speaker => OutputRoute.speaker,
      EngineRoute.wiredHeadphones => OutputRoute.wiredHeadphones,
      EngineRoute.lineOut => OutputRoute.lineOut,
      EngineRoute.usb => OutputRoute.usb,
      EngineRoute.hdmi => OutputRoute.hdmi,
      EngineRoute.bluetooth => OutputRoute.bluetooth,
      EngineRoute.wireless => OutputRoute.wireless,
      EngineRoute.car => OutputRoute.car,
      EngineRoute.hearingAid => OutputRoute.hearingAid,
      EngineRoute.other => OutputRoute.other,
    },
    name: o.name,
    sampleRate: o.sampleRate,
    bitDepth: o.bitDepth,
  );
}

final _stopwatch = Stopwatch()..start();
Duration _monotonic() => _stopwatch.elapsed;

final _random = Random.secure();

/// 64 random bits as hex: unique across queues and app runs in practice.
String _randomQueueId() => [
  for (var i = 0; i < 4; i++)
    _random.nextInt(1 << 16).toRadixString(16).padLeft(4, '0'),
].join();
