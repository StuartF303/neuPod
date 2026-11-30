// SPDX-License-Identifier: MPL-2.0

// The play queue against the firmware itself (constitution II, ADR 0022).
// test/fixtures/queue/firmware_vectors.json is printed by the firmware's own
// app/runtime/play_queue.c, compiled for the host by
// scripts/app/gen-queue-vectors.sh (scripts/app/queue_vectors.c), with the
// queue decisions of app/runtime/player.c copied line for line around it:
// - xorshift: pq_seed() and the generator's outputs and rnd_below();
// - feistel: the keyed permutation of a library range, forward and inverse,
//   whole for small ranges and sampled up to 2^31 - 1 songs;
// - scenarios: scripted and generated op sequences replayed on one queue,
//   with every op's result and the whole queue after it (position, length,
//   modes, the next round's opener, the generator, the range key and
//   rotation, and the entry at every slot), and for the player's ops its
//   automatic flag and skip count.

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:neupod/domain/playback/play_queue.dart';
import 'package:neupod/domain/playback/queue_session.dart';
import 'package:neupod/domain/playback/shuffle.dart';

final Map<String, Object?> _vectors = jsonDecode(
  File('test/fixtures/queue/firmware_vectors.json').readAsStringSync(),
) as Map<String, Object?>;

List<Map<String, Object?>> _list(String key) =>
    (_vectors[key]! as List).cast<Map<String, Object?>>();

const _cReason = {
  StartReason.start: 'start',
  StartReason.shuffleAll: 'shuffle all',
  StartReason.next: 'next',
  StartReason.wrap: 'wrap',
  StartReason.previous: 'prev',
  StartReason.restart: 'restart',
  StartReason.auto: 'auto',
  StartReason.repeat: 'repeat',
  StartReason.skip: 'skip',
  StartReason.gapless: 'gapless',
  StartReason.gaplessRepeat: 'gapless repeat',
  StartReason.gaplessWrap: 'gapless wrap',
};

Object? _step(QueueStep? s) => switch (s) {
  null => null,
  StartEntry(:final reason) => _cReason[reason],
  EndOfQueue() => 'end',
  StayFailed() => 'error',
  SeekWithinTrack() => 'seek',
  SeekRefused() => 'refused',
};

enum _Status { idle, opening, playing, error }

/// Replays one scenario; the state the C harness keeps beside the queue
/// (g_info.state as far as the queue decisions read it, the saved modes) is
/// kept here the same way.
final class _Replay {
  final session = QueueSession();
  PlayQueue get q => session.queue;
  PlayQueueSnapshot? snap;
  var status = _Status.idle;
  var savedShuffle = ShuffleMode.off;
  var savedRepeat = RepeatMode.off;

  Object? _started(QueueStep? s) {
    if (s is StartEntry) status = _Status.opening;
    if (s is EndOfQueue) status = _Status.idle;
    return _step(s);
  }

  Object? run(List<Object?> op) {
    int a(int i) => op[i]! as int;
    switch (op[0]) {
      case 'seed':
        q.seed(a(1));
        return null;
      case 'prep':
        q.prepare(
          shuffle: ShuffleMode.values[a(1)],
          repeat: RepeatMode.values[a(2)],
        );
        return null;
      case 'build':
        return q.buildList(a(1), a(2));
      case 'range':
        return q.buildRange(a(1), a(2) < 0 ? null : a(2));
      case 'shuffle':
        q.setShuffle(ShuffleMode.values[a(1)]);
        return null;
      case 'repeat':
        q.setRepeat(RepeatMode.values[a(1)]);
        return null;
      case 'next':
        return q.next().name;
      case 'auto':
        return q.autoNext().name;
      case 'prev':
        return q.prev(a(1)).name;
      case 'has_next':
        return q.hasNext;
      case 'peek':
        return q.peekAuto() ?? -1;
      case 'commit':
        return q.commit(a(1)).name;
      case 'snapshot':
        snap = q.snapshot();
        return null;
      case 'restore':
        q.restore(snap!);
        return null;
      case 'clear':
        q.clear();
        return null;
      case 'p_settings':
        savedShuffle = ShuffleMode.values[a(1)];
        savedRepeat = RepeatMode.values[a(2)];
        return null;
      case 'p_list':
        return _started(
          session.playList(
            a(1),
            a(2),
            shuffle: savedShuffle,
            repeat: savedRepeat,
            entropy: a(3),
          ),
        );
      case 'p_range':
        return _started(
          session.playRange(
            a(1),
            a(2) < 0 ? null : a(2),
            shuffle: savedShuffle,
            repeat: savedRepeat,
            entropy: a(4),
            shuffleSongs: a(3) != 0,
          ),
        );
      case 'p_shuffle':
        savedShuffle = ShuffleMode.values[a(1)];
        return _started(session.setShuffle(savedShuffle, entropy: a(2)));
      case 'p_repeat':
        savedRepeat = RepeatMode.values[a(1)];
        return _started(session.setRepeat(savedRepeat));
      case 'p_next':
        if (status == _Status.idle) return null;
        return _started(session.next());
      case 'p_prev':
        if (status == _Status.idle) return null;
        final elapsed = Duration(microseconds: a(1) * 1000000 ~/ a(2));
        return _started(session.previous(elapsed));
      case 'p_over':
        if (status != _Status.playing) return null;
        return _started(session.trackEnded());
      case 'p_seek':
        // The controller seeks only while a track plays (or shows its
        // error); opening or idle, the firmware refuses.
        if (status != _Status.playing && status != _Status.error) {
          return 'refused';
        }
        return _started(
          session.seek(
            Duration(microseconds: a(1)),
            Duration(microseconds: a(2)),
            seekable: a(3) != 0,
          ),
        );
      case 'p_settle':
        final out = <String>[];
        while (status == _Status.opening) {
          final e = q.current!;
          if (e < 63 && (a(1) >> e) & 1 != 0) {
            status = _Status.error;
            out.add(_started(session.failed())! as String);
          } else {
            session.started();
            status = _Status.playing;
            out.add('started');
          }
        }
        return out;
      case 'p_gapless':
        if (status != _Status.playing) return null;
        return _step(session.gaplessAdvanced(a(1))) ?? 'end';
    }
    throw ArgumentError('unknown op $op');
  }

