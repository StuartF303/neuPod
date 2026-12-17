// SPDX-License-Identifier: MPL-2.0

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neupod/audio/neupod_player.dart';
import 'package:neupod/domain/playback/player.dart';
import 'package:neupod/domain/playback/player_state.dart';
import 'package:neupod/domain/playback/queue_item.dart';
import 'package:neupod_audio/neupod_audio.dart';

/// Stands in for the native engine: records commands, and lets a test send
/// the events the engine would. [getState] can be held back with
/// [stateReply] to reorder its answer against later events.
class FakeNeupodAudio implements NeupodAudio {
  final _events = StreamController<EngineEvent>.broadcast(sync: true);
  final calls = <String>[];
  List<EngineItem> queue = [];
  String? queueId;
  Completer<EngineEvent>? stateReply;
  EngineEvent initial = _event(
    queueId: null,
    itemId: null,
    index: null,
    status: EngineStatus.idle,
    playWhenReady: false,
    queueLength: 0,
  );
  SessionInfo session = SessionInfo(hasArtwork: false);
  bool disposed = false;

  void emit(EngineEvent event) => _events.add(event);

  @override
  Stream<EngineEvent> get events => _events.stream;

  @override
  Future<void> setQueue(
    String queueId,
    List<EngineItem> items, {
    int startIndex = 0,
    int startPositionMs = 0,
  }) async {
    this.queueId = queueId;
    queue = items;
    calls.add('setQueue($startIndex, $startPositionMs)');
  }

  /// The guard each queue edit was sent with: (entry id, round).
  final guards = <(String?, int?)>[];

  /// The next queue edit is refused as `stale-queue` when set.
  bool refuseNextEdit = false;

  Future<void> _edit(String call, String? id, int? round) async {
    guards.add((id, round));
    if (refuseNextEdit) {
      refuseNextEdit = false;
      calls.add('refused $call');
      throw PlatformException(code: 'stale-queue');
    }
    calls.add(call);
  }

  @override
  Future<void> insert(
    int index,
    List<EngineItem> items, {
    String? expectedItemId,
    int? expectedRound,
  }) async {
    await _edit('insert($index)', expectedItemId, expectedRound);
    inserted.add(items);
  }

  @override
  Future<void> remove(
    int index, {
    String? expectedItemId,
    int? expectedRound,
  }) => _edit('remove($index)', expectedItemId, expectedRound);

  @override
  Future<void> removeRange(
    int start,
    int end, {
    String? expectedItemId,
    int? expectedRound,
  }) => _edit('removeRange($start, $end)', expectedItemId, expectedRound);

  @override
  Future<void> move(
    int from,
    int to, {
    String? expectedItemId,
    int? expectedRound,
  }) => _edit('move($from, $to)', expectedItemId, expectedRound);

  @override
  Future<void> clear() async => calls.add('clear');

  /// What [getQueue] answers.
  EngineQueue engineQueue = EngineQueue(
    items: [],
    round: 0,
    repeatMode: EngineRepeatMode.off,
    gapless: true,
  );
  final inserted = <List<EngineItem>>[];
  final rounds = <List<String>?>[];
  final roundsAfter = <int>[];

  /// When set, each getQueue answers with the next of these, held until the
  /// test completes it (to reorder a read-back against edits and events).
  final queueReplies = <Completer<EngineQueue>>[];

  /// When set, the next setNextRound answers with it (held, or failing).
  Completer<void>? roundReply;

  @override
  Future<EngineQueue> getQueue() async {
    calls.add('getQueue');
    if (queueReplies.isNotEmpty) return queueReplies.removeAt(0).future;
    return engineQueue;
  }

  @override
  Future<void> setRepeatMode(EngineRepeatMode mode) async =>
      calls.add('setRepeatMode(${mode.name})');

  @override
  Future<void> setNextRound(int afterRound, List<String>? itemIds) async {
    roundsAfter.add(afterRound);
    rounds.add(itemIds);
    calls.add('setNextRound');
    final reply = roundReply;
    roundReply = null;
    if (reply != null) await reply.future;
  }

  @override
  Future<void> setGapless(bool on) async => calls.add('setGapless($on)');

  @override
  Future<void> startPcmCapture(
    String path, {
    required Duration maxDuration,
    bool holdAtEnd = true,
  }) async => calls.add('startPcmCapture');

  @override
  Future<PcmCapture?> stopPcmCapture() async => null;

  @override
  Future<String> debugEngine(String action) async => '';

  @override
  Future<void> play() async => calls.add('play');

  @override
  Future<void> pause() async => calls.add('pause');

  @override
  Future<void> seekTo(int positionMs) async => calls.add('seekTo($positionMs)');

  @override
  Future<void> skipTo(int index) async => calls.add('skipTo($index)');

  @override
  Future<void> skipToNext() async => calls.add('skipToNext');

  @override
  Future<void> skipToPrevious() async => calls.add('skipToPrevious');

  @override
  Future<EngineEvent> getState() => stateReply?.future ?? Future.value(initial);

  @override
  Future<SessionInfo> getSessionInfo() async => session;

  @override
  Future<void> dispose() async {
    disposed = true;
    await _events.close();
  }
}

const _flac = QueueItem(
  id: 't1',
  uri: 'content://x/1.flac',
  title: 'One',
  artist: 'A',
  album: 'B',
  artUri: 'file:///art.png',
  duration: Duration(seconds: 3),
);
const _mp3 = QueueItem(id: 't2', uri: 'content://x/2.mp3', title: 'Two');

