// SPDX-License-Identifier: MPL-2.0

// The queue controller (domain/playback/queue_controller.dart) against a
// fake engine: the firmware's player rules (app/runtime/player.c,
// app/runtime/resume.c) on the Player port.

import 'dart:async';
import 'dart:convert';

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

/// The files of the engine's queue, in its order: `t3` for `file:///t3.flac`.
List<String> _files(EngineFakePlayer e) => [
  for (final i in e.state.queue) _file(i),
];

String _file(QueueItem i) => i.uri.substring(8).replaceAll('.flac', '');

/// The entry ids of the engine's queue, in its order.
List<String> _ids(EngineFakePlayer e) => [for (final i in e.state.queue) i.id];

class _Rig {
  _Rig({
    Map<String, Object?>? settings,
    this.resolve,
    PlayerState initial = PlayerState.empty,
    Duration resumeEvery = resumePeriod,
    TrackPlaces? placesOf,
  }) : engine = EngineFakePlayer(initial),
       settings = MemorySettingsStore(settings) {
    controller = QueueController(
      player: engine,
      settings: SettingsPlaybackStore(this.settings),
      resume: resume,
      entropy: () => ++_tick * 7919,
      nowMs: () => now,
      resolve: resolve == null ? null : (entries) => resolve!(entries),
      sizeOf: (item) async => 100,
      placesOf: placesOf,
      resumeEvery: resumeEvery,
    );
  }

  final EngineFakePlayer engine;
  final MemorySettingsStore settings;
  final MemoryResumeStore resume = MemoryResumeStore();
  final ResumeResolver? resolve;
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
        engine.state.queue[s].uri,
        'file:///t${queue.entryAt(s)}.flac',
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

    test('Next on the last song from the lock screen, a headset or '
        'Bluetooth ends the queue (the engine says nextAtEnd)', () async {
      use(_Rig());
      await c.play(_items(2), 1);
      await rig.settle();
      expect(rig.resume.queue, isNotNull);
      engine.stopAtEnd();
      await expectNothingPlaying();
    });

    test('the record keeps the id the engine knows the queue by', () async {
      use(_Rig());
      await c.play(_items(2), 0);
      expect(engine.queueId, isNotNull);
      expect(rig.resume.queue!.engineQueueId, engine.queueId);
    });

    test('after a remote Next ended the queue, a new queue plays', () async {
      use(_Rig());
      await c.play(_items(2), 1);
      await rig.settle();
      engine.stopAtEnd();
      await rig.settle();
      expect(c.hasQueue, isFalse);
      engine.calls.clear();
      await c.play(_items(3), 0);
      await rig.settle();
      expect(engine.calls.first, 'setQueue(0, 0)');
      expect(engine.calls, contains('play'));
      expect(c.hasQueue, isTrue);
      expect(engine.state.stopReason, isNull);
      expect(engine.state.playWhenReady, isTrue);
      expect(rig.queue.position, 0);
      expect(rig.resume.queue, isNotNull);
      rig.expectInStep();
    });

    test('the same Next with repeat one and shuffle on ends it too', () async {
      use(_Rig(settings: {'playback.repeat': 'one', 'playback.shuffle': true}));
      await c.play(_items(3), 0);
      await rig.settle();
      // To the last slot of the shuffled order.
      await c.next();
      await c.next();
      await rig.settle();
      expect(rig.queue.position, 2);
      engine.stopAtEnd();
      await expectNothingPlaying();
    });

    test('a plain Stop on the last song (Bluetooth, a car, a watch, the '
        'notification) keeps the queue and the record', () async {
      use(_Rig());
      await c.play(_items(2), 1);
      await rig.settle();
      engine.stopAtEnd(StopReason.stop);
      await rig.settle();
      expect(engine.calls, isNot(contains('clear')));
      expect(c.hasQueue, isTrue);
      expect(rig.resume.clears, 0);
      expect(rig.resume.queue, isNotNull);
      expect(rig.resume.place!.playing, isFalse);
    });

    test('a plain Stop on an earlier song keeps the queue too', () async {
      use(_Rig());
      await c.play(_items(3), 0);
      await rig.settle();
      engine.stopAtEnd(StopReason.stop);
      await rig.settle();
      expect(engine.calls, isNot(contains('clear')));
      expect(c.hasQueue, isTrue);
      expect(rig.queue.position, 0);
      expect(rig.resume.queue, isNotNull);
    });

