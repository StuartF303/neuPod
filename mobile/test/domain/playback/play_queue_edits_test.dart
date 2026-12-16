// SPDX-License-Identifier: MPL-2.0

// The play queue's edits (spec owner decision 22; not in the firmware):
// Play Next, Add to Queue, Move, Remove and Clear Queue, and what shuffle,
// repeat and the gapless look-ahead do with the songs the owner added.

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:neupod/domain/playback/play_queue.dart';

List<int> _order(PlayQueue q) => [
  for (var s = 0; s < q.length; s++) q.entryAt(s)!,
];

/// The entries after the current slot, in play order.
List<int> _upNext(PlayQueue q) => _order(q).sublist(q.position + 1);

List<int> _added(PlayQueue q) => [
  for (var e = 0; e < q.length; e++)
    if (q.isAdded(e)) e,
];

PlayQueue _list(
  int n,
  int start, {
  bool shuffle = false,
  RepeatMode repeat = RepeatMode.off,
  int seed = 7,
}) {
  final q = PlayQueue()
    ..seed(seed)
    ..prepare(
      shuffle: shuffle ? ShuffleMode.songs : ShuffleMode.off,
      repeat: repeat,
    );
  expect(q.buildList(n, start), isTrue);
  return q;
}

void main() {
  group('Play Next and Add to Queue', () {
    test('Play Next goes right after the song playing, Add to Queue at the '
        'end; the song playing stays current', () {
      final q = _list(5, 1);
      expect(q.insertAt(q.position + 1, 2), 5);
      expect(_order(q), [0, 1, 5, 6, 2, 3, 4]);
      expect(q.current, 1);
      expect(q.insertAt(q.length, 1), 7);
      expect(_order(q), [0, 1, 5, 6, 2, 3, 4, 7]);
      expect(_added(q), [5, 6, 7]);
      expect(q.hasAdded, isTrue);
    });

    test('under shuffle: right after the song playing in the shuffled '
        'order, and at the end of the shuffled order', () {
      final q = _list(12, 4, shuffle: true)..next();
      final before = _order(q);
      q.insertAt(q.position + 1, 1);
      expect(_order(q), [...before]..insert(2, 12));
      q.insertAt(q.length, 2);
      expect(
        _order(q),
        [...before]
          ..insertAll(2, [12])
          ..addAll([13, 14]),
      );
      expect(q.position, 1);
    });

    test('the songs given keep their order; Play Next on the last song is '
        'the end', () {
      final q = _list(3, 2);
      q.insertAt(q.position + 1, 3);
      expect(_upNext(q), [3, 4, 5]);
    });

    test('an edit before the song playing moves it down', () {
      final q = _list(4, 2);
      q.insertAt(0, 2);
      expect(q.position, 4);
      expect(q.current, 2);
    });

    test('a range queue becomes a list queue in the same play order', () {
      for (final shuffle in [false, true]) {
        final q = PlayQueue()
          ..seed(99)
          ..prepare(
            shuffle: shuffle ? ShuffleMode.songs : ShuffleMode.off,
            repeat: RepeatMode.off,
          );
        expect(q.buildRange(40, 10), isTrue);
        q.next();
        final before = _order(q);
        final pos = q.position;
        expect(q.isRange, isTrue);
        q.insertAt(pos + 1, 1);
        expect(q.isRange, isFalse, reason: 'shuffle $shuffle');
        expect(_order(q), [...before]..insert(pos + 1, 40));
        expect(q.position, pos);
      }
    });

    test('an empty queue, no songs or a slot outside take no edit', () {
      final q = PlayQueue();
      expect(q.insertAt(0, 1), isNull);
      expect(q.removeAt(0), isNull);
      expect(q.moveSlot(0, 0), isFalse);
      expect(q.clearAfterCurrent(), isEmpty);
      expect(q.isEmpty, isTrue);
      final r = _list(3, 0);
      expect(r.insertAt(1, 0), isNull);
      expect(r.insertAt(4, 1), isNull);
      expect(r.insertAt(-1, 1), isNull);
      expect(_order(r), [0, 1, 2]);
      expect(r.hasAdded, isFalse);
    });
  });

  group('shuffle never moves the songs the owner added', () {
    test('Shuffle on: they keep their place in Up Next, the list is '
        'reshuffled around them from the song playing', () {
      final q = _list(10, 3);
      q.insertAt(4, 2); // Play Next: 10, 11
      q.insertAt(q.length, 1); // Add to Queue: 12
      final upBefore = _upNext(q);
      expect(upBefore, [10, 11, 4, 5, 6, 7, 8, 9, 12]);
      q.setShuffle(ShuffleMode.songs);
      expect(q.current, 3);
      expect(q.position, 0, reason: 'the song playing opens the order');
      final up = _upNext(q);
      expect(up, hasLength(12));
      expect(up.sublist(0, 2), [10, 11]);
      // 12 had six list songs between it and the song playing: so it has.
      expect(up[8], 12);
      expect(
        [
          for (final e in up)
            if (!q.isAdded(e)) e,
        ]..sort(),
        [0, 1, 2, 4, 5, 6, 7, 8, 9],
      );
      expect(_added(q), [10, 11, 12]);
    });

    test('Shuffle off: the list order comes back around them', () {
      final q = _list(8, 0, shuffle: true)
        ..next()
        ..next();
      q.insertAt(q.position + 1, 1); // 8
      // 9: placed (as a Play Next or a move is), five list songs after the
      // song playing; an Add to Queue song would stay last instead.
      q.insertAt(q.length, 1);
      final c = q.current!;
      q.setShuffle(ShuffleMode.off);
      expect(q.current, c);
      final order = _order(q);
      final list = [
        for (final e in order)
          if (!q.isAdded(e)) e,
      ];
      expect(list, [0, 1, 2, 3, 4, 5, 6, 7], reason: 'list order again');
      expect(q.position, c, reason: 'nothing added before it');
      final up = _upNext(q);
      expect(up.first, 8, reason: 'Play Next still plays next');
      // Five list songs before 9, or as many as there are after the song.
      final listAfter = 7 - c;
      expect(up.indexOf(9), 1 + (listAfter < 5 ? listAfter : 5));
    });

    test('with an added song playing: the list song before it is the '
        'reference, the song playing stays', () {
      final q = _list(6, 1);
      q.insertAt(2, 1); // 6
      q.next();
      expect(q.current, 6);
      q.setShuffle(ShuffleMode.songs);
      final order = _order(q);
      expect(order.take(2), [1, 6]);
      expect(q.position, 1);
      expect(order.skip(2).toList()..sort(), [0, 2, 3, 4, 5]);
      q.setShuffle(ShuffleMode.off);
      expect(_order(q), [0, 1, 6, 2, 3, 4, 5]);
      expect(q.position, 2);
      expect(q.current, 6);
    });

    test('a moved song is the owner\'s: shuffle leaves it where it was', () {
      final q = _list(8, 0);
      expect(q.moveSlot(6, 1), isTrue); // entry 6 plays next
      expect(_added(q), [6]);
      q.setShuffle(ShuffleMode.songs);
      expect(_upNext(q).first, 6);
      q.setShuffle(ShuffleMode.off);
      expect(_order(q), [0, 6, 1, 2, 3, 4, 5, 7]);
    });

    test('every list song removed: shuffle changes nothing', () {
      final q = _list(2, 0);
      q.insertAt(1, 2); // [0, 2, 3, 1]
      q.removeAt(3);
      q.next();
      q.removeAt(0); // only added songs are left
      final before = _order(q);
      q.setShuffle(ShuffleMode.songs);
      expect(_order(q), before);
      q.setShuffle(ShuffleMode.off);
      expect(_order(q), before);
    });
  });

  group('repeat', () {
    test('repeat all without shuffle: the next round in the same order, '
        'the added songs where they were', () {
      final q = _list(4, 0, repeat: RepeatMode.all);
      q.insertAt(1, 1);
      final before = _order(q);
      while (q.hasNext) {
        q.next();
      }
      expect(q.peekAuto(), 0);
      expect(q.next(), QueueMove.wrapped);
      expect(q.position, 0);
      expect(_order(q), before);
    });

    test('repeat all with shuffle: the list reshuffled, every added song '
        'at the same point of the round; the look-ahead is the opener and '
        'never the song that just ended', () {
      for (var seed = 1; seed <= 20; seed++) {
        final q = _list(
          8,
          0,
          shuffle: true,
          repeat: RepeatMode.all,
          seed: seed,
        );
        q.insertAt(3, 1); // 8, after two list songs
        final slot8 = _order(q).indexOf(8);
        while (q.hasNext) {
          q.next();
        }
        final ended = q.current!;
        final opener = q.peekAuto();
        expect(q.peekAuto(), opener, reason: 'the look-ahead is fixed');
        expect(q.next(), QueueMove.wrapped);
        expect(q.position, 0);
        expect(q.current, opener);
        expect(opener, isNot(ended));
        expect(_order(q).indexOf(8), slot8, reason: 'seed $seed');
        expect(_order(q).toSet(), {for (var e = 0; e < 9; e++) e});
      }
    });

    test('an added song before every list song opens each round', () {
      final q = _list(5, 2, shuffle: true, repeat: RepeatMode.all);
      expect(q.moveSlot(4, 0), isTrue);
      final first = q.entryAt(0)!;
      while (q.hasNext) {
        q.next();
      }
      expect(q.peekAuto(), first);
      expect(q.next(), QueueMove.wrapped);
      expect(q.current, first);
      expect(q.isAdded(first), isTrue);
    });

    test('repeat one: the song playing repeats by itself; Next goes to the '
        'song added to play next', () {
      final q = _list(3, 0, repeat: RepeatMode.one);
      q.insertAt(1, 1);
      expect(q.peekAuto(), 0);
      expect(q.autoNext(), QueueMove.restart);
      expect(q.current, 0);
      expect(q.next(), QueueMove.moved);
      expect(q.current, 3);
    });

    test('the gapless look-ahead and the engine\'s move land on the added '
        'song, and on the opener of the next round', () {
      final q = _list(6, 0, shuffle: true, repeat: RepeatMode.all);
      q.insertAt(1, 1); // 6
      expect(q.peekAuto(), 6);
      expect(q.commit(6), QueueMove.moved);
      expect(q.current, 6);
      expect(q.position, 1);
      while (q.hasNext) {
        q.next();
      }
      final opener = q.peekAuto()!;
      expect(q.commit(opener), QueueMove.wrapped);
      expect(q.position, 0);
      expect(q.current, opener);
      expect(_order(q).indexOf(6), 1, reason: 'still after one list song');
    });
  });

  group('remove', () {
    test('a song before or after the one playing: it stays current, the '
        'entries after are renumbered, the marks kept', () {
      final q = _list(5, 2);
      q.insertAt(3, 1); // [0, 1, 2, 5, 3, 4]
      expect(q.removeAt(0), isNull);
      expect(_order(q), [0, 1, 4, 2, 3]);
      expect(q.current, 1);
      expect(_added(q), [4]);
      expect(q.removeAt(3), isNull);
      expect(_order(q), [0, 1, 3, 2]);
      expect(_added(q), [3]);
      expect(q.position, 1);
    });

    test('the song playing, with songs after it: the next takes its '
        'place', () {
      final q = _list(4, 1);
      expect(q.removeAt(1), QueueMove.moved);
      expect(_order(q), [0, 1, 2]);
      expect(q.position, 1);
      expect(q.current, 1, reason: 'entry 2 renumbered');
    });

    test('the last song playing without repeat all: the end', () {
      for (final repeat in [RepeatMode.off, RepeatMode.one]) {
        final q = _list(3, 2, repeat: repeat);
        expect(q.removeAt(2), QueueMove.end);
        expect(q.length, 2);
      }
    });

    test('the last song playing under repeat all: a new round from its '
        'start', () {
      final plain = _list(4, 3, repeat: RepeatMode.all);
      expect(plain.removeAt(3), QueueMove.wrapped);
      expect(_order(plain), [0, 1, 2]);
      expect(plain.position, 0);

      final shuffled = _list(6, 0, shuffle: true, repeat: RepeatMode.all);
      shuffled.insertAt(2, 1); // 6, after one list song
      while (shuffled.hasNext) {
        shuffled.next();
      }
      expect(shuffled.removeAt(shuffled.position), QueueMove.wrapped);
      expect(shuffled.position, 0);
      expect(shuffled.length, 6);
      expect(
        _order(shuffled).indexOf(5),
        2,
        reason: 'the added song (6, now 5) keeps its point in the round',
      );
      expect(_added(shuffled), [5]);
    });

    test('the only song: the end, nothing left', () {
      final q = _list(1, 0, repeat: RepeatMode.all);
      expect(q.removeAt(0), QueueMove.end);
      expect(q.isEmpty, isTrue);
    });

    test('with no song added the queue stays the firmware\'s: without '
        'shuffle, the slot is the entry', () {
      final q = _list(5, 0);
      q.removeAt(2);
      expect(q.hasAdded, isFalse);
      expect(_order(q), [0, 1, 2, 3]);
      q
        ..setShuffle(ShuffleMode.songs)
        ..setShuffle(ShuffleMode.off);
      expect(_order(q), [0, 1, 2, 3]);
      expect(q.current, 0);
    });
  });

  group('move', () {
    test('the song playing moves with it; others shift past it', () {
      final q = _list(5, 2);
      expect(q.moveSlot(2, 4), isTrue);
      expect(_order(q), [0, 1, 3, 4, 2]);
      expect(q.position, 4);
      expect(q.moveSlot(0, 4), isTrue);
      expect(_order(q), [1, 3, 4, 2, 0]);
      expect(q.position, 3);
      expect(q.moveSlot(4, 0), isTrue);
      expect(q.position, 4);
      expect(_added(q), [0, 2]);
      expect(q.moveSlot(1, 1), isTrue);
      expect(q.moveSlot(0, 5), isFalse);
    });
  });

  group('Clear Queue', () {
    test('keeps the songs played and the one playing; then the queue ends '
        'after it', () {
      final q = _list(6, 2, shuffle: true);
      q.insertAt(q.position + 1, 1);
      final kept = _order(q).take(q.position + 1).toList();
      final gone = _order(q).skip(q.position + 1).toList()..sort();
      expect(q.clearAfterCurrent(), gone);
      expect(q.length, kept.length);
      expect(q.hasNext, isFalse);
      expect(q.peekAuto(), isNull);
      expect(q.autoNext(), QueueMove.end);
    });

    test('nothing after the song playing: nothing changes', () {
      final q = _list(3, 2);
      expect(q.clearAfterCurrent(), isEmpty);
      expect(_order(q), [0, 1, 2]);
    });
  });

  group('kept for resume', () {
    test('the marks survive export, import and JSON; at() keeps them', () {
      final q = _list(6, 1, shuffle: true, repeat: RepeatMode.all);
      q.insertAt(2, 2);
      q.moveSlot(5, 0);
      final s = q.export();
      expect(s.added, _added(q));
      expect(s.at(3).added, s.added);
      final back = PlayQueueState.fromJson(jsonDecode(jsonEncode(s.toJson())))!;
      final r = PlayQueue();
      expect(r.import(back), isTrue);
      expect(_order(r), _order(q));
      expect(_added(r), _added(q));
      expect(r.position, q.position);
    });

    test('a state saved before the marks reads as none', () {
      final s = _list(4, 1).export().toJson()..remove('added');
      final back = PlayQueueState.fromJson(s)!;
      expect(back.added, isEmpty);
      expect(PlayQueueState.fromJson(s..['added'] = ['x']), isNull);
    });

    test('import refuses marks on a range queue or outside the queue', () {
      final range = (PlayQueue()..buildRange(5, 0)).export();
      expect(
        PlayQueue().import(
          PlayQueueState(
            length: 5,
            range: true,
            position: 0,
            shuffle: ShuffleMode.off,
            repeat: RepeatMode.off,
            rng: range.rng,
            added: const [1],
          ),
        ),
        isFalse,
      );
      final list = _list(3, 0).export();
      expect(
        PlayQueue().import(
          PlayQueueState(
            length: 3,
            range: false,
            position: 0,
            shuffle: ShuffleMode.off,
            repeat: RepeatMode.off,
            rng: list.rng,
            order: list.order,
            added: const [3],
          ),
        ),
        isFalse,
      );
    });

    test('a queue with songs gone keeps the rest in its order and marks', () {
      final q = _list(5, 0);
      q.insertAt(1, 1); // [0, 5, 1, 2, 3, 4]
      q.next();
      q.next(); // playing 1
      q.dropEntries({0, 3});
      expect(_order(q), [3, 0, 1, 2]);
      expect(_added(q), [3]);
      expect(q.current, 0, reason: 'entry 1, renumbered');
      expect(q.moveTo(3), isTrue);
      expect(q.current, 2);
    });
  });

  group('Add to Queue stays last (owner, 16 December 2026)', () {
    test('shuffle off brings played songs back: the song added is still at '
        'the end', () {
      final q = _list(8, 0, shuffle: true);
      for (var i = 0; i < 5; i++) {
        q.next();
      }
      q.insertAt(q.length, 1, last: true); // 8
      expect(q.isLast(8), isTrue);
      q.setShuffle(ShuffleMode.off);
      expect(_order(q).last, 8);
      q.setShuffle(ShuffleMode.songs);
      expect(_order(q).last, 8);
    });

    test('Play Next songs keep their place; Add to Queue songs stay last, '
        'in the order added, through a shuffled repeat-all round', () {
      final q = _list(6, 0, shuffle: true, repeat: RepeatMode.all);
      q.insertAt(q.length, 1, last: true); // 6
      q.insertAt(q.position + 1, 1); // 7, plays next
      q.insertAt(q.length, 1, last: true); // 8
      while (q.hasNext) {
        q.next();
      }
      expect(q.next(), QueueMove.wrapped);
      final order = _order(q);
      expect(order.sublist(order.length - 2), [6, 8]);
      expect(order.indexOf(7), 1);
    });

    test('a song added with Add to Queue and then moved keeps its new '
        'place', () {
      final q = _list(6, 0);
      q.insertAt(q.length, 1, last: true); // 6
      q.moveSlot(6, 2);
      expect(q.isLast(6), isFalse);
      expect(q.isAdded(6), isTrue);
      q.setShuffle(ShuffleMode.songs);
      q.setShuffle(ShuffleMode.off);
      expect(_order(q).indexOf(6), 2);
    });

    test('the marks of both kinds survive export, import and JSON', () {
      final q = _list(5, 1);
      q.insertAt(q.length, 1, last: true);
      q.insertAt(q.position + 1, 1);
      final s = q.export();
      expect(s.added, [5, 6]);
      expect(s.last, [5]);
      final r = PlayQueue()
        ..import(PlayQueueState.fromJson(jsonDecode(jsonEncode(s.toJson())))!);
      expect(r.isLast(5), isTrue);
      expect(r.isLast(6), isFalse);
      expect(r.isAdded(6), isTrue);
    });
  });

  group('Clear Queue stops after the song (owner, 16 December 2026)', () {
    for (final repeat in [RepeatMode.off, RepeatMode.one, RepeatMode.all]) {
      test('under repeat ${repeat.name}: nothing follows, the queue ends', () {
        final q = _list(5, 2, repeat: repeat);
        q.clearAfterCurrent();
        expect(q.stopsAfterCurrent, isTrue);
        expect(q.peekAuto(), isNull);
        expect(q.autoNext(), QueueMove.end);
        expect(q.next(), QueueMove.end);
        expect(q.current, 2);
      });
    }

    test('on the last song, with nothing to remove, it still stops', () {
      final q = _list(3, 2, repeat: RepeatMode.all);
      expect(q.clearAfterCurrent(), isEmpty);
      expect(q.autoNext(), QueueMove.end);
    });

    test('songs added afterwards, or Previous off the song, lift it', () {
      final added = _list(4, 1, repeat: RepeatMode.one)..clearAfterCurrent();
      added.insertAt(added.length, 1, last: true);
      expect(added.stopsAfterCurrent, isFalse);
      expect(added.autoNext(), QueueMove.restart, reason: 'repeat one again');
      final back = _list(4, 1, repeat: RepeatMode.all)..clearAfterCurrent();
      expect(back.prev(0), QueueMove.moved);
      expect(back.stopsAfterCurrent, isFalse);
      back.next();
      expect(back.stopsAfterCurrent, isFalse, reason: 'not when it is back');
      expect(back.autoNext(), QueueMove.wrapped);
    });

    test('removing the song then ends the queue even under repeat all', () {
      final q = _list(4, 1, repeat: RepeatMode.all)..clearAfterCurrent();
      expect(q.removeAt(1), QueueMove.end);
    });

    test('it survives export, import and JSON; a song before it removed '
        'renumbers it', () {
      final q = _list(5, 2, repeat: RepeatMode.all)..clearAfterCurrent();
      final s = q.export();
      expect(s.stopAfter, 2);
      expect(s.edited, isTrue);
      final r = PlayQueue()
        ..import(PlayQueueState.fromJson(jsonDecode(jsonEncode(s.toJson())))!);
      expect(r.stopsAfterCurrent, isTrue);
      r.removeAt(0);
      expect(r.stopsAfterCurrent, isTrue);
      expect(r.export().stopAfter, 1);
    });
  });

  group('Clear Queue\'s stop is lifted when it no longer holds', () {
    test('Clear, then Shuffle on: the played songs come after it again, so '
        'the queue goes on', () {
      final q = _list(4, 2, repeat: RepeatMode.all)..clearAfterCurrent();
      expect(q.stopsAfterCurrent, isTrue);
      q.setShuffle(ShuffleMode.songs);
      expect(q.hasNext, isTrue);
      expect(q.stopsAfterCurrent, isFalse);
      expect(q.export().stopAfter, isNull);
      expect(q.next(), QueueMove.moved);
    });

    test('Clear, then a played song moved after it: lifted', () {
      final q = _list(3, 2)..clearAfterCurrent();
      expect(q.moveSlot(0, 2), isTrue);
      expect(q.current, 2);
      expect(q.hasNext, isTrue);
      expect(q.stopsAfterCurrent, isFalse);
      expect(q.autoNext(), QueueMove.moved);
    });

    test('Clear, Shuffle on, then the engine goes on gaplessly under repeat '
        'all: the song is not an end when it comes round again', () {
      final q = _list(4, 1, shuffle: true, repeat: RepeatMode.all);
      q.next();
      final c = q.current!;
      q.clearAfterCurrent();
      q.setShuffle(ShuffleMode.off);
      q.setShuffle(ShuffleMode.songs);
      expect(q.hasNext, isTrue);
      expect(q.commit(q.peekAuto()!), QueueMove.moved);
      expect(q.export().stopAfter, isNull);
      while (q.current != c) {
        q.next();
      }
      expect(q.stopsAfterCurrent, isFalse);
      expect(q.peekAuto(), isNotNull);
    });

    test('import of a state on another song than its stop drops it', () {
      final q = _list(3, 2)..clearAfterCurrent();
      final r = PlayQueue()..import(q.export().at(0));
      expect(r.stopsAfterCurrent, isFalse);
      expect(r.export().stopAfter, isNull);
    });
  });

  group('an Add to Queue song playing keeps the Play Next song after it', () {
    for (final on in [true, false]) {
      test('Shuffle ${on ? 'on' : 'off'}', () {
        final q = _list(3, 0, shuffle: !on);
        q.insertAt(q.length, 1, last: true); // X = 3
        while (q.current != 3) {
          q.next();
        }
        q.insertAt(q.position + 1, 1); // P = 4
        expect(_upNext(q).first, 4);
        q.setShuffle(on ? ShuffleMode.songs : ShuffleMode.off);
        expect(q.current, 3);
        expect(_upNext(q).first, 4, reason: 'P still plays next');
      });
    }

    test('a played Add to Queue song is not sent to the end to play again', () {
      final q = _list(4, 0);
      q.insertAt(1, 1, last: true); // X = 4, played next
      q.next();
      q.next(); // X played; playing entry 1
      q.setShuffle(ShuffleMode.songs);
      expect(_order(q).indexOf(4), lessThan(q.position));
    });
  });

  test('the engine\'s opener is current at a shuffled round\'s end, even '
      'one of several added songs before every list song', () {
    final q = _list(6, 0, shuffle: true, repeat: RepeatMode.all);
    q.moveSlot(5, 0);
    q.moveSlot(5, 1); // two added songs open every round
    final second = q.entryAt(1)!;
    while (q.hasNext) {
      q.next();
    }
    expect(q.commit(second), QueueMove.wrapped);
    expect(q.current, second);
    expect(q.position, 1);
  });

  test('slotOf finds every entry, in a shuffled range and a list', () {
    final range = PlayQueue()
      ..seed(5)
      ..prepare(shuffle: ShuffleMode.songs, repeat: RepeatMode.off)
      ..buildRange(30, 11);
    final list = _list(9, 4, shuffle: true)..insertAt(3, 2);
    for (final q in [range, list]) {
      for (var s = 0; s < q.length; s++) {
        expect(q.slotOf(q.entryAt(s)!), s);
      }
      expect(q.slotOf(q.length), isNull);
    }
  });
}