EngineEvent _event({
  required String? queueId,
  String? itemId,
  int? index = 0,
  EngineStatus status = EngineStatus.ready,
  bool playWhenReady = true,
  bool? isPlaying,
  int positionMs = 0,
  int? durationMs = 3000,
  int queueLength = 2,
  String? error,
  EngineFormat? format,
  int startCount = 0,
  bool skipsUnplayable = false,
  int round = 0,
  EngineRepeatMode repeatMode = EngineRepeatMode.off,
  EngineOutput? output,
  EngineStopReason? stopReason,
}) => EngineEvent(
  skipsUnplayable: skipsUnplayable,
  startCount: startCount,
  round: round,
  repeatMode: repeatMode,
  output: output ?? EngineOutput(route: EngineRoute.unknown),
  queueId: queueId,
  status: status,
  playWhenReady: playWhenReady,
  isPlaying: isPlaying ?? (playWhenReady && status == EngineStatus.ready),
  index: index,
  itemId:
      itemId ?? (queueId == null || index == null ? null : '$queueId:$index'),
  positionMs: positionMs,
  durationMs: durationMs,
  queueLength: queueLength,
  errorMessage: error,
  format: format,
  stopReason: stopReason,
);

/// The engine's queue [queueId] holding [entries] (entry id, track).
EngineQueue _engineQueue(
  String queueId,
  List<(String, QueueItem)> entries, {
  int? index = 0,
  int round = 0,
}) => EngineQueue(
  queueId: queueId,
  items: [
    for (final (id, item) in entries)
      EngineItem(
        id: id,
        uri: item.uri,
        trackId: item.id,
        title: item.title,
        artist: item.artist,
        album: item.album,
        artUri: item.artUri,
        durationMs: item.duration?.inMilliseconds,
      ),
  ],
  index: index,
  round: round,
  repeatMode: EngineRepeatMode.all,
  gapless: true,
);

/// An empty, idle engine with no queue id: a fresh engine's snapshot.
EngineEvent _emptyEngine() => _event(
  queueId: null,
  index: null,
  status: EngineStatus.idle,
  playWhenReady: false,
  queueLength: 0,
);

