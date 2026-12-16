// SPDX-License-Identifier: MPL-2.0

// The queue controller's edits (spec owner decision 22) against a fake
// engine: Play Next, Add to Queue, Move, Remove, Clear Queue and Up Next,
// with the engine kept slot for slot in step, the next round handed over
// again, and the resume record keeping the edited queue.

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:neupod/data/playback/settings_playback_store.dart';
import 'package:neupod/domain/playback/play_queue.dart' as pq;
import 'package:neupod/domain/playback/player_state.dart';
import 'package:neupod/domain/playback/queue_actions.dart';
import 'package:neupod/domain/playback/queue_controller.dart';
import 'package:neupod/domain/playback/queue_item.dart';
import 'package:neupod/domain/playback/resume.dart';

import '../../fakes/engine_fake_player.dart';
import '../../fakes/memory_resume_store.dart';
import '../../fakes/memory_settings_store.dart';

QueueItem _item(String name) => QueueItem(
  id: name,
  uri: 'file:///$name.flac',
  duration: const Duration(seconds: 200),
);

List<QueueItem> _items(int n) => [for (var i = 0; i < n; i++) _item('t$i')];

/// The files of the engine's queue, in its order: `t3` for `file:///t3.flac`.
List<String> _files(EngineFakePlayer e) => [
  for (final i in e.state.queue) i.uri.substring(8).replaceAll('.flac', ''),
];

List<String> _rows(UpNext u) => [
  for (final e in u.entries)
    '${e.track.id}${e.isCurrent ? '*' : ''}${e.added ? '+' : ''}',
];

/// Every saved song found again by its file, the same size.
Future<List<ResumeTrack?>?> _library(List<ResumeEntry> entries) async => [
  for (final e in entries)
    ResumeTrack(
      QueueItem(
        id: e.trackId,
        uri: e.uri,
        duration: const Duration(seconds: 200),
      ),
      size: 100,
    ),
];

class _Rig {
  _Rig({
    Map<String, Object?>? settings,
    ResumeResolver? resolve,
    MemoryResumeStore? resume,
  }) : engine = EngineFakePlayer(),
       resume = resume ?? MemoryResumeStore() {
    controller = QueueController(
      player: engine,
      settings: SettingsPlaybackStore(MemorySettingsStore(settings)),
      resume: this.resume,
      entropy: () => ++_tick * 7919,
      nowMs: () => 0,
      resolve: resolve,
      sizeOf: (item) async => 100,
    );
  }

  final EngineFakePlayer engine;
  final MemoryResumeStore resume;
  late final QueueController controller;
  int _tick = 0;

  pq.PlayQueue get queue => controller.session.queue;

  Future<void> settle() => pumpEventQueue();

  /// The engine holds the queue's play order, at its position, and Up Next
  /// shows the same.
  void expectInStep() {
    final up = controller.upNext;
    expect(engine.state.queue, hasLength(queue.length));
    expect(engine.state.index, queue.position);
    expect(up.length, queue.length);
    expect(up.current, queue.position);
    for (var s = 0; s < queue.length; s++) {
      expect(engine.state.queue[s], up[s].track, reason: 'slot $s');
    }
  }
}