    test(
      'Next on the last song under repeat all, unshuffled: the first song',
      () async {
        use(_Rig(settings: {'playback.repeat': 'all'}));
        await c.play(_items(3), 2);
        await rig.settle();
        engine.calls.clear();
        await c.next();
        expect(engine.calls.first, 'skipTo(0)');
        expect(rig.queue.position, 0);
        expect(engine.calls, isNot(contains('clear')));
        expect(
          engine.calls.where((s) => s.startsWith('setNextRound')),
          isEmpty,
        );
      },
    );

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

    test('a second seek while ours is still opening is taken '
        '(g_seeking && PLAYER_OPENING)', () async {
      use(_Rig());
      await c.play(_items(3), 0);
      expect(await c.seek(const Duration(seconds: 50)), isTrue);
      engine.state = engine.state.copyWith(status: PlaybackStatus.loading);
      expect(await c.seek(const Duration(seconds: 60)), isTrue);
      expect(engine.calls.last, 'seek(60000)');
      // Once it opened, a load the controller did not ask for refuses again.
      engine.state = engine.state.copyWith(status: PlaybackStatus.ready);
      await rig.settle();
      engine.state = engine.state.copyWith(status: PlaybackStatus.loading);
      expect(await c.seek(const Duration(seconds: 70)), isFalse);
    });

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

    test(
      'while playing, the place is saved on a timer with the position '
      'the player extrapolates (the engine sends no position-only states)',
      () async {
        use(_Rig(resumeEvery: const Duration(milliseconds: 40)));
        await c.play(_items(3), 0);
        await rig.settle();
        final writes = rig.resume.placeWrites;
        final states = engine.stateChanges;
        // The engine is silent; only the extrapolated position moves.
        engine.clockPosition = const Duration(seconds: 95);
        rig.now += 40;
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(engine.stateChanges, states, reason: 'no state was sent');
        expect(rig.resume.placeWrites, greaterThan(writes));
        expect(rig.resume.place!.position, const Duration(seconds: 95));
        // Not due again until another period has passed on the clock.
        final after = rig.resume.placeWrites;
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(rig.resume.placeWrites, after);

        // Paused: the timer stops.
        await engine.pause();
        await rig.settle();
        final paused = rig.resume.placeWrites;
        rig.now += 1000;
        engine.clockPosition = const Duration(seconds: 99);
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(rig.resume.placeWrites, paused);
      },
    );

    test('a new record never reuses a generation on disk', () async {
      use(_Rig());
      rig.resume
        ..queue = ResumeQueue(
          generation: 41,
          trackIds: const ['x'],
          uris: const ['file:///x'],
          state: (pq.PlayQueue()..buildList(1, 0)).export(),
        )
        ..place = null; // a crash between clear()'s two deletes
      await c.play(_items(2), 0);
      expect(rig.resume.queue!.generation, greaterThan(41));
      expect(rig.resume.place!.generation, rig.resume.queue!.generation);
    });

    // Each new engine queue is saved, with its id, before anything else is
    // sent: a death in between never leaves the record naming the old queue
    // (the id `queueEndedWhileAway` is matched against at launch).
    void expectSavedRightAfterNewQueue(String? before) {
      final calls = engine.calls;
      final at = calls.lastIndexWhere((s) => s.startsWith('setQueue'));
      expect(at, isNot(-1));
      expect(engine.queueId, isNotNull);
      expect(engine.queueId, isNot(before));
      expect(calls[at + 1], 'resume.saveQueue(${engine.queueId})');
      expect(rig.resume.queue!.engineQueueId, engine.queueId);
    }

    test(
      'a new queue is saved with the engine\'s id before it plays',
      () async {
        use(
          _Rig(settings: {'playback.shuffle': true, 'playback.repeat': 'all'}),
        );
        rig.resume.log = engine.calls;
        await c.play(_items(3), 0);
        await rig.settle();
        expectSavedRightAfterNewQueue(null);
        final saved = engine.calls.indexOf(
          'resume.saveQueue(${engine.queueId})',
        );
        expect(engine.calls.indexOf('play'), greaterThan(saved));
        expect(engine.calls.indexOf('setNextRound'), greaterThan(saved));
      },
    );

    test('a shuffle toggle saves the engine\'s new queue id', () async {
      use(_Rig(settings: {'playback.repeat': 'all'}));
      await c.play(_items(6), 3);
      await rig.settle();
      rig.resume.log = engine.calls;
      var before = engine.queueId;
      await c.setShuffle(true);
      await rig.settle();
      expectSavedRightAfterNewQueue(before);
      expect(engine.calls, contains('setNextRound'));
      before = engine.queueId;
      await c.setShuffle(false);
      await rig.settle();
      expectSavedRightAfterNewQueue(before);
    });