void main() {
  late FakeNeupodAudio audio;
  late Duration now;
  late NeupodPlayer player;
  late int queues;

  NeupodPlayer makePlayer(FakeNeupodAudio audio) =>
      NeupodPlayer(audio, clock: () => now, newQueueId: () => 'q${++queues}');

  setUp(() async {
    audio = FakeNeupodAudio();
    now = Duration.zero;
    queues = 0;
    player = makePlayer(audio);
    await pumpEventQueue();
  });

  tearDown(() => player.dispose());

  test('setQueue sends every field, under a new queue id', () async {
    await player.setQueue([_flac, _mp3], startIndex: 1);

    expect(audio.calls, ['setQueue(1, 0)']);
    expect(audio.queueId, 'q1');
    expect(audio.queue.map((i) => i.id), ['q1:0', 'q1:1']);
    final first = audio.queue.first;
    expect(first.uri, _flac.uri);
    expect(first.title, 'One');
    expect(first.artist, 'A');
    expect(first.album, 'B');
    expect(first.artUri, 'file:///art.png');
    expect(first.durationMs, 3000);
    expect(player.state.queue, [_flac, _mp3]);
    expect(player.state.index, 1);
    expect(player.state.status, PlaybackStatus.loading);

    await player.setQueue([_flac]);
    expect(audio.queueId, 'q2');
  });

  test('queue ids are random by default', () async {
    final a = FakeNeupodAudio();
    final p = NeupodPlayer(a);
    await p.setQueue([_flac]);
    final first = a.queueId;
    await p.setQueue([_flac]);
    expect(first, matches(RegExp(r'^[0-9a-f]{16}$')));
    expect(a.queueId, isNot(first));
    await p.dispose();
  });

  test(
    'a fresh engine (no queue id, nothing queued, its start count from '
    'the start) is this queue lost: shown emptied with the new count',
    () async {
      await player.setQueue([_flac, _mp3]);
      audio.emit(_event(queueId: 'q1', itemId: 'q1:0', startCount: 5));
      await pumpEventQueue();
      expect(player.state.queue, hasLength(2));
      expect(player.state.startCount, 5);

      // Android's service recreated under the live app.
      audio.emit(_emptyEngine());
      await pumpEventQueue();
      expect(player.state.queue, isEmpty);
      expect(player.state.index, isNull);
      expect(player.state.startCount, 0);
      expect(player.state.status, PlaybackStatus.idle);

      // A new queue on the fresh engine is followed as usual.
      await player.setQueue([_flac]);
      audio.emit(
        _event(queueId: 'q2', itemId: 'q2:0', queueLength: 1, startCount: 1),
      );
      await pumpEventQueue();
      expect(player.state.queue, [_flac]);
      expect(player.state.startCount, 1);
    },
  );

  test('an empty engine whose count did not drop (a late answer from before '
      'the first queue) does not take the queue away', () async {
    audio.emit(_event(queueId: 'q1', itemId: 'q1:0', startCount: 0));
    await player.setQueue([_flac, _mp3]);
    audio.emit(_event(queueId: 'q1', itemId: 'q1:0', startCount: 3));
    await pumpEventQueue();
    audio.emit(
      _event(
        queueId: null,
        index: null,
        status: EngineStatus.idle,
        playWhenReady: false,
        queueLength: 0,
        startCount: 3,
      ),
    );
    await pumpEventQueue();
    expect(player.state.queue, hasLength(2));
  });

  test('setQueue rejects a start index outside the queue', () {
    expect(() => player.setQueue([_flac], startIndex: 1), throwsRangeError);
  });

  test('engine events become player states', () async {
    await player.setQueue([_flac, _mp3]);
    final states = <PlayerState>[];
    final sub = player.states.listen(states.add);
    await pumpEventQueue();

    audio.emit(
      _event(
        queueId: 'q1',
        index: 1,
        positionMs: 250,
        format: EngineFormat(
          codec: 'audio/mpeg',
          sampleRate: 44100,
          channelCount: 2,
        ),
      ),
    );

    final s = player.state;
    expect(s.status, PlaybackStatus.ready);
    expect(s.playWhenReady, isTrue);
    expect(s.isPlaying, isTrue);
    expect(s.index, 1);
    expect(s.current, _mp3);
    expect(s.position, const Duration(milliseconds: 250));
    expect(s.duration, const Duration(seconds: 3));
    expect(
      s.format,
      const StreamFormat(
        codec: 'audio/mpeg',
        sampleRate: 44100,
        channelCount: 2,
      ),
    );
    await pumpEventQueue();
    expect(states.last, s);
    await sub.cancel();
  });

  test('the engine\'s stop reason reaches the state, and a new queue drops '
      'it', () async {
    await player.setQueue([_flac, _mp3]);
    expect(player.state.stopReason, isNull);
    for (final (engine, domain) in [
      (EngineStopReason.nextAtEnd, StopReason.nextAtEnd),
      (EngineStopReason.stop, StopReason.stop),
    ]) {
      audio.emit(
        _event(
          queueId: 'q1',
          index: 1,
          status: EngineStatus.idle,
          playWhenReady: false,
          stopReason: engine,
        ),
      );
      expect(player.state.status, PlaybackStatus.idle);
      expect(player.state.stopReason, domain);
      expect(player.state.queue, hasLength(2), reason: 'the queue is kept');
    }
    audio.emit(_event(queueId: 'q1', index: 1));
    expect(player.state.stopReason, isNull);

    audio.emit(
      _event(
        queueId: 'q1',
        status: EngineStatus.idle,
        playWhenReady: false,
        stopReason: EngineStopReason.nextAtEnd,
      ),
    );
    await player.setQueue([_flac]);
    expect(player.state.stopReason, isNull);
  });

  test(
    'an earlier queue\'s nextAtEnd arriving after setQueue is ignored',
    () async {
      await player.setQueue([_flac, _mp3]);
      await player.setQueue([_mp3]);
      audio.emit(
        _event(
          queueId: 'q1',
          index: 1,
          status: EngineStatus.idle,
          playWhenReady: false,
          stopReason: EngineStopReason.nextAtEnd,
        ),
      );
      expect(player.state.stopReason, isNull);
      expect(player.state.queue, [_mp3]);
    },
  );

  test(
    'queueEndedWhileAway: an empty engine that remembers an ended queue',
    () async {
      audio.engineQueue = EngineQueue(
        items: [],
        round: 0,
        repeatMode: EngineRepeatMode.off,
        gapless: true,
        endedQueueId: 'q7',
      );
      expect(await player.queueEndedWhileAway(), 'q7');
      // A queue the engine still has is adopted instead (its own state says).
      audio.engineQueue = _engineQueue('q7', [('q7:0', _flac)])
        ..endedQueueId = 'q7';
      expect(await player.queueEndedWhileAway(), isNull);
      audio.engineQueue = EngineQueue(
        items: [],
        round: 0,
        repeatMode: EngineRepeatMode.off,
        gapless: true,
      );
      expect(await player.queueEndedWhileAway(), isNull);
    },
  );

  test('queueId is the id given to the engine', () async {
    expect(player.queueId, isNull);
    await player.setQueue([_flac]);
    expect(player.queueId, 'q1');
    await player.clear();
    expect(player.queueId, isNull);
  });

  test('states starts with the current snapshot', () async {
    await player.setQueue([_flac]);
    expect(await player.states.first, player.state);
  });

  test('events about an earlier queue do not move the current one', () async {
    await player.setQueue([_flac, _mp3]);
    await player.setQueue([_mp3]);

    audio.emit(_event(queueId: 'q1', index: 1, positionMs: 999));

    expect(player.state.index, 0);
    expect(player.state.queue, [_mp3]);
    expect(player.state.position, Duration.zero);
  });

  test('a late empty getState reply does not wipe a queue set since', () async {
    final a = FakeNeupodAudio()..stateReply = Completer<EngineEvent>();
    final p = makePlayer(a);
    await p.setQueue([_flac, _mp3]);
    a.emit(_event(queueId: 'q1', positionMs: 100));

    a.stateReply!.complete(_emptyEngine());
    await pumpEventQueue();

    expect(p.state.queue, [_flac, _mp3]);
    expect(p.state.index, 0);
    expect(p.state.position, const Duration(milliseconds: 100));
    await p.dispose();
  });

  test(
    'an empty snapshot before setQueue is applied, then the queue',
    () async {
      final a = FakeNeupodAudio()..stateReply = Completer<EngineEvent>();
      final p = makePlayer(a);
      a.stateReply!.complete(_emptyEngine());
      await pumpEventQueue();
      expect(p.state.queue, isEmpty);

      await p.setQueue([_flac]);
      a.emit(_event(queueId: 'q1', queueLength: 1));
      expect(p.state.queue, [_flac]);
      expect(p.state.status, PlaybackStatus.ready);
      await p.dispose();
    },
  );

  test(
    'an Android controller-connected empty event after setQueue is ignored',
    () async {
      await player.setQueue([_flac]);
      audio.emit(_emptyEngine());
      expect(player.state.queue, [_flac]);
      expect(player.state.index, 0);
    },
  );

  test(
    'an old queue from a service that outlived the app is not adopted',
    () async {
      // The service still plays a queue an earlier Flutter engine set. Its
      // item ids even look like this player's would.
      final a = FakeNeupodAudio()
        ..initial = _event(queueId: 'old', itemId: 'q1:0', queueLength: 1);
      final p = makePlayer(a);
      await pumpEventQueue();
      expect(p.state.status, PlaybackStatus.ready);
      expect(p.state.playWhenReady, isTrue);
      expect(p.state.queue, isEmpty);

      await p.setQueue([_mp3]);
      a.emit(_event(queueId: 'old', itemId: 'q1:0', positionMs: 777));
      expect(p.state.queue, [_mp3]);
      expect(p.state.position, Duration.zero);
      expect(p.state.status, PlaybackStatus.loading);
      await p.dispose();
    },
  );

  test(
    'before any setQueue, a non-empty queue without an id is transport only',
    () async {
      audio.emit(_event(queueId: null, itemId: 'x:0', positionMs: 500));
      expect(player.state.status, PlaybackStatus.ready);
      expect(player.state.playWhenReady, isTrue);
      expect(player.state.queue, isEmpty);
      expect(player.state.index, isNull);
      expect(player.state.position, Duration.zero);
    },
  );

  test('without a duration the position is not extrapolated', () async {
    await player.setQueue([_mp3]);
    audio.emit(
      _event(queueId: 'q1', positionMs: 700, durationMs: null, queueLength: 1),
    );
    now = const Duration(hours: 1);
    expect(player.currentPosition, const Duration(milliseconds: 700));
  });

  test('an emptied queue of our own empties the player', () async {
    await player.setQueue([_flac]);
    audio.emit(
      _event(
        queueId: 'q1',
        index: null,
        status: EngineStatus.idle,
        queueLength: 0,
      ),
    );
    expect(player.state.queue, isEmpty);
    expect(player.state.index, isNull);
  });

  test('the position runs on while playing and stops at the end', () async {
    await player.setQueue([_flac, _mp3]);
    audio.emit(_event(queueId: 'q1', positionMs: 1000));

    now = const Duration(milliseconds: 500);
    expect(player.currentPosition, const Duration(milliseconds: 1500));
    now = const Duration(seconds: 10);
    expect(player.currentPosition, const Duration(seconds: 3));

    audio.emit(_event(queueId: 'q1', positionMs: 1200, playWhenReady: false));
    now = const Duration(seconds: 20);
    expect(player.currentPosition, const Duration(milliseconds: 1200));
  });

  test('the position holds while playback is suppressed', () async {
    await player.setQueue([_flac]);
    audio.emit(
      _event(queueId: 'q1', positionMs: 1000, isPlaying: false, queueLength: 1),
    );
    expect(player.state.suppressed, isTrue);
    expect(player.state.playWhenReady, isTrue);
    expect(player.state.isPlaying, isFalse);
    now = const Duration(seconds: 1);
    expect(player.currentPosition, const Duration(milliseconds: 1000));
  });

  test('positions yields the extrapolated position', () async {
    await player.setQueue([_flac]);
    audio.emit(_event(queueId: 'q1', positionMs: 400, queueLength: 1));
    expect(await player.positions().first, const Duration(milliseconds: 400));
  });

  test('an unplayable item is skipped, once, and playback goes on', () async {
    await player.setQueue([_flac, _mp3]);
    audio.emit(
      _event(queueId: 'q1', status: EngineStatus.idle, error: 'cannot decode'),
    );
    await pumpEventQueue();

    expect(player.state.error, 'cannot decode');
    expect(audio.calls.skip(1), ['skipTo(1)', 'play']);

    audio.emit(
      _event(queueId: 'q1', status: EngineStatus.idle, error: 'cannot decode'),
    );
    await pumpEventQueue();
    expect(audio.calls.skip(1), ['skipTo(1)', 'play']);
  });

  test(
    'a skip after an error is dropped if the queue changed meanwhile',
    () async {
      await player.setQueue([_flac, _mp3]);
      audio.emit(
        _event(
          queueId: 'q1',
          status: EngineStatus.idle,
          error: 'cannot decode',
        ),
      );
      // Same turn: the queue is replaced before the skip runs.
      final replacing = player.setQueue([_mp3]);
      await replacing;
      await pumpEventQueue();
      expect(audio.calls.where((c) => c.startsWith('skipTo')), isEmpty);
    },
  );

  test('a file that fails mid-play moves the queue on (the device skips a '
      'track that errors: service() in app/runtime/player.c)', () async {
    const third = QueueItem(id: 't3', uri: 'content://x/3.wav', title: 'Three');
    await player.setQueue([_flac, _mp3, third]);
    // Playing the first file, 1.2 s in.
    audio.emit(_event(queueId: 'q1', positionMs: 1200, queueLength: 3));
    await pumpEventQueue();
    expect(player.state.isPlaying, isTrue);
    // The decoder fails part-way through it.
    audio.emit(
      _event(
        queueId: 'q1',
        status: EngineStatus.idle,
        positionMs: 1300,
        queueLength: 3,
        error: 'decoding error',
      ),
    );
    await pumpEventQueue();
    expect(player.state.error, 'decoding error');
    expect(audio.calls.skip(1), ['skipTo(1)', 'play']);

    // The next one plays; then it fails too: on to the third, not stopped.
    audio.emit(_event(queueId: 'q1', index: 1, queueLength: 3));
    audio.emit(
      _event(
        queueId: 'q1',
        index: 1,
        status: EngineStatus.idle,
        positionMs: 500,
        queueLength: 3,
        error: 'decoding error',
      ),
    );
    await pumpEventQueue();
    expect(audio.calls.skip(1), ['skipTo(1)', 'play', 'skipTo(2)', 'play']);
  });

  test(
    'a skip after a failure while paused moves on without playing',
    () async {
      await player.setQueue([_flac, _mp3]);
      audio.emit(
        _event(
          queueId: 'q1',
          status: EngineStatus.idle,
          playWhenReady: false,
          error: 'cannot decode',
        ),
      );
      await pumpEventQueue();
      expect(audio.calls.skip(1), ['skipTo(1)']);
    },
  );

  test('an unplayable last item stops without skipping', () async {
    await player.setQueue([_flac, _mp3]);
    audio.emit(
      _event(
        queueId: 'q1',
        index: 1,
        status: EngineStatus.idle,
        error: 'cannot decode',
      ),
    );
    await pumpEventQueue();
    expect(audio.calls, ['setQueue(0, 0)']);
  });

  test('transport commands reach the engine', () async {
    await player.play();
    await player.pause();
    await player.seek(const Duration(milliseconds: 1500));
    await player.skipTo(1);
    await player.skipToNext();
    await player.skipToPrevious();
    expect(audio.calls, [
      'play',
      'pause',
      'seekTo(1500)',
      'skipTo(1)',
      'skipToNext',
      'skipToPrevious',
    ]);
  });

  test('sessionSnapshot maps the media session', () async {
    audio.session = SessionInfo(
      title: 'One',
      artist: 'A',
      album: 'B',
      durationMs: 3000,
      positionMs: 1000,
      playbackRate: 1,
      hasArtwork: true,
      commands: ['play', 'pause', 'seek'],
    );
    final s = await player.sessionSnapshot();
    expect(s.title, 'One');
    expect(s.artist, 'A');
    expect(s.album, 'B');
    expect(s.duration, const Duration(seconds: 3));
    expect(s.position, const Duration(seconds: 1));
    expect(s.playbackRate, 1);
    expect(s.hasArtwork, isTrue);
    expect(s.commands, {'play', 'pause', 'seek'});
  });

  test('dispose releases the engine bridge', () async {
    final a = FakeNeupodAudio();
    final p = makePlayer(a);
    await p.dispose();
    expect(a.disposed, isTrue);
  });

  group('phase 4 contract', () {
    const third = QueueItem(id: 't3', uri: 'content://x/3.wav', title: 'Three');

    test('setQueue sends each track id with its entry', () async {
      await player.setQueue([_flac, _mp3, _flac]);
      expect(audio.queue.map((i) => i.trackId), ['t1', 't2', 't1']);
      expect(audio.queue.map((i) => i.id), ['q1:0', 'q1:1', 'q1:2']);
    });

    test('insert gives new entries ids that no other entry had', () async {
      await player.setQueue([_flac, _mp3], startIndex: 1);
      await player.removeAt(0);
      await player.insert(0, [third, _flac]);

      expect(audio.calls.skip(1), ['remove(0)', 'insert(0)']);
      expect(audio.inserted.single.map((i) => i.id), ['q1:2', 'q1:3']);
      expect(audio.inserted.single.map((i) => i.trackId), ['t3', 't1']);
      expect(player.state.queue, [third, _flac, _mp3]);
      // The current entry (_mp3) moved along.
      expect(player.state.index, 2);
      expect(player.state.current, _mp3);
    });

    test('insert into a player with no queue of its own sets one', () async {
      await player.insert(0, [_flac]);
      expect(audio.calls, ['setQueue(0, 0)']);
      expect(player.state.queue, [_flac]);
      expect(() => player.insert(5, [_mp3]), throwsRangeError);
    });

    test('removeAt and move keep the current entry in the mirror', () async {
      await player.setQueue([_flac, _mp3, third], startIndex: 1);
      await player.move(1, 2);
      expect(player.state.queue, [_flac, third, _mp3]);
      expect(player.state.index, 2);
      await player.move(0, 2);
      expect(player.state.queue, [third, _mp3, _flac]);
      expect(player.state.index, 1);
      await player.removeAt(1);
      // The current entry went: the one taking its place is current.
      expect(player.state.queue, [third, _flac]);
      expect(player.state.index, 1);
      expect(audio.calls.skip(1), ['move(1, 2)', 'move(0, 2)', 'remove(1)']);
      expect(() => player.removeAt(2), throwsRangeError);
      expect(() => player.move(0, 2), throwsRangeError);
    });

    test('a guarded edit names the entry and round the caller saw; one '
        'without a guard names none', () async {
      await player.setQueue([_flac, _mp3, third], startIndex: 1);
      await player.insert(2, [_flac], guard: const QueueGuard(1, 0));
      await player.move(3, 2, guard: const QueueGuard(1, 0));
      await player.removeRange(2, 4, guard: const QueueGuard(1, 0));
      await player.removeAt(0);
      expect(audio.guards, [
        ('q1:1', 0),
        ('q1:1', 0),
        ('q1:1', 0),
        (null, null),
      ]);
      expect(audio.calls.skip(1), [
        'insert(2)',
        'move(3, 2)',
        'removeRange(2, 4)',
        'remove(0)',
      ]);
      expect(player.state.queue, [_mp3]);
      expect(player.state.index, 0);
    });

    test('an edit the engine refuses as stale changes nothing and reads '
        'the engine\'s state in', () async {
      await player.setQueue([_flac, _mp3, third]);
      // The engine has gone on to entry 1; its event has not come.
      audio.initial = _event(queueId: 'q1', index: 1, queueLength: 3);
      audio.refuseNextEdit = true;
      final ok = await player.insert(1, [_flac], guard: const QueueGuard(0, 0));
      expect(ok, isFalse);
      expect(audio.calls.last, 'refused insert(1)');
      expect(player.state.queue, [_flac, _mp3, third]);
      expect(player.state.index, 1, reason: 'read in from the engine');
      // A guard naming no entry is refused without asking the engine.
      expect(await player.move(0, 1, guard: const QueueGuard(7, 0)), isFalse);
      expect(audio.calls.last, 'refused insert(1)');
    });

    test('a refused edit keeps the next round handed over: the wrap '
        'still takes it', () async {
      await player.setQueue([_flac, _mp3, third], startIndex: 2);
      await player.setNextRound([1, 2, 0]);
      audio.initial = _event(
        queueId: 'q1',
        itemId: 'q1:2',
        index: 2,
        queueLength: 3,
      );
      audio.refuseNextEdit = true;
      expect(
        await player.insert(1, [_flac], guard: const QueueGuard(2, 0)),
        isFalse,
      );
      audio.engineQueue = _engineQueue(
        'q1',
        [('q1:1', _mp3), ('q1:2', third), ('q1:0', _flac)],
        index: 0,
        round: 1,
      );
      audio.emit(
        _event(
          queueId: 'q1',
          itemId: 'q1:1',
          index: 0,
          round: 1,
          queueLength: 3,
        ),
      );
      expect(player.state.queue, [_mp3, third, _flac]);
    });

    test('an empty range with a guard still asks the engine; without one '
        'it does not', () async {
      await player.setQueue([_flac, _mp3], startIndex: 1);
      expect(await player.removeRange(2, 2), isTrue);
      expect(audio.calls.skip(1), isEmpty);
      expect(
        await player.removeRange(2, 2, guard: const QueueGuard(1, 0)),
        isTrue,
      );
      expect(audio.calls.skip(1), ['removeRange(2, 2)']);
      expect(audio.guards.last, ('q1:1', 0));
      expect(player.state.queue, [_flac, _mp3]);
    });

    test('removeRange keeps the current entry in the mirror', () async {
      await player.setQueue([_flac, _mp3, third, _flac], startIndex: 2);
      await player.removeRange(0, 2);
      expect(player.state.queue, [third, _flac]);
      expect(player.state.index, 0);
      await player.removeRange(0, 1);
      expect(player.state.queue, [_flac]);
      expect(player.state.index, 0, reason: 'the one taking its place');
      expect(() => player.removeRange(0, 3), throwsRangeError);
    });

    test('an event is placed by its entry id, not a stale index', () async {
      await player.setQueue([_flac, _mp3, third]);
      await player.move(0, 2);
      // Sent before the engine saw the move: entry q1:0 still at index 0.
      audio.emit(_event(queueId: 'q1', itemId: 'q1:0', queueLength: 3));
      expect(player.state.index, 2);
      expect(player.state.current, _flac);
      expect(audio.calls.where((c) => c == 'getQueue'), isEmpty);
    });

    test('an entry the mirror does not have reads the queue back', () async {
      await player.setQueue([_flac, _mp3]);
      audio.engineQueue = EngineQueue(
        queueId: 'q1',
        items: [
          EngineItem(id: 'q1:1', uri: _mp3.uri, trackId: 't2'),
          EngineItem(id: 'q1:7', uri: third.uri, trackId: 't3', title: 'Three'),
        ],
        index: 1,
        round: 0,
        repeatMode: EngineRepeatMode.off,
        gapless: true,
      );
      audio.emit(_event(queueId: 'q1', itemId: 'q1:7', index: 1));
      await pumpEventQueue();
      expect(audio.calls.last, 'getQueue');
      expect(player.state.queue, [_mp3, third]);
      expect(player.state.index, 1);
      // New entries continue past the highest id the engine has.
      await player.insert(2, [_flac]);
      expect(audio.inserted.single.single.id, 'q1:8');
    });

    test('clear empties the player, and the emptied engine is ours', () async {
      await player.setQueue([_flac]);
      audio.emit(_event(queueId: 'q1', queueLength: 1));
      await player.clear();
      expect(player.state.queue, isEmpty);
      expect(player.state.index, isNull);
      expect(player.state.playWhenReady, isFalse);
      audio.emit(_emptyEngine());
      expect(player.state.status, PlaybackStatus.idle);
      expect(audio.calls.last, 'clear');
    });

    test('repeat is sent, and read back from every event', () async {
      await player.setRepeatMode(RepeatMode.all);
      expect(audio.calls, ['setRepeatMode(all)']);
      expect(player.state.repeatMode, RepeatMode.all);
      // Changed from outside (a Bluetooth control on Android's session),
      // even while the queue is not this player's.
      audio.emit(_event(queueId: 'other', repeatMode: EngineRepeatMode.one));
      expect(player.state.repeatMode, RepeatMode.one);
    });

    test('gapless is passed through', () async {
      expect(player.state.gapless, isTrue);
      await player.setGapless(false);
      expect(audio.calls, ['setGapless(false)']);
      expect(player.state.gapless, isFalse);
    });

    test('start count and output come from the events', () async {
      await player.setQueue([_flac, _mp3]);
      audio.emit(
        _event(
          queueId: 'q1',
          startCount: 4,
          output: EngineOutput(
            route: EngineRoute.usb,
            name: 'DAC',
            sampleRate: 96000,
            bitDepth: 24,
          ),
        ),
      );
      expect(player.state.startCount, 4);
      expect(
        player.state.output,
        const AudioOutput(
          route: OutputRoute.usb,
          name: 'DAC',
          sampleRate: 96000,
          bitDepth: 24,
        ),
      );
      // A restart of the same entry (Previous after 3 s) is a new state.
      final before = player.state;
      audio.emit(_event(queueId: 'q1', startCount: 5));
      expect(player.state.index, before.index);
      expect(player.state.startCount, 5);
      expect(player.state, isNot(before));
    });

    test('every engine route maps to a domain route', () async {
      for (final route in EngineRoute.values) {
        audio.emit(_event(queueId: null, output: EngineOutput(route: route)));
        expect(player.state.output.route.name, route.name);
      }
    });

    test('setNextRound sends entry ids and checks the order', () async {
      await player.setQueue([_flac, _mp3, third]);
      expect(await player.setNextRound([2, 0, 1]), isTrue);
      expect(await player.setNextRound(null), isTrue);
      expect(audio.rounds, [
        ['q1:2', 'q1:0', 'q1:1'],
        null,
      ]);
      // Each for the wrap out of the round the player is in.
      expect(audio.roundsAfter, [0, 0]);
      expect(() => player.setNextRound([0, 1]), throwsArgumentError);
      expect(() => player.setNextRound([0, 1, 1]), throwsArgumentError);
      expect(() => player.setNextRound([0, 1, 3]), throwsArgumentError);
    });

    test('a wrap takes the next round order handed over', () async {
      await player.setQueue([_flac, _mp3, third], startIndex: 2);
      await player.setNextRound([1, 2, 0]);
      audio.engineQueue = _engineQueue(
        'q1',
        [('q1:1', _mp3), ('q1:2', third), ('q1:0', _flac)],
        index: 0,
        round: 1,
      );
      audio.emit(
        _event(
          queueId: 'q1',
          itemId: 'q1:1',
          index: 0,
          round: 1,
          queueLength: 3,
        ),
      );
      // Applied at once, from the order handed over.
      expect(player.state.queue, [_mp3, third, _flac]);
      expect(player.state.index, 0);
      expect(player.state.round, 1);
      // And read back once, as after every wrap.
      await pumpEventQueue();
      expect(audio.calls.where((c) => c == 'getQueue'), hasLength(1));
      expect(player.state.queue, [_mp3, third, _flac]);
      // Used up: the next wrap keeps the order.
      audio.engineQueue = _engineQueue(
        'q1',
        [('q1:1', _mp3), ('q1:2', third), ('q1:0', _flac)],
        index: 0,
        round: 2,
      );
      audio.emit(
        _event(
          queueId: 'q1',
          itemId: 'q1:1',
          index: 0,
          round: 2,
          queueLength: 3,
        ),
      );
      expect(player.state.queue, [_mp3, third, _flac]);
    });

    test('a wrap the mirror cannot follow reads the queue back', () async {
      await player.setQueue([_flac, _mp3], startIndex: 1);
      // The engine wrapped before the next round reached it: same order.
      await player.setNextRound([1, 0]);
      audio.engineQueue = EngineQueue(
        queueId: 'q1',
        items: [
          EngineItem(id: 'q1:0', uri: _flac.uri, trackId: 't1'),
          EngineItem(id: 'q1:1', uri: _mp3.uri, trackId: 't2'),
        ],
        index: 0,
        round: 1,
        repeatMode: EngineRepeatMode.all,
        gapless: true,
      );
      audio.emit(_event(queueId: 'q1', itemId: 'q1:0', index: 0, round: 1));
      await pumpEventQueue();
      expect(audio.calls.last, 'getQueue');
      expect(player.state.queue, [_flac, _mp3]);
      expect(player.state.index, 0);
    });

    test('a queue edit drops the next round on the Dart side too', () async {
      await player.setQueue([_flac, _mp3]);
      await player.setNextRound([1, 0]);
      await player.insert(2, [third]);
      audio.emit(
        _event(
          queueId: 'q1',
          itemId: 'q1:0',
          index: 0,
          round: 1,
          queueLength: 3,
        ),
      );
      expect(player.state.queue, [_flac, _mp3, third]);
    });

    test('adoptQueue takes over the queue the engine is playing', () async {
      // The service kept playing a queue an earlier Flutter engine set.
      final a = FakeNeupodAudio()
        ..initial = _event(
          queueId: 'old',
          itemId: 'old:4',
          index: 1,
          positionMs: 900,
          queueLength: 2,
          startCount: 3,
          repeatMode: EngineRepeatMode.all,
        )
        ..engineQueue = EngineQueue(
          queueId: 'old',
          items: [
            EngineItem(
              id: 'old:3',
              uri: _flac.uri,
              trackId: 't1',
              title: 'One',
            ),
            EngineItem(
              id: 'old:4',
              uri: _mp3.uri,
              trackId: 't2',
              title: 'Two',
              durationMs: 2000,
            ),
          ],
          index: 1,
          round: 0,
          repeatMode: EngineRepeatMode.all,
          gapless: false,
        );
      final p = makePlayer(a);
      await pumpEventQueue();
      expect(p.state.queue, isEmpty);

      expect(await p.adoptQueue(), isTrue);
      expect(p.state.queue.map((i) => i.id), ['t1', 't2']);
      expect(p.state.queue[1].duration, const Duration(seconds: 2));
      expect(p.state.index, 1);
      expect(p.state.position, const Duration(milliseconds: 900));
      expect(p.state.repeatMode, RepeatMode.all);
      expect(p.state.startCount, 3);
      expect(p.state.gapless, isFalse);
      // The earlier player's next round, unknown here, is dropped.
      expect(a.roundsAfter, [0]);
      expect(a.rounds, [null]);

      // Its events are now this player's; new entries follow its ids.
      a.emit(_event(queueId: 'old', itemId: 'old:3', index: 0, positionMs: 5));
      expect(p.state.index, 0);
      await p.insert(2, [third]);
      expect(a.inserted.single.single.id, 'old:5');
      await p.dispose();
    });

    test('adoptQueue with nothing in the engine changes nothing', () async {
      final before = player.state;
      expect(await player.adoptQueue(), isFalse);
      expect(player.state, before);
      expect(player.state.queue, isEmpty);
      expect(audio.calls, ['getQueue']);
    });

    group('read-back races', () {
      test(
        'a read-back taken before an edit is dropped and taken again',
        () async {
          await player.setQueue([_flac, _mp3, third]);
          final early = Completer<EngineQueue>();
          audio.queueReplies.add(early);
          // An entry the mirror lacks starts a read-back...
          audio.emit(
            _event(queueId: 'q1', itemId: 'q1:9', index: 0, queueLength: 3),
          );
          await pumpEventQueue();
          // ...and while it is in flight, the user removes an entry.
          await player.removeAt(2);
          expect(player.state.queue, [_flac, _mp3]);
          // The engine answers with the queue before the remove.
          early.complete(
            _engineQueue('q1', [
              ('q1:0', _flac),
              ('q1:1', _mp3),
              ('q1:2', third),
            ]),
          );
          audio.engineQueue = _engineQueue('q1', [
            ('q1:0', _flac),
            ('q1:1', _mp3),
          ]);
          await pumpEventQueue();
          // The remove stands; the read-back was taken again, after it.
          expect(audio.calls.where((c) => c == 'getQueue'), hasLength(2));
          expect(player.state.queue, [_flac, _mp3]);
          // So index edits still hit the right entries.
          await player.move(1, 0);
          expect(player.state.queue, [_mp3, _flac]);
          expect(audio.calls.last, 'move(1, 0)');
        },
      );

      test('a read-back asked for while one runs is not dropped', () async {
        await player.setQueue([_flac, _mp3]);
        final first = Completer<EngineQueue>();
        audio.queueReplies.add(first);
        audio.emit(_event(queueId: 'q1', itemId: 'q1:8', index: 0));
        await pumpEventQueue();
        // A second unknown entry while the first read-back is in flight.
        audio.emit(_event(queueId: 'q1', itemId: 'q1:9', index: 1));
        await pumpEventQueue();
        expect(audio.calls.where((c) => c == 'getQueue'), hasLength(1));
        first.complete(_engineQueue('q1', [('q1:8', third), ('q1:1', _mp3)]));
        audio.engineQueue = _engineQueue('q1', [
          ('q1:8', third),
          ('q1:9', _flac),
        ], index: 1);
        await pumpEventQueue();
        expect(audio.calls.where((c) => c == 'getQueue'), hasLength(2));
        expect(player.state.queue, [third, _flac]);
        expect(player.state.index, 1);
      });

      test(
        'an unknown entry keeps the index shown until the read-back',
        () async {
          await player.setQueue([_flac, _mp3], startIndex: 1);
          final reply = Completer<EngineQueue>();
          audio.queueReplies.add(reply);
          audio.emit(_event(queueId: 'q1', itemId: 'q1:1', index: 1));
          audio.emit(_event(queueId: 'q1', itemId: 'q1:7', index: 0));
          expect(player.state.index, 1);
          expect(player.state.current, _mp3);
          reply.complete(_engineQueue('q1', [('q1:7', third), ('q1:1', _mp3)]));
          await pumpEventQueue();
          expect(player.state.queue, [third, _mp3]);
          expect(player.state.index, 0);
        },
      );

      test(
        'the next round is the mirror\'s only once the engine took it',
        () async {
          await player.setQueue([_flac, _mp3], startIndex: 1);
          final reply = Completer<void>();
          audio.roundReply = reply;
          final taking = player.setNextRound([1, 0]);
          // The wrap comes before the engine answers: not reordered from an
          // order not yet taken; the read-back says what happened.
          audio.engineQueue = _engineQueue('q1', [
            ('q1:1', _mp3),
            ('q1:0', _flac),
          ], round: 1);
          audio.emit(_event(queueId: 'q1', itemId: 'q1:1', index: 0, round: 1));
          expect(player.state.queue, [_flac, _mp3]);
          await pumpEventQueue();
          expect(player.state.queue, [_mp3, _flac]);
          reply.complete();
          // Taken for a round that has passed: not kept for the next wrap.
          expect(await taking, isFalse);
          audio.engineQueue = _engineQueue('q1', [
            ('q1:1', _mp3),
            ('q1:0', _flac),
          ], round: 2);
          audio.emit(_event(queueId: 'q1', itemId: 'q1:1', index: 0, round: 2));
          expect(player.state.queue, [_mp3, _flac]);
        },
      );

      test(
        'a stale round is refused, and a bad one clears the next round',
        () async {
          await player.setQueue([_flac, _mp3]);
          audio.roundReply = Completer<void>()
            ..completeError(PlatformException(code: 'stale-round'));
          expect(await player.setNextRound([1, 0]), isFalse);

          expect(await player.setNextRound([1, 0]), isTrue);
          audio.roundReply = Completer<void>()
            ..completeError(PlatformException(code: 'bad-round'));
          await expectLater(
            player.setNextRound([0, 1]),
            throwsA(isA<PlatformException>()),
          );
          // The order taken before is not the mirror's any more: a wrap
          // reads the queue back instead of reordering from it.
          audio.engineQueue = _engineQueue('q1', [
            ('q1:0', _flac),
            ('q1:1', _mp3),
          ], round: 1);
          audio.emit(_event(queueId: 'q1', itemId: 'q1:0', index: 0, round: 1));
          expect(player.state.queue, [_flac, _mp3]);
        },
      );
    });

    test('an edit while the next round is in flight makes it false', () async {
      await player.setQueue([_flac, _mp3]);
      final reply = Completer<void>();
      audio.roundReply = reply;
      final taking = player.setNextRound([1, 0]);
      await player.insert(2, [const QueueItem(id: 't3', uri: 'content://x/3')]);
      reply.complete();
      expect(await taking, isFalse);
      // Not the mirror's next round: a wrap does not reorder from it.
      audio.emit(
        _event(
          queueId: 'q1',
          itemId: 'q1:0',
          index: 0,
          round: 1,
          queueLength: 3,
        ),
      );
      expect(player.state.queue.take(2), [_flac, _mp3]);
    });

    test(
      'an engine that applies the skip rule is not second-guessed',
      () async {
        await player.setQueue([_flac, _mp3]);
        audio.emit(
          _event(
            queueId: 'q1',
            status: EngineStatus.idle,
            error: 'cannot decode',
            skipsUnplayable: true,
          ),
        );
        await pumpEventQueue();
        expect(player.state.error, 'cannot decode');
        expect(audio.calls, ['setQueue(0, 0)']);
      },
    );
  });
}
