// SPDX-License-Identifier: MPL-2.0

// The queue controller (domain/playback/queue_controller.dart) against a
// fake engine: the firmware's player rules (app/runtime/player.c,
// app/runtime/resume.c) on the Player port.

import 'package:flutter_test/flutter_test.dart';
import 'package:neupod/data/playback/settings_playback_store.dart';
import 'package:neupod/domain/playback/play_queue.dart' as pq;
import 'package:neupod/domain/playback/playback_modes.dart';
import 'package:neupod/domain/playback/player_state.dart';
import 'package:neupod/domain/playback/queue_controller.dart';
import 'package:neupod/domain/playback/queue_item.dart';
import 'package:neupod/domain/playback/resume.dart';

import '../../fakes/engine_fake_player.dart';
import '../../fakes/memory_resume_store.dart';
import '../../fakes/memory_settings_store.dart';

List<QueueItem> _items(int n) => [
  for (var i = 0; i < n; i++)
    QueueItem(
      id: 't$i',
      uri: 'file:///t$i.flac',
      duration: const Duration(seconds: 200),
    ),
];

/// The entry ids of the engine's queue, in its order.
List<String> _ids(EngineFakePlayer e) => [for (final i in e.state.queue) i.id];

class _Rig {
  _Rig({
    Map<String, Object?>? settings,
    this.resolve,
    PlayerState initial = PlayerState.empty,
  }) : engine = EngineFakePlayer(initial),
       settings = MemorySettingsStore(settings) {
    controller = QueueController(
      player: engine,
      settings: SettingsPlaybackStore(this.settings),
      resume: resume,
      entropy: () => ++_tick * 7919,
      nowMs: () => now,
      resolve: resolve == null ? null : (ids) => resolve!(ids),
      sizeOf: (item) async => 100,
    );
  }

  final EngineFakePlayer engine;
  final MemorySettingsStore settings;
  final MemoryResumeStore resume = MemoryResumeStore();
  final Future<List<ResumeTrack?>> Function(List<String> ids)? resolve;
  late final QueueController controller;
  int _tick = 0;
  int now = 0;

  pq.PlayQueue get queue => controller.session.queue;

  /// Lets the controller take in what the engine did.
  Future<void> settle() => pumpEventQueue();