    test('a wrap into a new order saves the engine\'s new queue id', () async {
      use(_Rig(settings: {'playback.shuffle': true, 'playback.repeat': 'all'}));
      await c.play(_items(5), 0);
      await rig.settle();
      for (var i = 0; i < 4; i++) {
        await c.next();
      }
      rig.resume.log = engine.calls;
      final before = engine.queueId;
      await c.next();
      await rig.settle();
      expectSavedRightAfterNewQueue(before);
      rig.expectInStep();
    });

    test('the end of the queue clears the record before the engine', () async {
      use(_Rig());
      await c.play(_items(2), 1);
      await rig.settle();
      rig.resume.log = engine.calls;
      engine.calls.clear();
      await c.next();
      await rig.settle();
      expect(engine.calls, containsAllInOrder(['resume.clear', 'clear']));
      expect(
        engine.calls.indexOf('resume.clear'),
        lessThan(engine.calls.indexOf('clear')),
      );
      expect(rig.resume.queue, isNull);
    });
  });

  group('repeat from the engine (a Bluetooth or system control)', () {
    test('becomes the saved mode and the queue\'s; the echo of our own '
        'change is ignored', () async {
      use(_Rig());
      await c.play(_items(3), 0);
      await rig.settle();
      // Past the settle time of the mode sent with the first queue.
      rig.now += QueueController.repeatSettle;
      engine.state = engine.state.copyWith(repeatMode: RepeatMode.all);
      await rig.settle();
      expect(c.modes.repeat, RepeatMode.all);
      expect(rig.queue.repeat, pq.RepeatMode.all);
      expect(rig.settings.values['playback.repeat'], 'all');

      // Our own change, then a late engine state still with the old mode.
      await c.setRepeat(RepeatMode.one);
      engine.state = engine.state.copyWith(repeatMode: RepeatMode.all);
      await rig.settle();
      expect(c.modes.repeat, RepeatMode.one, reason: 'the echo is ignored');
      // Long after, the same report is a real change.
      rig.now += 5000;
      engine.state = engine.state.copyWith(repeatMode: RepeatMode.off);
      await rig.settle();
      engine.state = engine.state.copyWith(repeatMode: RepeatMode.all);
      await rig.settle();
      expect(c.modes.repeat, RepeatMode.all);
    });

    test('an engine change inside the settle window is taken once it has '
        'passed, with no further state', () async {
      use(_Rig());
      await c.play(_items(3), 0);
      await rig.settle();
      rig.now += QueueController.repeatSettle;
      await c.setRepeat(RepeatMode.one);
      // A real change on the engine's side, inside the window.
      engine.state = engine.state.copyWith(repeatMode: RepeatMode.all);
      await rig.settle();
      expect(c.modes.repeat, RepeatMode.one);
      final states = engine.stateChanges;
      rig.now += QueueController.repeatSettle;
      await Future<void>.delayed(
        const Duration(milliseconds: QueueController.repeatSettle + 200),
      );
      expect(engine.stateChanges, states, reason: 'no new state was sent');
      expect(c.modes.repeat, RepeatMode.all);
    });

    test('quick taps Off, One, All, Off: late engine reports of the '
        'modes in between are not taken for its own changes', () async {
      use(_Rig());
      await c.play(_items(3), 0);
      await rig.settle();
      final writes = <Object?>[];
      for (var i = 0; i < 3; i++) {
        rig.now += 100;
        await c.cycleRepeat();
        writes.add(rig.settings.values['playback.repeat']);
        // The engine's report of an earlier tap arrives after this one.
        engine.state = engine.state.copyWith(
          repeatMode: RepeatMode.values[(i + 1) % 3],
        );
        await rig.settle();
      }
      expect(writes, ['one', 'all', 'off']);
      expect(c.modes.repeat, RepeatMode.off, reason: 'no flicker');
      expect(rig.settings.values['playback.repeat'], 'off');
      expect(rig.queue.repeat, pq.RepeatMode.off);
      // Once settled, a different report is the engine's own change.
      rig.now += QueueController.repeatSettle;
      engine.state = engine.state.copyWith(repeatMode: RepeatMode.one);
      await rig.settle();
      expect(c.modes.repeat, RepeatMode.one);
    });
  });

  group('launch', () {
    ResumeQueue savedQueue({
      bool shuffle = false,
      int gen = 4,
      String? engineQueueId,
    }) {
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
        uris: [for (var i = 0; i < 5; i++) 'file:///t$i.flac'],
        state: q.export(),
        engineQueueId: engineQueueId,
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

    /// The library now: songs found by file, under new ids (a rebuilt
    /// library), some [gone], some there but [unplayable] for now.
    ResumeResolver library({
      int size = 100,
      Set<String> gone = const {},
      Set<String> unplayable = const {},
      Set<String> unknown = const {},
    }) =>
        (entries) async => [
          for (final e in entries)
            gone.contains(e.trackId)
                ? null
                : unknown.contains(e.trackId)
                ? ResumeTrack.unknown(e)
                : ResumeTrack(
                    QueueItem(
                      id: 'new-${e.trackId}',
                      uri: e.uri,
                      duration: const Duration(seconds: 200),
                    ),
                    size: size,
                    playable: !unplayable.contains(e.trackId),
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
      expect(_files(engine), ['t0', 't1', 't2', 't3', 't4']);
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
      expect(_files(engine), [for (var s = 0; s < 5; s++) 't${q.entryAt(s)}']);
      expect(_file(engine.state.current!), 't2');
      expect(engine.calls, contains('setQueue(0, 61000)'));
    });

    test('the size changed: the same song from its start', () async {
      use(_Rig(resolve: library(size: 999)));
      rig.resume
        ..queue = savedQueue()
        ..place = savedPlace();
      await c.launch();
      expect(engine.calls, contains('setQueue(2, 0)'));
      expect(_file(engine.state.current!), 't2');
    });

    test('the song gone: the song now at its place, from its start', () async {
      use(_Rig(resolve: library(gone: {'t2'})));
      rig.resume
        ..queue = savedQueue()
        ..place = savedPlace();
      await c.launch();
      expect(_files(engine), ['t0', 't1', 't3', 't4']);
      expect(_file(engine.state.current!), 't3');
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

    test('a library that could not be looked in keeps the record', () async {
      use(_Rig(resolve: (entries) async => null));
      rig.resume
        ..queue = savedQueue()
        ..place = savedPlace();
      await c.launch();
      expect(engine.calls.where((s) => s.startsWith('setQueue')), isEmpty);
      expect(rig.resume.clears, 0);
      expect(rig.resume.queue, isNotNull);
    });

    test('the saved song there but unplayable for now: nothing restored, the '
        'record kept', () async {
      use(_Rig(resolve: library(unplayable: {'t2'})));
      rig.resume
        ..queue = savedQueue()
        ..place = savedPlace();
      await c.launch();
      expect(engine.calls.where((s) => s.startsWith('setQueue')), isEmpty);
      expect(rig.resume.clears, 0);
    });

    test(
      'songs there but none playable now are not gone: the record is kept',
      () async {
        use(
          _Rig(
            resolve: library(
              gone: {'t2'},
              unplayable: {'t0', 't1', 't3', 't4'},
            ),
          ),
        );
        rig.resume
          ..queue = savedQueue()
          ..place = savedPlace();
        await c.launch();
        expect(engine.calls.where((s) => s.startsWith('setQueue')), isEmpty);
        expect(rig.resume.clears, 0);
      },
    );

    test(
      'songs unplayable for now are left out of the restored queue',
      () async {
        use(_Rig(resolve: library(unplayable: {'t4'})));
        rig.resume
          ..queue = savedQueue()
          ..place = savedPlace();
        await c.launch();
        expect(_files(engine), ['t0', 't1', 't2', 't3']);
        expect(_file(engine.state.current!), 't2');
        expect(engine.calls, contains('setQueue(2, 61000)'));
      },
    );

    test('a record dropped by a lookup that a Play overtook is not the new '
        'one: the new record stays', () async {
      final looking = Completer<void>();
      use(
        _Rig(
          resolve: (entries) async {
            await looking.future;
            return [for (final _ in entries) null]; // every song gone
          },
        ),
      );
      rig.resume
        ..queue = savedQueue()
        ..place = savedPlace();
      final launched = c.launch();
      await rig.settle();
      await c.play(_items(2), 1);
      final mine = rig.resume.queue!.generation;
      looking.complete();
      await launched;
      expect(rig.resume.clears, 0);
      expect(rig.resume.queue!.generation, mine);
      expect(rig.resume.place, isNotNull);
    });

    test('a record the library could not look up at launch is restored when '
        'asked again (the first full scan done)', () async {
      var ready = false;
      final whole = library();
      use(_Rig(resolve: (entries) async => ready ? whole(entries) : null));
      rig.resume
        ..queue = savedQueue()
        ..place = savedPlace();
      await c.launch();
      expect(engine.calls.where((s) => s.startsWith('setQueue')), isEmpty);
      ready = true;
      await c.restoreSaved();
      expect(engine.calls, contains('setQueue(2, 61000)'));
      // Not over a queue that plays.
      engine.calls.clear();
      await c.restoreSaved();
      expect(engine.calls.where((s) => s.startsWith('setQueue')), isEmpty);
    });

    test('the saved song not known yet (its folder never listed in full): '
        'nothing restored, the record kept', () async {
      use(_Rig(resolve: library(unknown: {'t2'})));
      rig.resume
        ..queue = savedQueue()
        ..place = savedPlace();
      await c.launch();
      expect(engine.calls.where((s) => s.startsWith('setQueue')), isEmpty);
      expect(rig.resume.clears, 0);
    });

    test('other songs not known yet are left out, never the reason a record '
        'is dropped', () async {
      use(_Rig(resolve: library(unknown: {'t0', 't4'})));
      rig.resume
        ..queue = savedQueue()
        ..place = savedPlace();
      await c.launch();
      expect(_files(engine), ['t1', 't2', 't3']);
      expect(_file(engine.state.current!), 't2');

      use(
        _Rig(
          resolve: library(gone: {'t2'}, unknown: {'t0', 't1', 't3', 't4'}),
        ),
      );
      rig.resume
        ..queue = savedQueue()
        ..place = savedPlace();
      await c.launch();
      expect(rig.resume.clears, 0, reason: 'unknown is not gone');
    });

    test('an engine that comes back empty (Android service recreated) is '
        'not an end: the record stays and the queue comes back from it, '
        'paused', () async {
      use(_Rig(resolve: library()));
      await c.play(_items(5), 2);
      engine.state = engine.state.copyWith(
        position: const Duration(seconds: 30),
      );
      await engine.pause();
      await rig.settle();
      expect(rig.resume.place!.position, const Duration(seconds: 30));
      engine.calls.clear();

      // The fresh service: nothing queued, its counters from 0.
      engine.state = PlayerState.empty;
      await rig.settle();
      await rig.settle();
      expect(rig.resume.clears, 0);
      expect(engine.calls, contains('setQueue(2, 30000)'));
      expect(engine.calls, isNot(contains('play')));
      expect(_file(engine.state.current!), 't2');
      expect(c.hasQueue, isTrue);
    });

    test('a queue cleared on purpose by other code (start count kept) is '
        'not brought back; its record goes', () async {
      use(_Rig(resolve: library()));
      await c.play(_items(5), 2);
      await rig.settle();
      engine.calls.clear();
      await engine.clear(); // the player debug screen's Clear
      await rig.settle();
      await rig.settle();
      expect(engine.calls.where((s) => s.startsWith('setQueue')), isEmpty);
      expect(c.hasQueue, isFalse);
      expect(rig.resume.queue, isNull);
    });

    test('a restore the player refuses leaves no queue behind', () async {
      use(_Rig(resolve: library()));
      rig.resume
        ..queue = savedQueue()
        ..place = savedPlace();
      engine.failSetQueue = true;
      await c.launch(); // does not throw: logged
      expect(c.hasQueue, isFalse);
      expect(rig.resume.clears, 0);
    });

    test('never restored over a queue the player already holds', () async {
      use(
        _Rig(
          resolve: library(),
          initial: PlayerState(queue: _items(2), index: 0),
        ),
      );
      rig.resume
        ..queue = savedQueue()
        ..place = savedPlace();
      await c.restoreSaved();
      expect(engine.calls.where((s) => s.startsWith('setQueue')), isEmpty);
    });

    test('a Play pressed while the library is looked up wins', () async {
      final looking = Completer<void>();
      use(
        _Rig(
          resolve: (entries) async {
            await looking.future;
            return library()(entries);
          },
        ),
      );
      rig.resume
        ..queue = savedQueue()
        ..place = savedPlace();
      final launched = c.launch();
      await rig.settle();
      await c.play(_items(2), 1);
      looking.complete();
      await launched;
      expect(engine.state.queue, hasLength(2));
      expect(engine.calls.where((s) => s.startsWith('setQueue')), hasLength(1));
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

    test('a queue the engine ended with Next while the app was gone is '
        'ended, not adopted or restored', () async {
      use(_Rig(resolve: library()));
      rig.resume
        ..queue = savedQueue()
        ..place = savedPlace();
      engine.engineQueue = PlayerState(
        queue: _items(4),
        index: 3,
        startCount: 9,
        stopReason: StopReason.nextAtEnd,
      );
      await c.launch();
      await rig.settle();
      expect(c.hasQueue, isFalse);
      expect(engine.calls, contains('clear'));
      expect(engine.calls.where((s) => s.startsWith('setQueue')), isEmpty);
      expect(rig.resume.queue, isNull);
      expect(rig.resume.place, isNull);
    });

    test('a queue Next ended while the app was gone, the process killed '
        'since, is not restored: the record goes', () async {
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
        ..queue = savedQueue(engineQueueId: 'e1')
        ..place = savedPlace();
      engine.endedWhileAway = 'e1';
      await c.launch();
      await rig.settle();
      expect(looked, isFalse);
      expect(c.hasQueue, isFalse);
      expect(engine.calls.where((s) => s.startsWith('setQueue')), isEmpty);
      expect(engine.calls, contains('clear'));
      expect(engine.endedWhileAway, isNull, reason: 'clear forgets it');
      expect(rig.resume.queue, isNull);
      expect(rig.resume.place, isNull);
      // The scan's later call finds nothing to restore.
      await c.restoreSaved();
      expect(engine.calls.where((s) => s.startsWith('setQueue')), isEmpty);
    });

    test('a queue that ended while away: the record goes before the engine '
        'forgets the id', () async {
      use(_Rig(resolve: library()));
      rig.resume
        ..queue = savedQueue(engineQueueId: 'e1')
        ..place = savedPlace()
        ..log = engine.calls;
      engine.endedWhileAway = 'e1';
      await c.launch();
      await rig.settle();
      final cleared = engine.calls.indexOf('resume.clear');
      expect(cleared, isNot(-1));
      expect(engine.calls.indexOf('clear'), greaterThan(cleared));
      expect(rig.resume.queue, isNull);
    });

    test('an ended queue that is not the saved one: the record is restored, '
        'the stale id dropped', () async {
      use(_Rig(resolve: library()));
      rig.resume
        ..queue = savedQueue(engineQueueId: 'e2')
        ..place = savedPlace();
      engine.endedWhileAway = 'e1';
      await c.launch();
      await rig.settle();
      expect(engine.calls, contains('clear'));
      expect(engine.endedWhileAway, isNull);
      expect(c.hasQueue, isTrue, reason: 'restored');
      expect(engine.calls.where((s) => s.startsWith('setQueue')), hasLength(1));
      expect(rig.resume.queue, isNotNull);
    });

    ResumePlaces placesFor(List<QueueItem> items) => ResumePlaces(
      const [ResumeFolder('f', 'local_folder', 'Music')],
      [for (final i in items) ResumeFile(0, '${i.id}.flac')],
    );

    test('an ended queue that is not the saved one, with songs still '
        'pending: the stale id dropped, the record kept whole; restored when '
        'a scan ends, and both saves after it keep the engine\'s queue id '
        'and where the files are', () async {
      var ready = false;
      final whole = library();
      use(
        _Rig(
          resolve: (entries) async => ready ? whole(entries) : null,
          placesOf: (items) async => placesFor(items),
        ),
      );
      rig.resume
        ..queue = savedQueue(engineQueueId: 'e2')
        ..place = savedPlace();
      engine.endedWhileAway = 'e1';
      await c.launch();
      await rig.settle();
      expect(engine.calls, contains('clear'));
      expect(c.hasQueue, isFalse);
      expect(rig.resume.clears, 0);
      expect(rig.resume.queue!.engineQueueId, 'e2', reason: 'kept whole');

      ready = true; // a scan ended
      await c.restoreSaved();
      expect(engine.calls.where((s) => s.startsWith('setQueue')), [
        'setQueue(2, 61000)',
      ]);
      final first = rig.resume.queue!;
      expect(first.engineQueueId, engine.queueId);
      expect(first.engineQueueId, isNotNull);
      for (var i = 0; i < 20 && rig.resume.queue!.places == null; i++) {
        await rig.settle();
      }
      final second = rig.resume.queue!;
      expect(second.places, isNotNull, reason: 'the second save');
      expect(second.engineQueueId, engine.queueId, reason: 'kept by it');
      expect(second.generation, first.generation);
    });

    test('the saved queue ended while away, with songs still pending: the '
        'record goes at launch, and a scan ending later brings nothing '
        'back', () async {
      use(
        _Rig(
          resolve: (entries) async => null, // pending
          placesOf: (items) async => placesFor(items),
        ),
      );
      rig.resume
        ..queue = savedQueue(engineQueueId: 'e1')
        ..place = savedPlace();
      engine.endedWhileAway = 'e1';
      await c.launch();
      expect(rig.resume.queue, isNull);
      await c.restoreSaved(); // a scan ended
      expect(engine.calls.where((s) => s.startsWith('setQueue')), isEmpty);
      expect(rig.resume.queue, isNull);
    });

    test(
      'a record cleared while the library was looked in is not restored',
      () async {
        final lookedUp = Completer<void>();
        final answer = Completer<List<ResumeTrack?>?>();
        use(
          _Rig(
            resolve: (ids) {
              lookedUp.complete();
              return answer.future;
            },
          ),
        );
        rig.resume
          ..queue = savedQueue()
          ..place = savedPlace();
        final restoring = c.restoreSaved();
        await lookedUp.future;
        await rig.resume.clear(); // as launch's ended-queue branch does
        answer.complete(await library()(savedQueue().entries));
        await restoring;
        expect(engine.calls.where((s) => s.startsWith('setQueue')), isEmpty);
        expect(c.hasQueue, isFalse);
      },
    );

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

    test('a file found again under a new folder identity is the saved song '
        '(by the URI it was found for), at its place and position', () {
      // The whole queue now under new URIs, each found for its saved one.
      ResumeTrack moved(String id, {int size = 10}) => ResumeTrack(
        QueueItem(id: 'n$id', uri: 'file:///new/$id'),
        size: size,
        savedAs: 'file:///$id',
      );
      expect(
        resumePlan(place, [moved('a'), moved('b'), moved('c')]),
        const ResumePlan(
          ResumePlanKind.exact,
          entry: 2,
          position: Duration(seconds: 5),
        ),
      );
      expect(
        resumePlan(place, [moved('a'), moved('b'), moved('c', size: 3)]),
        const ResumePlan(ResumePlanKind.changed, entry: 2),
      );
      // Found for another saved file: not the saved song.
      expect(
        resumePlan(place, [
          moved('a'),
          moved('b'),
          ResumeTrack(
            const QueueItem(id: 'x', uri: 'file:///c'),
            savedAs: 'file:///z',
          ),
        ]).kind,
        ResumePlanKind.gone,
      );
    });

    test('where the files were survives JSON, its folders once; a record '
        'without it, or with a broken one, still loads and finds songs by '
        'URI', () {
      final places = ResumePlaces(
        const [
          ResumeFolder('bookmark-1', 'local_folder', 'Music'),
          ResumeFolder('documents', 'local_folder', 'neuPod'),
          ResumeFolder('dead', 'local_folder', 'Music', gone: true),
        ],
        const [ResumeFile(0, 'A/1.flac', 1234), null, ResumeFile(1, 'x.mp3')],
      );
      final rq = ResumeQueue(
        generation: 2,
        trackIds: const ['a', 'b', 'c'],
        uris: const ['u1', 'u2', 'u3'],
        state: (pq.PlayQueue()..buildList(3, 0)).export(),
        places: places,
      );
      final json = rq.toJson();
      expect(json['v'], 2, reason: 'additive: an older build reads it');
      expect(json['folders'], [
        ['bookmark-1', 'local_folder', 'Music'],
        ['documents', 'local_folder', 'neuPod'],
        ['dead', 'local_folder', 'Music', true],
      ]);
      expect(json['files'], [
        [0, 'A/1.flac', 1234],
        null,
        [1, 'x.mp3', 0],
      ]);
      final back = ResumeQueue.fromJson(jsonDecode(jsonEncode(json)))!;
      expect(back.places!.folders, places.folders);
      expect(back.places!.files, places.files);
      final first = back.entries.first.where!;
      expect(first.folder, places.folders[0]);
      expect(first.path, 'A/1.flac');
      expect(first.size, 1234);
      expect(first.then, places.folders);
      expect(back.entries[1].where, isNull);

      final none = ResumeQueue.fromJson(
        Map.of(json)
          ..remove('files')
          ..remove('folders'),
      )!;
      expect(none.places, isNull);
      expect(none.entries.first.where, isNull);
      expect(none.uris, ['u1', 'u2', 'u3']);

      for (final broken in <Map<String, Object?>>[
        {
          'files': [null],
        }, // wrong length
        {
          'files': [
            [5, 'a', 1],
            null,
            null,
          ],
        }, // no such folder
        {
          'folders': [
            ['x', 'local_folder'],
          ],
        },
        {'folders': 'x'},
        {
          'folders': [
            ['x', 'local_folder', 'Music', 'yes'],
          ],
        },
      ]) {
        final r = ResumeQueue.fromJson(Map.of(json)..addAll(broken));
        expect(r, isNotNull, reason: '$broken');
        expect(r!.places, isNull, reason: '$broken');
      }
    });

    test('a twin of the same kind and name when saved is told', () {
      const music = ResumeFolder('t1', 'local_folder', 'Music');
      const sd = ResumeFolder('t2', 'local_folder', 'Music');
      const shared = ResumeFolder('mediastore:audio', 'media_store', 'Music');
      expect(const ResumeWhere(music, 'a', 0, [music, sd]).hadTwin, isTrue);
      expect(
        const ResumeWhere(music, 'a', 0, [music, shared]).hadTwin,
        isFalse,
        reason: 'another kind is not a twin',
      );
      expect(const ResumeWhere(music, 'a', 0, [music]).hadTwin, isFalse);
      const dead = ResumeFolder('t0', 'local_folder', 'Music', gone: true);
      expect(
        const ResumeWhere(music, 'a', 0, [dead, music]).hadTwin,
        isFalse,
        reason: 'a folder already gone when saved is no twin',
      );
    });

    test('a saved queue is stored at once, then again with where its files '
        'are, looked up once per queue and again for a new one', () async {
      final asked = <List<String>>[];
      final looking = <Completer<void>>[];
      final rig = _Rig();
      final c2 = QueueController(
        player: rig.engine,
        settings: SettingsPlaybackStore(rig.settings),
        resume: rig.resume,
        entropy: () => 1,
        nowMs: () => 0,
        placesOf: (items) async {
          asked.add([for (final i in items) i.id]);
          final wait = Completer<void>();
          looking.add(wait);
          await wait.future;
          return ResumePlaces(
            const [ResumeFolder('f', 'local_folder', 'Music')],
            [
              for (final i in items)
                i.id == 't1' ? null : ResumeFile(0, '${i.id}.flac'),
            ],
          );
        },
      );
      addTearDown(c2.dispose);
      await c2.play(_items(3), 0);
      await pumpEventQueue();
      // Stored, and the place too, while the library is still looked in.
      expect(rig.resume.queue, isNotNull);
      expect(rig.resume.queue!.places, isNull);
      expect(rig.resume.place, isNotNull);
      await c2.playPause();
      await pumpEventQueue();
      expect(rig.resume.place!.playing, isFalse, reason: 'not held up');

      looking.single.complete();
      await pumpEventQueue();
      expect(
        [for (final f in rig.resume.queue!.places!.files) f?.path],
        ['t0.flac', null, 't2.flac'],
      );
      await c2.setShuffle(true);
      await pumpEventQueue();
      expect(rig.resume.queue!.places, isNotNull);
      expect(asked, hasLength(1), reason: 'the same queue: not asked again');

      // A new queue asks again; nothing is kept from the old one.
      await c2.play(_items(2), 0);
      await pumpEventQueue();
      expect(asked, hasLength(2));
      expect(rig.resume.queue!.places, isNull);
      looking.last.complete();
      await pumpEventQueue();
      expect(rig.resume.queue!.places!.files, hasLength(2));
    });

    test('records survive JSON, and a broken one does not load', () {
      final q = pq.PlayQueue()
        ..seed(3)
        ..prepare(shuffle: pq.ShuffleMode.songs, repeat: pq.RepeatMode.all)
        ..buildList(6, 4);
      final rq = ResumeQueue(
        generation: 2,
        trackIds: const ['a', 'b', 'c', 'd', 'e', 'f'],
        uris: const ['u1', 'u2', 'u3', 'u4', 'u5', 'u6'],
        state: q.export(),
      );
      final back = ResumeQueue.fromJson(rq.toJson())!;
      final copy = pq.PlayQueue();
      expect(copy.import(back.state), isTrue);
      for (var s = 0; s < 6; s++) {
        expect(copy.entryAt(s), q.entryAt(s));
      }
      expect(copy.rngState, q.rngState);
      expect(back.engineQueueId, isNull);
      final withId = ResumeQueue(
        generation: 2,
        trackIds: rq.trackIds,
        uris: rq.uris,
        state: rq.state,
        engineQueueId: 'q9',
      );
      expect(ResumeQueue.fromJson(withId.toJson())!.engineQueueId, 'q9');
      // A queue id that does not read is left out, as any optional part:
      // the record still loads, taken for none the engine remembers.
      final badId = ResumeQueue.fromJson(
        withId.toJson()..['engineQueueId'] = 3,
      );
      expect(badId, isNotNull);
      expect(badId!.engineQueueId, isNull);
      expect(badId.uris, withId.uris);
      expect(ResumePlace.fromJson(place.toJson())!.position, place.position);
      expect(ResumeQueue.fromJson({'v': 3}), isNull);
      // A version 1 record (ids, no files) is no record.
      final v1 = rq.toJson()
        ..['v'] = 1
        ..remove('uris');
      expect(ResumeQueue.fromJson(v1), isNull);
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
