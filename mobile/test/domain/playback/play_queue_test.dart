// SPDX-License-Identifier: MPL-2.0

// The play queue's rules in plain words. The exact behaviour is checked
// against the firmware in play_queue_vectors_test.dart; these read as the
// rules, and cover what the firmware does not have (the plain insert).

import 'package:flutter_test/flutter_test.dart';
import 'package:neupod/domain/playback/play_queue.dart';
import 'package:neupod/domain/playback/queue_session.dart';

List<int?> _slots(PlayQueue q) => [
  for (var i = 0; i < q.length; i++) q.entryAt(i),
];

void main() {
  group('shuffle', () {
    test('on: the current song is slot 0 and every song plays once', () {
      final q = PlayQueue()..seed(99);
      expect(q.buildList(40, 17), isTrue);
      q.setShuffle(ShuffleMode.songs);
      expect(q.position, 0);
      expect(q.current, 17);
      expect(_slots(q).toSet(), {for (var i = 0; i < 40; i++) i});
      expect(_slots(q), isNot([for (var i = 0; i < 40; i++) i]));
    });

    test('off: list order again, at the current song\'s place', () {
      final q = PlayQueue()..seed(99);
      q.buildList(40, 17);
      q.setShuffle(ShuffleMode.songs);
      q.next();
      final cur = q.current;
      q.setShuffle(ShuffleMode.off);
      expect(q.position, cur);
      expect(_slots(q), [for (var i = 0; i < 40; i++) i]);
    });

    test('the same seed gives the same order, another seed another', () {
      List<int?> order(int seed) {
        final q = PlayQueue()
          ..seed(seed)
          ..prepare(shuffle: ShuffleMode.songs, repeat: RepeatMode.off)
          ..buildList(30, 0);
        return _slots(q);
      }

      expect(order(7), order(7));
      expect(order(7), isNot(order(8)));
    });

    test('a range of 1.5 billion songs shuffles without an array', () {
      final q = PlayQueue()
        ..seed(555)
        ..prepare(shuffle: ShuffleMode.songs, repeat: RepeatMode.off);
      expect(q.buildRange(1500000000, 1234567890), isTrue);
      expect(q.current, 1234567890);
      final seen = {for (var i = 0; i < 1000; i++) q.entryAt(i)};
      expect(seen, hasLength(1000));
    });
  });

  group('repeat', () {
    test('one: only automatic advances repeat; Next moves on', () {
      final q = PlayQueue()..buildList(4, 1);
      q.setRepeat(RepeatMode.one);
      expect(q.peekAuto(), 1);
      expect(q.autoNext(), QueueMove.restart);
      expect(q.next(), QueueMove.moved);
      expect(q.current, 2);
    });

    test('all under shuffle: a new round never opens with the last song', () {
      for (var seed = 1; seed <= 200; seed++) {
        final q = PlayQueue()
          ..seed(seed)
          ..prepare(shuffle: ShuffleMode.songs, repeat: RepeatMode.all)
          ..buildList(5, 0);
        for (var i = 0; i < 4; i++) {
          q.next();
        }
        final last = q.current;
        final planned = q.peekAuto();
        expect(planned, isNot(last));
        expect(q.peekAuto(), planned, reason: 'the look-ahead is fixed');
        expect(q.autoNext(), QueueMove.wrapped);
        expect(q.current, planned);
        expect(q.position, 0);
      }
    });
  });

  group('Previous', () {
    QueueSession playing() => QueueSession()
      ..playList(
        6,
        4,
        shuffle: ShuffleMode.off,
        repeat: RepeatMode.off,
        entropy: 1,
      );

    test('goes back up to 3.999 s (whole seconds > 3 restart)', () {
      for (final ms in [0, 2900, 3000, 3900, 3999]) {
        final s = playing();
        final step = s.previous(Duration(milliseconds: ms)) as StartEntry;
        expect(step.reason, StartReason.previous, reason: '$ms ms');
        expect(step.entry, 3);
      }
    });

    test('restarts from 4.0 s', () {
      final s = playing();
      final step = s.previous(const Duration(seconds: 4)) as StartEntry;
      expect(step.reason, StartReason.restart);
      expect(step.entry, 4);
    });

    test('restarts on the first song, even under repeat all', () {
      final s = QueueSession()
        ..playList(
          4,
          0,
          shuffle: ShuffleMode.off,
          repeat: RepeatMode.all,
          entropy: 1,
        );
      final step = s.previous(Duration.zero) as StartEntry;
      expect(step.reason, StartReason.restart);
      expect(step.entry, 0);
    });
  });

  group('the player\'s queue decisions', () {
    test('Shuffle Songs shuffles from a random start, setting off', () {
      final s = QueueSession();
      final step = s.playRange(
        40,
        null,
        shuffle: ShuffleMode.off,
        repeat: RepeatMode.off,
        entropy: 777,
        shuffleSongs: true,
      )!;
      expect(step.reason, StartReason.shuffleAll);
      expect(s.queue.shuffle, ShuffleMode.songs);
      expect(s.queue.position, 0);
    });

    test('Next on the last song stops and empties the queue', () {
      final s = QueueSession()
        ..playList(
          2,
          1,
          shuffle: ShuffleMode.off,
          repeat: RepeatMode.off,
          entropy: 1,
        );
      expect(s.next(), isA<EndOfQueue>());
      expect(s.queue.isEmpty, isTrue);
      expect(s.next(), isNull);
    });

    test('a seek to the end is the end of the track', () {
      final s = QueueSession()
        ..playList(
          3,
          0,
          shuffle: ShuffleMode.off,
          repeat: RepeatMode.one,
          entropy: 1,
        );
      const len = Duration(minutes: 3);
      expect(s.seek(const Duration(minutes: 1), len), isNull);
      final step = s.seek(len, len) as StartEntry;
      expect(step.reason, StartReason.repeat);
      expect(step.entry, 0);
    });

    test('songs the queue reached that cannot play: one lap at most', () {
      final s = QueueSession()
        ..playList(
          4,
          0,
          shuffle: ShuffleMode.off,
          repeat: RepeatMode.all,
          entropy: 1,
        )
        ..started();
      expect(s.trackEnded(), isA<StartEntry>());
      final steps = <QueueStep>[];
      QueueStep step;
      do {
        step = s.failed();
        steps.add(step);
      } while (step is StartEntry);
      expect(steps, hasLength(5)); // four skips (a lap), then the error
      expect(steps.last, isA<StayFailed>());
    });

    test('a song the user chose that cannot play is not skipped', () {
      final s = QueueSession()
        ..playList(
          4,
          1,
          shuffle: ShuffleMode.off,
          repeat: RepeatMode.off,
          entropy: 1,
        );
      expect(s.failed(), isA<StayFailed>());
    });
  });

  group('insert (the plain operation Play Next and Add to Queue need)', () {
    test('a new entry at a list index and a slot; the current one stays', () {
      final q = PlayQueue()..buildList(4, 1);
      q.insert(entry: 2, slot: 2);
      expect(q.length, 5);
      expect(_slots(q), [0, 1, 2, 3, 4]);
      expect(q.current, 1);
      q.insert(entry: 0, slot: 0);
      expect(_slots(q), [0, 1, 2, 3, 4, 5]);
      expect(q.position, 2);
      expect(q.current, 2, reason: 'the old entry 1, renumbered');
    });

    test('under shuffle the play order keeps its permutation', () {
      final q = PlayQueue()
        ..seed(3)
        ..prepare(shuffle: ShuffleMode.songs, repeat: RepeatMode.off)
        ..buildList(6, 2);
      final before = _slots(q);
      q.insert(entry: 6, slot: 1);
      expect(_slots(q), [before.first, 6, ...before.skip(1)]);
      expect(q.next(), QueueMove.moved);
      expect(q.current, 6);
    });

    test('into an empty queue, and not into a range queue', () {
      final q = PlayQueue()..insert(entry: 0, slot: 0);
      expect(q.length, 1);
      expect(q.current, 0);
      final r = PlayQueue()..buildRange(10, 0);
      expect(() => r.insert(entry: 0, slot: 1), throwsStateError);
      expect(() => q.insert(entry: 3, slot: 0), throwsRangeError);
    });
  });
}