  /// The engine's queue matches the session's play order, slot for slot.
  void expectInStep() {
    expect(engine.state.queue, hasLength(queue.length));
    expect(engine.state.index, queue.position);
    for (var s = 0; s < queue.length; s++) {
      expect(
        engine.state.queue[s].id,
        't${queue.entryAt(s)}',
        reason: 'slot $s',
      );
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

  group('saved modes', () {
    test('a new queue takes the saved shuffle and repeat', () async {
      use(_Rig(settings: {'playback.shuffle': true, 'playback.repeat': 'all'}));
      await c.play(_items(6), 2);
      await rig.settle();
      expect(engine.state.index, 0);
      expect(engine.state.queue.first.id, 't2', reason: 'shuffled from it');
      expect(_ids(engine).toSet(), {for (var i = 0; i < 6; i++) 't$i'});
      expect(rig.queue.shuffle, pq.ShuffleMode.songs);
      expect(rig.queue.repeat, pq.RepeatMode.all);
      expect(engine.calls, contains('setRepeatMode(all)'));
      expect(engine.calls, contains('setGapless(true)'));
      expect(engine.calls, contains('play'));
      rig.expectInStep();
    });

    test('with shuffle off, the list order from the chosen song', () async {
      use(_Rig());
      await c.play(_items(4), 1);
      await rig.settle();
      expect(_ids(engine), ['t0', 't1', 't2', 't3']);
      expect(engine.state.index, 1);
      expect(engine.calls.first, 'setQueue(1, 0)');
      expect(engine.calls, isNot(contains('setNextRound')));
    });

    test('Shuffle Songs shuffles from a random start without changing the '
        'setting', () async {
      use(_Rig());
      await c.shuffleSongs(_items(20));
      await rig.settle();
      expect(rig.queue.shuffle, pq.ShuffleMode.songs);
      expect(c.modes.shuffle, isFalse);
      expect(rig.settings.values['playback.shuffle'], isNot(true));
      expect(engine.state.index, 0);
      expect(_ids(engine), isNot([for (var i = 0; i < 20; i++) 't$i']));
      rig.expectInStep();
    });

    test('repeat cycles Off, One, All, Off, saved each time', () async {
      use(_Rig());
      await c.start();
      expect(c.modes.repeat, RepeatMode.off);
      await c.cycleRepeat();
      expect(c.modes.repeat, RepeatMode.one);
      expect(rig.settings.values['playback.repeat'], 'one');
      await c.cycleRepeat();
      expect(c.modes.repeat, RepeatMode.all);
      expect(rig.settings.values['playback.repeat'], 'all');
      await c.cycleRepeat();
      expect(c.modes.repeat, RepeatMode.off);
      expect(rig.settings.values['playback.repeat'], 'off');
      expect(nextRepeat(RepeatMode.off), RepeatMode.one);
      expect(nextRepeat(RepeatMode.one), RepeatMode.all);
      expect(nextRepeat(RepeatMode.all), RepeatMode.off);
    });

    test('repeat set during play reaches the queue and the engine', () async {
      use(_Rig());
      await c.play(_items(3), 0);
      await c.setRepeat(RepeatMode.one);
      expect(rig.queue.repeat, pq.RepeatMode.one);
      expect(engine.calls.last, 'setRepeatMode(one)');
    });

    test('the saved modes are read at start; gapless defaults on', () async {
      use(
        _Rig(
          settings: {
            'playback.shuffle': true,
            'playback.repeat': 'one',
            'playback.gapless': false,
          },
        ),
      );
      await c.start();
      expect(
        c.modes,
        const PlaybackModes(
          shuffle: true,
          repeat: RepeatMode.one,
          gapless: false,
        ),
      );
      use(_Rig());
      await c.start();
      expect(c.modes.gapless, isTrue);
    });

    test('gapless is saved and given to the engine', () async {
      use(_Rig());
      await c.play(_items(2), 0);
      await c.setGapless(false);
      expect(engine.calls.last, 'setGapless(false)');
      expect(rig.settings.values['playback.gapless'], false);
    });
  });

  group('shuffle mid-queue', () {
    test('on: the song playing stays, first, at its place in the song; off: '
        'list order again around it', () async {
      use(_Rig());
      await c.play(_items(6), 3);
      engine.state = engine.state.copyWith(
        position: const Duration(seconds: 42),
      );
      await c.setShuffle(true);
      await rig.settle();
      expect(engine.calls.last, 'setQueue(0, 42000)');
      expect(engine.state.queue.first.id, 't3');
      expect(rig.settings.values['playback.shuffle'], true);
      rig.expectInStep();

      engine.state = engine.state.copyWith(
        position: const Duration(seconds: 50),
      );
      await c.setShuffle(false);
      await rig.settle();
      expect(engine.calls.last, 'setQueue(3, 50000)');
      expect(_ids(engine), ['t0', 't1', 't2', 't3', 't4', 't5']);
      expect(rig.settings.values['playback.shuffle'], false);
      rig.expectInStep();
    });

    test('a song the engine moved to stays current across a toggle', () async {
      use(_Rig());
      await c.play(_items(5), 0);
      engine.advance();
      engine.advance();
      await rig.settle();
      expect(rig.queue.position, 2);
      await c.setShuffle(true);
      await rig.settle();
      expect(engine.state.current!.id, 't2');
      rig.expectInStep();
    });
  });

  group('repeat all under shuffle: the next round', () {
    test('is handed over, never opens with the song that ended, and is the '
        'queue after the engine wraps', () async {
      use(_Rig(settings: {'playback.shuffle': true, 'playback.repeat': 'all'}));
      await c.play(_items(5), 0);
      await rig.settle();
      final first = engine.rounds.last!;
      expect(first.toSet(), {0, 1, 2, 3, 4});
      expect(first.first, isNot(4), reason: 'the song at the last slot');
      for (var i = 0; i < 4; i++) {
        engine.advance();
      }
      await rig.settle();
      expect(rig.queue.position, 4);
      final ended = engine.state.current!.id;

      final handedBefore = engine.rounds.length;
      engine.wrap();
      await rig.settle();
      expect(engine.state.round, 1);
      expect(engine.state.current!.id, isNot(ended));
      expect(rig.queue.position, 0);
      rig.expectInStep();
      expect(
        engine.rounds.length,
        greaterThan(handedBefore),
        reason: 'the round after is handed over',
      );
      expect(engine.rounds.last!.first, isNot(4));
    });

    test('a refused round is given again', () async {
      use(_Rig(settings: {'playback.shuffle': true, 'playback.repeat': 'all'}));
      engine.nextRoundAnswers.addAll([false]);
      await c.play(_items(4), 0);
      await rig.settle();
      expect(engine.rounds, hasLength(2));
      expect(engine.rounds[0], engine.rounds[1]);
      expect(engine.handed, engine.rounds[1]);
    });

    test('a refusal because the round moved on waits for the wrap', () async {
      use(_Rig(settings: {'playback.shuffle': true, 'playback.repeat': 'all'}));
      await c.play(_items(3), 0);
      await rig.settle();
      engine.advance();
      engine.advance();
      // The engine wraps in the same order before taking an order.
      engine.handed = null;
      engine.nextRoundAnswers.add(false);
      engine.wrap();
      await rig.settle();
      rig.expectInStep();
      expect(engine.handed, isNotNull, reason: 'the next round, given again');
    });

    test('Next on the last song wraps into the planned round', () async {
      use(_Rig(settings: {'playback.shuffle': true, 'playback.repeat': 'all'}));
      await c.play(_items(5), 0);
      await rig.settle();
      final planned = engine.rounds.last!;
      final round1 = _ids(engine);
      for (var i = 0; i < 4; i++) {
        await c.next();
      }
      expect(engine.state.index, 4);
      await c.next();
      await rig.settle();
      expect(_ids(engine), [for (final i in planned) round1[i]]);
      expect(engine.state.index, 0);
      rig.expectInStep();
    });

    test('the last song ending with an engine that did not wrap takes the '
        'planned round', () async {
      use(_Rig(settings: {'playback.shuffle': true, 'playback.repeat': 'all'}));
      await c.play(_items(4), 1);
      await rig.settle();
      final planned = engine.rounds.last!;
      final round1 = _ids(engine);
      for (var i = 0; i < 3; i++) {
        engine.advance();
      }
      engine.endTrack();
      await rig.settle();
      expect(_ids(engine), [for (final i in planned) round1[i]]);
      expect(engine.state.index, 0);
      expect(engine.state.playWhenReady, isTrue);
      rig.expectInStep();
    });

    test('shuffle off or repeat not all takes a handed round back', () async {
      use(_Rig(settings: {'playback.shuffle': true, 'playback.repeat': 'all'}));
      await c.play(_items(4), 0);
      await c.setRepeat(RepeatMode.off);
      expect(engine.rounds.last, isNull);
    });
  });

  group('the end of the queue', () {
    Future<void> expectNothingPlaying() async {
      await rig.settle();
      expect(engine.calls, contains('clear'));
      expect(engine.state.queue, isEmpty);
      expect(engine.state.current, isNull);
      expect(c.hasQueue, isFalse);
      expect(rig.resume.clears, greaterThan(0));
      expect(rig.resume.queue, isNull);
      expect(rig.resume.place, isNull);
    }

    test('Next on the last song with repeat off', () async {
      use(_Rig());
      await c.play(_items(3), 2);
      expect(rig.resume.queue, isNotNull);
      await c.next();
      await expectNothingPlaying();
    });

    test('Next on the last song with repeat one ends it too', () async {
      use(_Rig(settings: {'playback.repeat': 'one'}));
      await c.play(_items(2), 1);
      await c.next();
      await expectNothingPlaying();
    });

    test('the last song ending by itself with repeat off', () async {
      use(_Rig());
      await c.play(_items(2), 1);
      engine.endTrack();
      await expectNothingPlaying();
    });

    test('the engine stopping on Next from the lock screen', () async {
      use(_Rig());
      await c.play(_items(2), 1);
      await rig.settle();
      engine.stopAtEnd();
      await expectNothingPlaying();
    });

    test('repeat one: the ended song again; repeat all: the first', () async {
      use(_Rig(settings: {'playback.repeat': 'one'}));
      await c.play(_items(2), 1);
      await rig.settle();
      engine.calls.clear();
      engine.endTrack();
      await rig.settle();
      expect(engine.calls, contains('skipTo(1)'));
      expect(c.hasQueue, isTrue);

      use(_Rig(settings: {'playback.repeat': 'all'}));
      await c.play(_items(2), 1);
      await rig.settle();
      engine.calls.clear();
      engine.endTrack();
      await rig.settle();
      expect(engine.calls, contains('skipTo(0)'));
      expect(rig.queue.position, 0);
    });

    test('Next moves on, and starts the song playing from pause', () async {
      use(_Rig());
      await c.play(_items(3), 0);
      await engine.pause();
      engine.calls.clear();
      await c.next();
      expect(engine.calls, ['skipTo(1)', 'play']);
      expect(rig.queue.position, 1);
    });
  });

  group('Previous, through the session', () {
    test('at 3.9 s goes back a song; at 4.0 s restarts it', () async {
      use(_Rig());
      await c.play(_items(3), 1);
      engine.state = engine.state.copyWith(
        position: const Duration(milliseconds: 3900),
      );
      engine.calls.clear();
      await c.previous();
      expect(engine.calls.first, 'skipTo(0)');
      expect(rig.queue.position, 0);

      await c.next();
      engine.state = engine.state.copyWith(
        position: const Duration(milliseconds: 4000),
      );
      engine.calls.clear();
      await c.previous();
      expect(engine.calls.first, 'skipTo(1)');
      expect(rig.queue.position, 1);
    });

    test('on the first song it restarts, even under repeat all', () async {
      use(_Rig(settings: {'playback.repeat': 'all'}));
      await c.play(_items(3), 0);
      engine.calls.clear();
      await c.previous();
      expect(engine.calls.first, 'skipTo(0)');
    });
  });

  group('seek', () {
    test('within the track: the engine seeks', () async {
      use(_Rig());
      await c.play(_items(3), 0);
      expect(await c.seek(const Duration(seconds: 50)), isTrue);
      expect(engine.calls.last, 'seek(50000)');
    });

    test(
      'refused with no length, after an error, or while not ready',
      () async {
        use(_Rig());
        await c.play(_items(3), 0);
        engine.calls.clear();
        engine.state = engine.state.copyWith(duration: () => null);
        expect(await c.seek(const Duration(seconds: 5)), isFalse);
        engine.state = engine.state.copyWith(
          duration: () => const Duration(seconds: 200),
          error: () => "Can't play",
        );
        expect(await c.seek(const Duration(seconds: 5)), isFalse);
        engine.state = engine.state.copyWith(
          error: () => null,
          status: PlaybackStatus.loading,
        );
        expect(await c.seek(const Duration(seconds: 5)), isFalse);
        expect(engine.calls.where((s) => s.startsWith('seek')), isEmpty);
      },
    );

    test('to or past the end ends the track: the next song, or the end of '
        'the queue', () async {
      use(_Rig());
      await c.play(_items(2), 0);
      engine.calls.clear();
      expect(await c.seek(const Duration(seconds: 200)), isTrue);
      expect(engine.calls.first, 'skipTo(1)');
      expect(await c.seek(const Duration(seconds: 999)), isTrue);
      await rig.settle();
      expect(engine.state.queue, isEmpty);
      expect(rig.resume.queue, isNull);
    });

    test('past the end under repeat one restarts the song', () async {
      use(_Rig(settings: {'playback.repeat': 'one'}));
      await c.play(_items(2), 0);
      engine.calls.clear();
      await c.seek(const Duration(seconds: 200));
      expect(engine.calls.first, 'skipTo(0)');
    });
  });

  group('following the engine', () {
    test(
      'its own advances and the lock screen keys move the session',
      () async {
        use(_Rig());
        await c.play(_items(4), 0);
        engine.advance();
        await rig.settle();
        expect(rig.queue.position, 1);
        engine.advance();
        engine.advance();
        await rig.settle();
        expect(rig.queue.position, 3);
        engine.back();
        await rig.settle();
        expect(rig.queue.position, 2);
        rig.expectInStep();
      },
    );

    test('without a queue of its own the keys go to the player', () async {
      use(_Rig());
      await c.next();
      await c.previous();
      await c.seek(const Duration(seconds: 3));
      expect(engine.calls, ['skipToNext', 'skipToPrevious', 'seek(3000)']);
    });

    test('a queue someone else set is left alone', () async {
      use(_Rig());
      await c.play(_items(3), 0);
      await engine.setQueue(_items(5));
      await rig.settle();
      expect(c.hasQueue, isFalse);
      engine.calls.clear();
      await c.next();
      expect(engine.calls, ['skipToNext']);
    });
  });

  group('resume records', () {
    test('a new queue saves both parts, tied; pause is an event', () async {
      use(_Rig());
      await c.play(_items(3), 1);
      await rig.settle();
      final q = rig.resume.queue!;
      final p = rig.resume.place!;
      expect(q.trackIds, ['t0', 't1', 't2']);
      expect(p.generation, q.generation);
      expect(p.entry, 1);
      expect(p.trackId, 't1');
      expect(p.uri, 'file:///t1.flac');
      expect(p.size, 100);
      expect(p.playing, isTrue);

      engine.state = engine.state.copyWith(
        position: const Duration(seconds: 12),
      );
      await engine.pause();
      await rig.settle();
      expect(rig.resume.place!.playing, isFalse);
      expect(rig.resume.place!.position, const Duration(seconds: 12));
    });

    test('while playing, a periodic update at most every 30 s', () async {
      use(_Rig());
      await c.play(_items(3), 0);
      await rig.settle();
      final writes = rig.resume.placeWrites;
      rig.now += 1000;
      engine.state = engine.state.copyWith(
        position: const Duration(seconds: 1),
      );
      await rig.settle();
      expect(rig.resume.placeWrites, writes, reason: 'not due');
      rig.now += 30000;
      engine.state = engine.state.copyWith(
        position: const Duration(seconds: 31),
      );
      await rig.settle();
      expect(rig.resume.placeWrites, writes + 1);
      expect(rig.resume.place!.position, const Duration(seconds: 31));
    });
  });

  group('launch', () {
    ResumeQueue savedQueue({bool shuffle = false, int gen = 4}) {
      final q = pq.PlayQueue()
        ..seed(99)
        ..prepare(
          shuffle: shuffle ? pq.ShuffleMode.songs : pq.ShuffleMode.off,
          repeat: pq.RepeatMode.off,
        )
        ..buildRange(5, 2);
      return ResumeQueue(
        generation: gen,
        trackIds: [for (var i = 0; i < 5; i++) 't$i'],
        state: q.export(),
      );
    }

    ResumePlace savedPlace({int size = 100, int gen = 4}) => ResumePlace(
      generation: gen,
      entry: 2,
      trackId: 't2',
      uri: 'file:///t2.flac',
      size: size,
      position: const Duration(seconds: 61),
      playing: true,
    );

    Future<List<ResumeTrack?>> Function(List<String>) library({
      int size = 100,
      Set<String> gone = const {},
    }) =>
        (ids) async => [
          for (final id in ids)
            gone.contains(id)
                ? null
                : ResumeTrack(
                    QueueItem(
                      id: id,
                      uri: 'file:///$id.flac',
                      duration: const Duration(seconds: 200),
                    ),
                    size: size,
                  ),
        ];

    test('the same file and size: the exact place, paused', () async {
      use(_Rig(resolve: library()));
      rig.resume
        ..queue = savedQueue()
        ..place = savedPlace();
      await c.launch();
      await rig.settle();
      expect(engine.calls, contains('adoptQueue'));
      expect(engine.calls, contains('setQueue(2, 61000)'));
      expect(engine.calls, isNot(contains('play')));
      expect(engine.state.playWhenReady, isFalse);
      expect(_ids(engine), ['t0', 't1', 't2', 't3', 't4']);
      rig.expectInStep();
    });

    test('a shuffled queue comes back in its order', () async {
      use(_Rig(resolve: library()));
      final saved = savedQueue(shuffle: true);
      rig.resume
        ..queue = saved
        ..place = savedPlace();
      await c.launch();
      await rig.settle();
      final q = pq.PlayQueue()..import(saved.state);
      expect(_ids(engine), [for (var s = 0; s < 5; s++) 't${q.entryAt(s)}']);
      expect(engine.state.current!.id, 't2');
      expect(engine.calls, contains('setQueue(0, 61000)'));
    });

    test('the size changed: the same song from its start', () async {
      use(_Rig(resolve: library(size: 999)));
      rig.resume
        ..queue = savedQueue()
        ..place = savedPlace();
      await c.launch();
      expect(engine.calls, contains('setQueue(2, 0)'));
      expect(engine.state.current!.id, 't2');
    });

    test('the song gone: the song now at its place, from its start', () async {
      use(_Rig(resolve: library(gone: {'t2'})));
      rig.resume
        ..queue = savedQueue()
        ..place = savedPlace();
      await c.launch();
      expect(_ids(engine), ['t0', 't1', 't3', 't4']);
      expect(engine.state.current!.id, 't3');
      expect(engine.calls, contains('setQueue(2, 0)'));
      expect(engine.calls, isNot(contains('play')));
    });

    test('nothing left: the record is dropped', () async {
      use(_Rig(resolve: library(gone: {'t0', 't1', 't2', 't3', 't4'})));
      rig.resume
        ..queue = savedQueue()
        ..place = savedPlace();
      await c.launch();
      expect(engine.calls.where((s) => s.startsWith('setQueue')), isEmpty);
      expect(rig.resume.clears, 1);
    });

    test('a mixed pair (generations differ) is not loaded', () async {
      use(_Rig(resolve: library()));
      rig.resume
        ..queue = savedQueue(gen: 4)
        ..place = savedPlace(gen: 5);
      await c.launch();
      expect(engine.calls.where((s) => s.startsWith('setQueue')), isEmpty);
    });

    test('a queue the engine still holds is adopted, not restored', () async {
      var looked = false;
      use(
        _Rig(
          resolve: (ids) async {
            looked = true;
            return [];
          },
        ),
      );
      rig.resume
        ..queue = savedQueue()
        ..place = savedPlace();
      engine.engineQueue = PlayerState(
        status: PlaybackStatus.ready,
        playWhenReady: true,
        queue: _items(4),
        index: 1,
        startCount: 9,
      );
      await c.launch();
      await rig.settle();
      expect(looked, isFalse);
      expect(engine.calls.where((s) => s.startsWith('setQueue')), isEmpty);
      expect(engine.state.playWhenReady, isTrue, reason: 'it plays on');
      expect(c.hasQueue, isTrue);
      expect(rig.queue.position, 1);
      await c.next();
      expect(engine.calls.last, 'skipTo(2)');
    });

    test('an adopted queue that is the saved one keeps its state', () async {
      use(_Rig(resolve: library()));
      final saved = savedQueue(shuffle: true);
      final q = pq.PlayQueue()..import(saved.state);
      final order = [
        for (var s = 0; s < 5; s++)
          QueueItem(
            id: 't${q.entryAt(s)}',
            uri: 'file:///t${q.entryAt(s)}.flac',
          ),
      ];
      rig.resume
        ..queue = saved
        ..place = savedPlace();
      engine.engineQueue = PlayerState(
        status: PlaybackStatus.ready,
        queue: order,
        index: 3,
      );
      await c.launch();
      await rig.settle();
      expect(rig.queue.shuffle, pq.ShuffleMode.songs);
      expect(rig.queue.position, 3);
      expect(rig.queue.rangeKey, saved.state.rangeKey);
      rig.expectInStep();
    });
  });

  group('resume_plan', () {
    const place = ResumePlace(
      generation: 1,
      entry: 2,
      trackId: 'c',
      uri: 'file:///c',
      size: 10,
      position: Duration(seconds: 5),
      playing: false,
    );
    ResumeTrack t(String id, {int size = 10}) => ResumeTrack(
      QueueItem(id: id, uri: 'file:///$id'),
      size: size,
    );

    test('exact, changed, gone and nothing', () {
      expect(
        resumePlan(place, [t('a'), t('b'), t('c'), t('d')]),
        const ResumePlan(
          ResumePlanKind.exact,
          entry: 2,
          position: Duration(seconds: 5),
        ),
      );
      expect(
        resumePlan(place, [t('a'), null, t('c')]),
        const ResumePlan(
          ResumePlanKind.exact,
          entry: 1,
          position: Duration(seconds: 5),
        ),
        reason: 'counted among the songs left',
      );
      expect(
        resumePlan(place, [t('a'), t('b'), t('c', size: 11)]),
        const ResumePlan(ResumePlanKind.changed, entry: 2),
      );
      expect(
        resumePlan(place, [t('a'), t('b'), null, t('d')]),
        const ResumePlan(ResumePlanKind.gone, entry: 2),
      );
      expect(
        resumePlan(place, [t('a'), null, null]),
        const ResumePlan(ResumePlanKind.gone, entry: 0),
        reason: 'the last song left',
      );
      expect(
        resumePlan(place, [null, null, null]),
        const ResumePlan(ResumePlanKind.nothing),
      );
    });

    test('a saved size of 0 is not compared; another file is gone', () {
      const unknown = ResumePlace(
        generation: 1,
        entry: 0,
        trackId: 'a',
        uri: 'file:///a',
        size: 0,
        position: Duration(seconds: 1),
        playing: false,
      );
      expect(
        resumePlan(unknown, [t('a', size: 77)]).kind,
        ResumePlanKind.exact,
      );
      expect(
        resumePlan(unknown, [
          ResumeTrack(const QueueItem(id: 'a', uri: 'file:///moved')),
        ]).kind,
        ResumePlanKind.gone,
      );
    });

    test('records survive JSON, and a broken one does not load', () {
      final q = pq.PlayQueue()
        ..seed(3)
        ..prepare(shuffle: pq.ShuffleMode.songs, repeat: pq.RepeatMode.all)
        ..buildList(6, 4);
      final rq = ResumeQueue(
        generation: 2,
        trackIds: const ['a', 'b', 'c', 'd', 'e', 'f'],
        state: q.export(),
      );
      final back = ResumeQueue.fromJson(rq.toJson())!;
      final copy = pq.PlayQueue();
      expect(copy.import(back.state), isTrue);
      for (var s = 0; s < 6; s++) {
        expect(copy.entryAt(s), q.entryAt(s));
      }
      expect(copy.rngState, q.rngState);
      expect(ResumePlace.fromJson(place.toJson())!.position, place.position);
      expect(ResumeQueue.fromJson({'v': 2}), isNull);
      expect(ResumePlace.fromJson({'v': 1, 'entry': 'x'}), isNull);
      final bad = pq.PlayQueueState(
        length: 3,
        range: false,
        position: 0,
        shuffle: pq.ShuffleMode.off,
        repeat: pq.RepeatMode.off,
        rng: 1,
        order: const [0, 0, 1],
      );
      expect(pq.PlayQueue().import(bad), isFalse);
    });
  });
}