  List<Object?> state() {
    final n = q.isRange && q.length > 64 ? 64 : q.length;
    return [
      q.position,
      q.length,
      q.shuffle.index,
      q.repeat.index,
      q.isRange ? 1 : 0,
      q.wrapFirst ?? -1,
      q.rngState,
      q.rangeKey,
      q.rangeRotation,
      [for (var i = 0; i < n; i++) q.entryAt(i)],
    ];
  }
}

void main() {
  group('xorshift32 and rnd_below (pq_seed, rnd)', () {
    for (final v in _list('xorshift')) {
      test('seed ${v['seed']}', () {
        final g = XorShift32();
        if (v['seed'] != null) g.seed(v['seed']! as int);
        expect(g.state, v['state']);
        expect([for (var i = 0; i < 8; i++) g.next()], v['next']);
        for (final b in (v['below']! as List).cast<List<Object?>>()) {
          expect(g.below(b[0]! as int), b[1], reason: 'below ${b[0]}');
        }
      });
    }
  });

  group('the keyed Feistel permutation (perm)', () {
    final vs = _list('feistel');
    test('the vectors cover small, odd, power-of-two and huge ranges', () {
      expect(vs, hasLength(125));
      expect(vs.map((v) => v['n']), contains(0x7FFFFFFF));
    });
    for (final v in vs) {
      final n = v['n']! as int;
      final key = v['key']! as int;
      test('n $n key $key', () {
        expect(feistelHalfBits(n), v['half']);
        final xs = v['x'] == 'all'
            ? [for (var x = 0; x < n; x++) x]
            : (v['x']! as List).cast<int>();
        expect([for (final x in xs) feistelPermute(x, n, key)], v['fwd']);
        expect([
          for (final x in xs) feistelPermute(x, n, key, inverse: true),
        ], v['inv']);
      });
    }
  });

  group('the queue and the player\'s queue decisions', () {
    final scenarios = _list('scenarios');
    test('the vectors cover every rule', () {
      final names = scenarios.map((s) => s['name']! as String).toList();
      expect(names.where((n) => n.startsWith('generated')), hasLength(48));
      expect(names.where((n) => !n.startsWith('generated')).length, 45);
      final steps = scenarios.expand((s) => s['steps']! as List).toList();
      expect(steps.length, greaterThan(4000));
      Iterable<Object?> results(String op) => steps
          .cast<Map<String, Object?>>()
          .where((s) => (s['op']! as List).first == op)
          .map((s) => s['r']);
      expect(results('next'), containsAll(['moved', 'wrapped', 'end']));
      expect(results('auto'), containsAll(['moved', 'restart', 'wrapped']));
      expect(results('prev'), containsAll(['moved', 'restart']));
      expect(
        results('commit'),
        containsAll(['moved', 'restart', 'wrapped', 'end']),
      );
      final settled = results('p_settle').expand((r) => r! as List).toSet();
      expect(settled, containsAll(['started', 'skip', 'error']));
      expect(results('p_over'), containsAll(['auto', 'repeat', 'wrap', 'end']));
      expect(results('p_seek'), containsAll(['seek', 'refused', 'auto']));
      expect(results('p_shuffle'), contains('skip'));
      expect(results('p_repeat'), contains('skip'));
    });
    for (final s in scenarios) {
      test(s['name']! as String, () {
        final r = _Replay();
        Object? slots;
        for (final (i, raw) in (s['steps']! as List).indexed) {
          final step = raw as Map<String, Object?>;
          final op = (step['op']! as List).cast<Object?>();
          final why = 'step $i: $op';
          expect(r.run(op), step['r'], reason: why);
          final want = List<Object?>.of(step['q']! as List);
          slots = want[9] ?? slots;
          want[9] = slots;
          expect(r.state(), want, reason: why);
          expect(
            r.session.isFailed,
            r.status == _Status.error,
            reason: '$why: the session\'s failed flag',
          );
          if (step['p'] case final List<Object?> p) {
            expect(
              [r.session.automatic ? 1 : 0, r.session.skips],
              p,
              reason: why,
            );
          }
        }
      });
    }
  });
}