void main() {
  late _Rig rig;
  late EngineFakePlayer engine;
  late QueueController c;

  void use(_Rig r) {
    rig = r;
    engine = r.engine;
    c = r.controller;
    addTearDown(c.dispose);
  }

  Future<void> playing(
    int n,
    int start, {
    Map<String, Object?>? settings,
  }) async {
    use(_Rig(settings: settings));
    await c.play(_items(n), start);
    await rig.settle();
    engine.calls.clear();
  }

  group('Play Next and Add to Queue', () {
    test('Play Next: the engine gets the same insert, right after the song '
        'playing, which plays on', () async {
      await playing(4, 1);
      await c.playNext([_item('a0'), _item('a1')]);
      await rig.settle();
      expect(engine.calls.first, 'insert(2, file:///a0.flac, file:///a1.flac)');
      expect(engine.calls, isNot(contains(startsWith('setQueue'))));
      expect(engine.calls, isNot(contains(startsWith('skipTo'))));
      expect(_files(engine), ['t0', 't1', 'a0', 'a1', 't2', 't3']);
      expect(_rows(c.upNext), ['t0', 't1*', 'a0+', 'a1+', 't2', 't3']);
      rig.expectInStep();
    });

    test(
      'Add to Queue: at the end, in the shuffled order under shuffle',
      () async {
        await playing(6, 2, settings: {'playback.shuffle': true});
        final before = _files(engine);
        await c.addToQueue([_item('a0')]);
        await rig.settle();
        expect(engine.calls.first, 'insert(6, file:///a0.flac)');
        expect(_files(engine), [...before, 'a0']);
        rig.expectInStep();
      },
    );

    test('nothing playing: they play the songs from the first, as Play '
        'does', () async {
      for (final next in [true, false]) {
        use(_Rig());
        final songs = [_item('a0'), _item('a1'), _item('a2')];
        await (next ? c.playNext(songs) : c.addToQueue(songs));
        await rig.settle();
        expect(engine.calls.first, 'setQueue(0, 0)');
        expect(engine.calls, contains('play'));
        expect(_rows(c.upNext), ['a0*', 'a1', 'a2'], reason: 'next: $next');
      }
    });

    test('Stop keeps the queue: Play Next after a stop adds to it', () async {
      await playing(3, 1);
      engine.stopAtEnd(StopReason.stop);
      await rig.settle();
      expect(c.hasQueue, isTrue);
      await c.playNext([_item('a0')]);
      await rig.settle();
      expect(engine.calls, contains('insert(2, file:///a0.flac)'));
      expect(_files(engine), ['t0', 't1', 'a0', 't2']);
    });

    test('no songs: nothing changes', () async {
      await playing(3, 0);
      await c.playNext(const []);
      await c.addToQueue(const []);
      await rig.settle();
      expect(engine.calls, isEmpty);
    });
  });

  group('the engine and the queue agree', () {
    test('the engine goes on by itself to the song added (the gapless '
        'join), and the queue follows without a restart', () async {
      await playing(3, 0);
      await c.playNext([_item('a0')]);
      await rig.settle();
      expect(rig.queue.peekAuto(), rig.queue.entryAt(1));
      engine.calls.clear();
      engine.advance();
      await rig.settle();
      expect(rig.queue.position, 1);
      expect(_rows(c.upNext), ['t0', 'a0*+', 't1', 't2']);
      expect(engine.calls, isNot(contains(startsWith('setQueue'))));
      expect(engine.calls, isNot(contains(startsWith('skipTo'))));
      engine.advance();
      await rig.settle();
      expect(_rows(c.upNext)[2], 't1*');
      rig.expectInStep();
    });

    test(
      'shuffled repeat all: every edit hands the next round over again, '
      'the added song at its point; the engine\'s wrap is followed',
      () async {
        await playing(
          6,
          0,
          settings: {'playback.shuffle': true, 'playback.repeat': 'all'},
        );
        final rounds = engine.rounds.length;
        await c.playNext([_item('a0')]);
        await rig.settle();
        expect(engine.rounds.length, rounds + 1);
        final handed = engine.handed!;
        expect(handed.toSet(), {for (var i = 0; i < 7; i++) i});
        expect(handed[1], 1, reason: 'a0 (index 1) is again second');
        for (var i = 0; i < 6; i++) {
          engine.advance();
          await rig.settle();
        }
        engine.wrap();
        await rig.settle();
        expect(_files(engine)[1], 'a0');
        expect(rig.queue.position, 0);
        expect(_rows(c.upNext)[1], 'a0+');
        rig.expectInStep();
      },
    );

    test('Shuffle on with songs added: the engine takes the new order, the '
        'added songs keep their place in Up Next', () async {
      await playing(8, 2);
      await c.playNext([_item('a0')]);
      await c.addToQueue([_item('a1')]);
      await rig.settle();
      final upBefore = c.upNext.upcoming.map((e) => e.track.id).toList();
      await c.setShuffle(true);
      await rig.settle();
      final up = c.upNext.upcoming.map((e) => e.track.id).toList();
      expect(up.first, 'a0', reason: 'Play Next keeps its place');
      expect(upBefore.last, 'a1');
      expect(up.last, 'a1', reason: 'Add to Queue stays last (owner)');
      expect(c.upNext[c.upNext.current!].track.id, 't2');
      rig.expectInStep();
      await c.setShuffle(false);
      await rig.settle();
      expect(_files(engine), [
        't0',
        't1',
        't2',
        'a0',
        't3',
        't4',
        't5',
        't6',
        't7',
        'a1',
      ]);
      rig.expectInStep();
    });
  });

  group('Remove', () {
    test(
      'a song after the one playing: the engine removes the same slot',
      () async {
        await playing(4, 1);
        final id = c.upNext[3].id;
        await c.remove(id);
        await rig.settle();
        expect(engine.calls.first, 'removeAt(3)');
        expect(_files(engine), ['t0', 't1', 't2']);
        rig.expectInStep();
      },
    );

    test(
      'the song playing: the engine and the queue land on the next',
      () async {
        await playing(4, 1);
        await c.remove(c.upNext[1].id);
        await rig.settle();
        expect(engine.calls.first, 'removeAt(1)');
        expect(_rows(c.upNext), ['t0', 't2*', 't3']);
        rig.expectInStep();
      },
    );

    test('the last song playing: the end of the queue, the record '
        'cleared', () async {
      await playing(3, 2);
      await c.remove(c.upNext[2].id);
      await rig.settle();
      expect(engine.calls, contains('clear'));
      expect(c.hasQueue, isFalse);
      expect(c.upNext.isEmpty, isTrue);
      expect(rig.resume.queue, isNull);
    });

    test('the last song playing under repeat all: the first song again, '
        'the engine never left ended on the song before', () async {
      await playing(3, 2, settings: {'playback.repeat': 'all'});
      await c.remove(c.upNext[2].id);
      await rig.settle();
      expect(engine.calls.first, startsWith('setQueue(0, 0)'));
      expect(engine.calls, isNot(contains(startsWith('removeAt'))));
      expect(engine.state.status, isNot(PlaybackStatus.ended));
      expect(_rows(c.upNext), ['t0*', 't1']);
      rig.expectInStep();
    });

    test('the last song playing under shuffled repeat all: a new round, '
        'the song added at its point', () async {
      await playing(
        5,
        0,
        settings: {'playback.shuffle': true, 'playback.repeat': 'all'},
      );
      await c.playNext([_item('a0')]);
      await rig.settle();
      for (var i = 0; i < 5; i++) {
        engine.advance();
        await rig.settle();
      }
      expect(c.upNext.current, 5);
      await c.remove(c.upNext[5].id);
      await rig.settle();
      expect(rig.queue.position, 0);
      expect(_files(engine), hasLength(5));
      expect(_files(engine)[1], 'a0');
      rig.expectInStep();
    });

    test(
      'an id not in the queue, or a move to where it is, changes nothing',
      () async {
        await playing(3, 0);
        await c.remove(999);
        await c.move(999);
        await c.move(c.upNext[1].id, afterEntryId: c.upNext[0].id);
        await c.move(c.upNext[0].id);
        await rig.settle();
        expect(engine.calls, isEmpty);
      },
    );
  });

  group('Move', () {
    test('the engine moves the same slots; the song is the owner\'s', () async {
      await playing(5, 1);
      await c.move(c.upNext[4].id); // to play next
      await rig.settle();
      expect(engine.calls.first, 'move(4, 2)');
      expect(_rows(c.upNext), ['t0', 't1*', 't4+', 't2', 't3']);
      await c.move(c.upNext[1].id, afterEntryId: c.upNext[4].id);
      await rig.settle();
      expect(_rows(c.upNext), ['t0', 't4+', 't2', 't3', 't1*+']);
      rig.expectInStep();
    });

    test('after a song already played: right after the song playing', () async {
      await playing(5, 2);
      await c.move(c.upNext[4].id, afterEntryId: c.upNext[0].id);
      await rig.settle();
      expect(_rows(c.upNext), ['t0', 't1', 't2*', 't4+', 't3']);
      rig.expectInStep();
    });
  });

  group('Clear Queue', () {
    test('one removal after the song playing, which plays on untouched; '
        'the queue ends after it', () async {
      await playing(5, 1);
      await c.clearAfterCurrent();
      await rig.settle();
      expect(engine.calls.take(2), ['setRepeatMode(off)', 'removeRange(2, 5)']);
      expect(engine.calls, isNot(contains(startsWith('setQueue'))));
      expect(engine.calls, isNot(contains(startsWith('skipTo'))));
      expect(_rows(c.upNext), ['t0', 't1*']);
      rig.expectInStep();
      engine.endTrack();
      await rig.settle();
      expect(c.hasQueue, isFalse);
      expect(engine.calls, contains('clear'));
    });

    test('a whole library after the song playing: still one removal, the '
        'song playing never reloaded', () async {
      await playing(5000, 10);
      engine.clockPosition = const Duration(seconds: 42);
      await c.clearAfterCurrent();
      await rig.settle();
      expect(engine.calls.where((call) => call.startsWith('remove')), [
        'removeRange(11, 5000)',
      ]);
      expect(engine.calls, isNot(contains(startsWith('setQueue'))));
      expect(_files(engine), [for (var i = 0; i <= 10; i++) 't$i']);
      rig.expectInStep();
    });

    for (final repeat in ['one', 'all']) {
      test('under repeat $repeat: the song plays to its end, then playback '
          'stops (owner); the saved repeat is kept and given back', () async {
        await playing(4, 1, settings: {'playback.repeat': repeat});
        await c.clearAfterCurrent();
        await rig.settle();
        expect(engine.calls, contains('setRepeatMode(off)'));
        expect(engine.state.repeatMode, RepeatMode.off);
        expect(c.modes.repeat.name, repeat, reason: 'the setting is kept');
        expect(rig.queue.peekAuto(), isNull);
        engine.endTrack();
        await rig.settle();
        expect(c.hasQueue, isFalse, reason: 'stopped, not repeated');
        expect(engine.calls, contains('clear'));
        expect(engine.state.repeatMode.name, repeat, reason: 'given back');
      });
    }

    test('under repeat all, on the last song: nothing to remove, but it '
        'still stops after it', () async {
      await playing(3, 2, settings: {'playback.repeat': 'all'});
      await c.clearAfterCurrent();
      await rig.settle();
      // Nothing to remove, but still asked (an empty range, guarded).
      expect(engine.calls.where((call) => call.startsWith('remove')), [
        'removeRange(3, 3)',
      ]);
      expect(engine.state.repeatMode, RepeatMode.off);
      engine.endTrack();
      await rig.settle();
      expect(c.hasQueue, isFalse);
    });

    test('songs added after a Clear Queue lift the stop: repeat applies '
        'again', () async {
      await playing(3, 1, settings: {'playback.repeat': 'all'});
      await c.clearAfterCurrent();
      await c.addToQueue([_item('a0')]);
      await rig.settle();
      expect(engine.state.repeatMode, RepeatMode.all);
      expect(rig.queue.stopsAfterCurrent, isFalse);
      expect(_rows(c.upNext), ['t0', 't1*', 'a0+']);
    });

    test('Previous off the song lifts the stop', () async {
      await playing(3, 1, settings: {'playback.repeat': 'one'});
      await c.clearAfterCurrent();
      await rig.settle();
      expect(engine.state.repeatMode, RepeatMode.off);
      await c.previous();
      await rig.settle();
      expect(rig.queue.position, 0);
      expect(engine.state.repeatMode, RepeatMode.one);
    });

    test('a Clear Queue\'s stop survives resume', () async {
      await playing(4, 1, settings: {'playback.repeat': 'all'});
      await c.clearAfterCurrent();
      await rig.settle();
      final json = rig.resume.queue!.toJson();
      expect(json['v'], 3);
      final store = MemoryResumeStore()
        ..queue = ResumeQueue.fromJson(jsonDecode(jsonEncode(json)))
        ..place = rig.resume.place;
      use(
        _Rig(
          resolve: _library,
          resume: store,
          settings: {'playback.repeat': 'all'},
        ),
      );
      await c.launch();
      await rig.settle();
      expect(rig.queue.stopsAfterCurrent, isTrue);
      expect(engine.state.repeatMode, RepeatMode.off);
    });
  });

  group('Up Next', () {
    test('ids stay with their entries through edits; a new queue gives new '
        'ones', () async {
      await playing(4, 1);
      final ids = [for (final e in c.upNext.entries) e.id];
      expect(ids.toSet(), hasLength(4));
      await c.playNext([_item('t3')]); // the same song twice: two entries
      await c.remove(ids[0]);
      await rig.settle();
      final now = c.upNext;
      expect(
        [for (final e in now.entries) e.id],
        [ids[1], now[1].id, ids[2], ids[3]],
      );
      expect(ids, isNot(contains(now[1].id)));
      expect(now.slotOf(ids[3]), 3);
      await c.play(_items(2), 0);
      await rig.settle();
      expect(
        {for (final e in c.upNext.entries) e.id}.intersection(ids.toSet()),
        isEmpty,
      );
    });

    test('every edit and song change is sent', () async {
      await playing(3, 0);
      final seen = <List<String>>[];
      final sub = c.upNextChanges.listen((u) => seen.add(_rows(u)));
      addTearDown(sub.cancel);
      await rig.settle();
      await c.addToQueue([_item('a0')]);
      await rig.settle();
      engine.advance();
      await rig.settle();
      expect(seen, [
        ['t0*', 't1', 't2'],
        ['t0*', 't1', 't2', 'a0+'],
        ['t0', 't1*', 't2', 'a0+'],
      ]);
    });
  });

  group('resume', () {
    test('an edited queue comes back as it was, the owner\'s songs marked, '
        'through the record\'s JSON (version 3)', () async {
      await playing(6, 1, settings: {'playback.shuffle': true});
      await c.playNext([_item('a0')]);
      await c.addToQueue([_item('a1')]);
      await c.move(c.upNext[5].id, afterEntryId: c.upNext[1].id);
      engine.advance();
      await rig.settle();
      await c.saveNow();
      final rows = _rows(c.upNext);
      final files = _files(engine);
      final json = rig.resume.queue!.toJson();
      expect(json['v'], 3);

      final store = MemoryResumeStore()
        ..queue = ResumeQueue.fromJson(jsonDecode(jsonEncode(json)))
        ..place = rig.resume.place;
      use(
        _Rig(
          resolve: _library,
          resume: store,
          settings: {'playback.shuffle': true},
        ),
      );
      await c.launch();
      await rig.settle();
      expect(_files(engine), files);
      expect(_rows(c.upNext), rows);
      expect(engine.state.playWhenReady, isFalse, reason: 'back paused');
      rig.expectInStep();
    });

    test('a queue with no song added is still written as version 2', () async {
      await playing(4, 0);
      await c.remove(c.upNext[3].id);
      await rig.settle();
      expect(rig.resume.queue!.toJson()['v'], 2);
    });

    test('an edited queue some of whose songs have gone: the rest in its '
        'order, the marks kept', () async {
      await playing(5, 1);
      await c.playNext([_item('a0')]);
      await rig.settle();
      final store = MemoryResumeStore()
        ..queue = rig.resume.queue
        ..place = rig.resume.place;
      Future<List<ResumeTrack?>?> withoutT3(List<ResumeEntry> entries) async {
        final all = (await _library(entries))!;
        return [
          for (final t in all)
            if (t!.item.id == 't3') null else t,
        ];
      }

      use(_Rig(resolve: withoutT3, resume: store));
      await c.launch();
      await rig.settle();
      expect(_rows(c.upNext), ['t0', 't1*', 'a0+', 't2', 't4']);
      rig.expectInStep();
    });
  });

  group('the engine moved on by itself, its state not here yet', () {
    // The fake engine advances or wraps without sending its state (an event
    // still on its way): a guarded edit is refused, the state is taken in,
    // and the edit is worked out again on the queue as it now is.
    test('Play Next lands after the song now playing, not before it', () async {
      await playing(4, 0);
      engine.advanceUnseen();
      await c.playNext([_item('a0')]);
      await rig.settle();
      expect(engine.calls, contains('refused'));
      expect(engine.calls, contains('insert(2, file:///a0.flac)'));
      expect(_rows(c.upNext), ['t0', 't1*', 'a0+', 't2', 't3']);
      rig.expectInStep();
    });

    test('Move to play next lands after the song now playing', () async {
      await playing(4, 0);
      final t3 = c.upNext[3].id;
      final t0 = c.upNext[0].id;
      engine.advanceUnseen();
      await c.move(t3, afterEntryId: t0);
      await rig.settle();
      expect(_rows(c.upNext), ['t0', 't1*', 't3+', 't2']);
      rig.expectInStep();
    });

    test('Clear Queue keeps the song now playing', () async {
      await playing(4, 0);
      engine.advanceUnseen();
      await c.clearAfterCurrent();
      await rig.settle();
      expect(engine.calls, contains('removeRange(2, 4)'));
      expect(_rows(c.upNext), ['t0', 't1*']);
      rig.expectInStep();
    });

    test('Remove takes the song the owner named, wherever it now is', () async {
      await playing(4, 0);
      final t2 = c.upNext[2].id;
      engine.advanceUnseen();
      await c.remove(t2);
      await rig.settle();
      expect(_rows(c.upNext), ['t0', 't1*', 't3']);
      rig.expectInStep();
    });

    test('a shuffled repeat-all wrap: the queue is kept (not dropped), and '
        'Play Next lands after the new round\'s first song', () async {
      await playing(
        5,
        0,
        settings: {'playback.shuffle': true, 'playback.repeat': 'all'},
      );
      for (var i = 0; i < 4; i++) {
        engine.advance();
        await rig.settle();
      }
      expect(engine.handed, isNotNull);
      engine.wrapUnseen();
      await c.playNext([_item('a0')]);
      await rig.settle();
      expect(c.hasQueue, isTrue);
      expect(engine.state.round, 1);
      expect(rig.queue.position, 0);
      expect(_rows(c.upNext)[1], 'a0+');
      rig.expectInStep();
    });
  });

  group('owner, 16 December 2026', () {
    test('removing the song playing while paused: the next song starts '
        'playing, from its start', () async {
      await playing(4, 1);
      await c.playPause();
      await rig.settle();
      expect(engine.state.playWhenReady, isFalse);
      engine.calls.clear();
      engine.clockPosition = const Duration(seconds: 77);
      await c.remove(c.upNext[1].id);
      await rig.settle();
      expect(engine.calls, contains('play'));
      expect(engine.state.playWhenReady, isTrue);
      expect(_rows(c.upNext), ['t0', 't2*', 't3']);
      expect(rig.resume.place!.trackId, 't2');
      expect(rig.resume.place!.position, Duration.zero);
    });

    test('after Stop, Play Next and Add to Queue add to the kept queue and '
        'nothing starts', () async {
      await playing(3, 1);
      engine.stopAtEnd(StopReason.stop);
      await rig.settle();
      engine.calls.clear();
      await c.playNext([_item('a0')]);
      await c.addToQueue([_item('a1')]);
      await rig.settle();
      expect(engine.calls, isNot(contains('play')));
      expect(engine.calls, isNot(contains(startsWith('setQueue'))));
      expect(_rows(c.upNext), ['t0', 't1*', 'a0+', 't2', 'a1+']);
    });
  });

  group('re-review of 7ee775b8', () {
    test('Clear, Shuffle on, then two quick lock-screen Nexts: followed (no '
        'loop), and the queue goes on', () async {
      await playing(4, 2, settings: {'playback.repeat': 'all'});
      await c.clearAfterCurrent();
      await c.setShuffle(true);
      await rig.settle();
      expect(rig.queue.stopsAfterCurrent, isFalse);
      expect(engine.state.repeatMode, RepeatMode.all, reason: 'given back');
      engine
        ..advanceUnseen()
        ..advanceUnseen()
        ..deliver();
      await rig.settle().timeout(const Duration(seconds: 5));
      expect(rig.queue.position, 2);
      rig.expectInStep();
      await c.next();
      await rig.settle();
      expect(c.hasQueue, isTrue, reason: 'Next is not the end of the queue');
    });

    test('Clear on the last song just after an unseen wrap: the stop is on '
        'the song now playing', () async {
      await playing(3, 2, settings: {'playback.repeat': 'all'});
      engine.wrapUnseen();
      await c.clearAfterCurrent();
      await rig.settle();
      expect(engine.calls, contains('refused'));
      expect(engine.state.round, 1);
      expect(rig.queue.position, 0);
      expect(rig.queue.stopsAfterCurrent, isTrue);
      expect(_rows(c.upNext), ['t0*']);
      rig.expectInStep();
    });

    test('Clear gives the engine repeat off before the removal', () async {
      await playing(4, 1, settings: {'playback.repeat': 'one'});
      await c.clearAfterCurrent();
      await rig.settle();
      final off = engine.calls.indexOf('setRepeatMode(off)');
      final removal = engine.calls.indexWhere(
        (call) => call.startsWith('removeRange'),
      );
      expect(off, isNonNegative);
      expect(off, lessThan(removal));
    });

    test('a Clear the engine refuses leaves repeat as it was', () async {
      await playing(4, 1, settings: {'playback.repeat': 'all'});
      engine.refuseEdits = true;
      await expectLater(c.clearAfterCurrent(), throwsA(isA<QueueEditGaveUp>()));
      await rig.settle();
      expect(engine.state.repeatMode, RepeatMode.all);
      expect(rig.queue.stopsAfterCurrent, isFalse);
      expect(_rows(c.upNext), ['t0', 't1*', 't2', 't3']);
    });

    test('a Clear under repeat all refused four times: the engine has '
        'repeat all back as soon as the error comes, with no later state '
        'needed', () async {
      await playing(4, 1, settings: {'playback.repeat': 'all'});
      engine.refuseEdits = true;
      Object? error;
      try {
        await c.clearAfterCurrent();
      } on Object catch (e) {
        error = e;
      }
      expect(error, isA<QueueEditGaveUp>());
      // Checked before anything else runs: no settle, no follow.
      expect(engine.calls, contains('setRepeatMode(off)'));
      expect(
        engine.calls.lastWhere((call) => call.startsWith('setRepeatMode')),
        'setRepeatMode(all)',
      );
      expect(engine.state.repeatMode, RepeatMode.all);
    });

    test('an edit the engine keeps refusing is given up with '
        'QueueEditGaveUp, nothing changed', () async {
      await playing(3, 0);
      engine.refuseEdits = true;
      await expectLater(
        c.playNext([_item('a0')]),
        throwsA(isA<QueueEditGaveUp>()),
      );
      expect(engine.calls.where((call) => call == 'refused'), hasLength(4));
      expect(_rows(c.upNext), ['t0*', 't1', 't2']);
      engine.refuseEdits = false;
      await c.playNext([_item('a0')]);
      expect(_rows(c.upNext), ['t0*', 'a0+', 't1', 't2'], reason: 'goes on');
    });
  });
}
