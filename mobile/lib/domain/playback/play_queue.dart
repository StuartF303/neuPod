// SPDX-License-Identifier: MPL-2.0

/// The play queue's rules, ported from the firmware's
/// `app/runtime/play_queue.c` and `app/include/play_queue.h` (constitution
/// II; ADR 0022: the firmware is the rule, port, don't reimplement).
///
/// A queue holds no tracks, only numbers. Its **entries** are 0 to
/// [PlayQueue.length] - 1 in list order (the order of the album, artist,
/// playlist or folder the user played from); the caller keeps the tracks and
/// maps an entry to one. Its **slots** are the play order: [PlayQueue.entryAt]
/// says which entry plays at each slot, and [PlayQueue.position] is a slot.
/// Without shuffle the slot is the entry.
///
/// Two kinds, as on the device:
///
/// - a **list queue** ([PlayQueue.buildList], `pq_build`): the play order is
///   an array, identity unless shuffled; shuffle is a seeded Fisher-Yates
///   permutation over xorshift32 made with the current entry at slot 0;
/// - a **range queue** ([PlayQueue.buildRange], `pq_build_range`, ADR 0017
///   L2): a range of one of the library's order tables (an album, an artist,
///   a genre, all songs), with no array at all; shuffle is a stateless keyed
///   Feistel permutation of the range, cycle-walked, rotated so the current
///   song is slot 0. Entry e is the range's e-th song.
///
/// The rules:
///
/// - Shuffle on: the current entry becomes slot 0 and the rest is permuted.
///   Shuffle off: list order again, the current entry keeps playing (it sits
///   at its own place).
/// - Repeat one applies only to automatic advances ([autoNext],
///   [peekAuto]); a press of Next still moves on.
/// - Repeat all wraps to slot 0; under shuffle the next round is reshuffled
///   and never opens with the entry that just ended when there is a choice
///   (`pick_wrap_first`). The gapless look-ahead ([peekAuto]) fixes that
///   opener, so the answer stays the same until the move is made.
/// - Previous restarts the track when more than [restartAfterSeconds] whole
///   seconds have played, or on the first slot (it never wraps, even under
///   repeat all); otherwise it goes back one slot.
///
/// Where the app differs from the device, and why:
///
/// - **No 128-track or name-pool limit.** `pq_build` keeps a window of at
///   most `PLAY_QUEUE_MAX_TRACKS` (128) files around the chosen one when a
///   folder does not fit the device's memory. That is a memory limit, not a
///   rule (constitution IV: memory lets a device do less, never differently),
///   so [buildList] takes any length; the shuffle arithmetic is the same for
///   any length.
/// - **No file filtering.** `pq_build` skips folders and files that are not
///   audio by name; the app's queue is built from the library's playable
///   songs (owner decision 19: unplayable songs are left out of the queue),
///   so [buildList] takes a count.
/// - **The random seed is injected** ([seed], and [QueueSession]'s entropy)
///   where the firmware reads its tick counter, so tests are deterministic.
///
/// Where the C differs from the spec's wording (`docs/app/README.md`,
/// Playback), the C is ported:
///
/// - The spec says skip back "restarts the track after three seconds". The C
///   restarts when `elapsed_s > 3` with elapsed in **whole seconds** (the
///   frame count divided by the rate, `player.c` `player_prev`), so 3.9 s
///   still goes back and the restart starts at **4.0 s**.
/// - Previous on the first slot restarts the track even under repeat all
///   (the spec does not say).
///
/// Play Next and Add to Queue: their exact semantics are an open owner
/// question (the device has neither yet), so they are not modelled; a
/// comment in [PlayQueue] marks where they would plug in.
library;

import 'package:neupod/domain/playback/shuffle.dart';

/// `pq_shuffle_t`.
enum ShuffleMode { off, songs }

/// `pq_repeat_t`.
enum RepeatMode { off, one, all }

/// `pq_move_t`: what a move did.
enum QueueMove {
  /// The position advanced (or went back, for Previous).
  moved,

  /// The same track again (repeat one, or Previous after 3 s).
  restart,

  /// Nothing follows; the position is unchanged.
  end,

  /// The position went back to the start of a new round (repeat all).
  wrapped,
}

/// `pq_snapshot_t`: everything a move can change besides the length, to put
/// the queue back exactly as it was when the start of a track is refused.
final class PlayQueueSnapshot {
  const PlayQueueSnapshot._(
    this._order,
    this._pos,
    this._wrapFirst,
    this._rng,
    this._libKey,
    this._libRot,
  );

  final List<int>? _order;
  final int _pos;
  final int? _wrapFirst;
  final int _rng;
  final int _libKey;
  final int _libRot;
}

/// Everything a [PlayQueue] is, as plain values ([PlayQueue.export] and
/// [PlayQueue.import]), with a JSON form for the resume record.
final class PlayQueueState {
  const PlayQueueState({
    required this.length,
    required this.range,
    required this.position,
    required this.shuffle,
    required this.repeat,
    required this.rng,
    this.order,
    this.wrapFirst,
    this.rangeKey = 0,
    this.rangeRotation = 0,
  });

  final int length;
  final bool range;
  final int position;
  final ShuffleMode shuffle;
  final RepeatMode repeat;
  final int rng;

  /// A list queue's play order (slot to entry); null for a range queue.
  final List<int>? order;
  final int? wrapFirst;
  final int rangeKey;
  final int rangeRotation;

  /// The same state at another [position] with no next-round opener.
  PlayQueueState at(int position) => PlayQueueState(
    length: length,
    range: range,
    position: position,
    shuffle: shuffle,
    repeat: repeat,
    rng: rng,
    order: order,
    rangeKey: rangeKey,
    rangeRotation: rangeRotation,
  );

  Map<String, Object?> toJson() => {
    'length': length,
    'range': range,
    'position': position,
    'shuffle': shuffle.name,
    'repeat': repeat.name,
    'rng': rng,
    if (order != null) 'order': order,
    if (wrapFirst != null) 'wrapFirst': wrapFirst,
    'rangeKey': rangeKey,
    'rangeRotation': rangeRotation,
  };

  /// Null when [json] is not one ([PlayQueue.import] checks the rest).
  static PlayQueueState? fromJson(Object? json) {
    if (json is! Map) return null;
    final length = json['length'], range = json['range'];
    final position = json['position'], rng = json['rng'];
    final order = json['order'], wrapFirst = json['wrapFirst'];
    final key = json['rangeKey'], rot = json['rangeRotation'];
    final shuffle = ShuffleMode.values.asNameMap()[json['shuffle']];
    final repeat = RepeatMode.values.asNameMap()[json['repeat']];
    if (length is! int ||
        range is! bool ||
        position is! int ||
        rng is! int ||
        key is! int ||
        rot is! int ||
        shuffle == null ||
        repeat == null ||
        (wrapFirst != null && wrapFirst is! int) ||
        (order != null && (order is! List || order.any((e) => e is! int)))) {
      return null;
    }
    return PlayQueueState(
      length: length,
      range: range,
      position: position,
      shuffle: shuffle,
      repeat: repeat,
      rng: rng,
      order: order == null ? null : List<int>.unmodifiable(order as List),
      wrapFirst: wrapFirst as int?,
      rangeKey: key,
      rangeRotation: rot,
    );
  }
}

/// The play queue (`play_queue_t`) and its moves.
final class PlayQueue {
  PlayQueue();

  /// `PLAY_QUEUE_RESTART_S`: Previous after more than this many whole seconds
  /// into a track restarts it (iPod behaviour).
  static const restartAfterSeconds = 3;

  /// `PLAY_QUEUE_LIB_MAX`: the most songs a range queue can hold.
  static const maxRangeLength = 0x7FFFFFFF;

  final XorShift32 _rng = XorShift32();
  final List<int> _order = []; // list queues: slot -> entry
  int _count = 0;
  int _pos = 0;
  int? _wrapFirst; // PLAY_QUEUE_NO_ENTRY is null
  ShuffleMode _shuffle = ShuffleMode.off;
  RepeatMode _repeat = RepeatMode.off;
  bool _range = false;
  int _libKey = 0, _libRot = 0;

  /// Entries queued; 0 is no queue.
  int get length => _count;
  bool get isEmpty => _count == 0;

  /// The current slot in the play order.
  int get position => _pos;

  /// The entry at the current slot; null when the queue is empty.
  int? get current => entryAt(_pos);

  ShuffleMode get shuffle => _shuffle;
  RepeatMode get repeat => _repeat;

  /// A range queue ([buildRange]) rather than a list queue.
  bool get isRange => _range;

  /// The entry chosen to open the next round (repeat all under shuffle),
  /// once the look-ahead has picked it.
  int? get wrapFirst => _wrapFirst;

  /// The shuffle generator's state.
  int get rngState => _rng.state;

  /// Range queues under shuffle: entry(slot) = perm((slot + rot) mod n) under
  /// this key. Kept, as in the C, when the queue is cleared or rebuilt as a
  /// list.
  int get rangeKey => _libKey;
  int get rangeRotation => _libRot;

  /// `pq_clear`: empty the queue; the shuffle and repeat modes are kept.
  void clear() {
    _count = 0;
    _pos = 0;
    _wrapFirst = null;
    _range = false;
  }

  /// `pq_seed`: seed the shuffle generator (0 is replaced by a constant).
  void seed(int seed) => _rng.seed(seed);

  /// The modes a new queue is built with, without touching the queue there
  /// is: `player.c` assigns `g_q.shuffle` and calls `pq_set_repeat` before
  /// each build.
  void prepare({required ShuffleMode shuffle, required RepeatMode repeat}) {
    _shuffle = shuffle;
    _repeat = repeat;
  }

  /// `pq_build`: queue entries 0 to [count] - 1 in list order with [start]
  /// current (shuffled from it when [shuffle] is on). False, and the queue
  /// left empty, when [start] is not an entry.
  bool buildList(int count, int start) {
    clear();
    if (start < 0 || start >= count) return false;
    _count = count;
    _pos = start;
    _identity();
    if (_shuffle != ShuffleMode.off) _shuffleFrom(_pos);
    return true;
  }

  /// `pq_build_range`: queue a library range of [count] songs with entry
  /// [start] current; null picks a random one (Shuffle Songs). [shuffle]
  /// decides the order. False, and the queue left empty, for an empty or
  /// oversized range or a start outside it.
  bool buildRange(int count, int? start) {
    clear();
    if (count <= 0 ||
        count > maxRangeLength ||
        (start != null && (start < 0 || start >= count))) {
      return false;
    }
    _range = true;
    _count = count;
    final s = start ?? _rng.below(count);
    _pos = s;
    if (_shuffle != ShuffleMode.off) _rangeShuffleFrom(s);
    return true;
  }

  /// `pq_set_shuffle`. On: the current entry becomes slot 0 and the rest is
  /// permuted; off: list order, the current entry keeps playing. Setting
  /// the mode it already has changes nothing but forgets the next round's
  /// opener.
  void setShuffle(ShuffleMode mode) {
    final was = _shuffle != ShuffleMode.off;
    _shuffle = mode;
    _wrapFirst = null;
    final on = mode != ShuffleMode.off;
    if (_count == 0 || was == on) return;
    if (_range) {
      final cur = _rangeEntryOfSlot(_pos, shuffled: was);
      if (on) {
        _rangeShuffleFrom(cur);
      } else {
        _pos = cur;
      }
      return;
    }
    final cur = _order[_pos];
    if (on) {
      _shuffleFrom(cur);
    } else {
      _identity();
      _pos = cur;
    }
  }

  /// `pq_set_repeat`.
  void setRepeat(RepeatMode mode) => _repeat = mode;

  /// `pq_entry`: the entry playing at [slot]; null when out of range.
  int? entryAt(int slot) {
    if (slot < 0 || slot >= _count) return null;
    return _range ? _rangeEntryOfSlot(slot) : _order[slot];
  }

  /// `pq_has_next`: a later slot follows the current one (ignores repeat:
  /// used for skipping tracks that cannot be played).
  bool get hasNext => _count != 0 && _pos + 1 < _count;

  /// `pq_next`, a press of Next: [QueueMove.moved], [QueueMove.wrapped]
  /// (repeat all at the last slot) or [QueueMove.end] (last slot, no repeat
  /// all; position unchanged).
  QueueMove next() {
    if (hasNext) {
      _pos++;
      return QueueMove.moved;
    }
    if (_count != 0 && _repeat == RepeatMode.all) return _wrap(_wrapFirst);
    return QueueMove.end;
  }

  /// `pq_auto_next`, the track ended by itself: as [next], except repeat one
  /// answers [QueueMove.restart].
  QueueMove autoNext() {
    if (_count != 0 && _repeat == RepeatMode.one) return QueueMove.restart;
    return next();
  }

  /// `pq_prev`: more than [restartAfterSeconds] whole seconds into the track,
  /// or on the first slot, [QueueMove.restart] (position unchanged); else
  /// [QueueMove.moved] back one slot. [elapsedSeconds] is whole seconds, as
  /// the firmware counts them (see the library comment), and not negative
  /// (`uint32_t` there).
  QueueMove prev(int elapsedSeconds) {
    RangeError.checkNotNegative(elapsedSeconds, 'elapsedSeconds');
    if (_pos == 0 || elapsedSeconds > restartAfterSeconds) {
      return QueueMove.restart;
    }
    _pos--;
    _wrapFirst = null;
    return QueueMove.moved;
  }

  /// `pq_peek_auto`: the entry [autoNext] would play next (the gapless
  /// look-ahead), or null if it would stop. At the end of a repeat-all
  /// shuffled round this fixes the next round's opener.
  int? peekAuto() {
    if (_count == 0) return null;
    if (_repeat == RepeatMode.one) return entryAt(_pos);
    if (hasNext) return entryAt(_pos + 1);
    if (_repeat == RepeatMode.all) {
      if (_shuffle != ShuffleMode.off) {
        return _wrapFirst ??= _pickWrapFirst();
      }
      return entryAt(0);
    }
    return null;
  }

  /// `pq_commit`: the engine went on to entry [entry] by itself (it was
  /// offered earlier; the modes may have changed since). Makes it current:
  /// the planned move when it matches, otherwise it is pulled in as the next
  /// one (a range queue re-bases its permutation on it).
  QueueMove commit(int entry) {
    if (_count == 0 || entry < 0 || entry >= _count) return QueueMove.end;
    if (entryAt(_pos) == entry) return QueueMove.restart;
    if (_range) {
      if (hasNext && entryAt(_pos + 1) == entry) {
        _pos++;
        _wrapFirst = null;
        return QueueMove.moved;
      }
      final last = !hasNext;
      if (_shuffle != ShuffleMode.off) {
        _rangeShuffleFrom(entry);
      } else {
        _pos = entry;
        _wrapFirst = null;
      }
      return last ? QueueMove.wrapped : QueueMove.moved;
    }
    if (hasNext) {
      if (_shuffle != ShuffleMode.off) {
        final s = _order.indexOf(entry);
        _order[s] = _order[_pos + 1];
        _order[_pos + 1] = entry;
        _pos++;
      } else {
        _pos = entry;
      }
      _wrapFirst = null;
      return QueueMove.moved;
    }
    if (_shuffle != ShuffleMode.off) return _wrap(entry);
    _pos = entry;
    _wrapFirst = null;
    return QueueMove.wrapped;
  }

  /// `pq_snapshot`.
  PlayQueueSnapshot snapshot() => PlayQueueSnapshot._(
    _range ? null : List.of(_order),
    _pos,
    _wrapFirst,
    _rng.state,
    _libKey,
    _libRot,
  );

  /// `pq_restore`: put back a snapshot of this same queue (taken since it
  /// was last built).
  void restore(PlayQueueSnapshot s) {
    if (!_range && s._order != null) {
      _order
        ..clear()
        ..addAll(s._order);
    }
    _pos = s._pos;
    _wrapFirst = s._wrapFirst;
    _rng.state = s._rng;
    _libKey = s._libKey;
    _libRot = s._libRot;
  }

  /// The whole queue as plain values. Not in the C: the app keeps a queue
  /// across launches (resume) and plans a shuffled repeat-all's next round
  /// on a copy ([PlayQueueState]); the firmware does neither.
  PlayQueueState export() => PlayQueueState(
    length: _count,
    range: _range,
    position: _pos,
    shuffle: _shuffle,
    repeat: _repeat,
    rng: _rng.state,
    order: _range || _count == 0 ? null : List.unmodifiable(_order),
    wrapFirst: _wrapFirst,
    rangeKey: _libKey,
    rangeRotation: _libRot,
  );

  /// Makes this queue [s] (from [export]). False, and nothing changed, when
  /// [s] does not hold together: a position outside the queue, a list
  /// queue's order that is not a permutation of its entries, a range queue
  /// too long, or a next-round opener that is not an entry.
  bool import(PlayQueueState s) {
    final n = s.length;
    if (n < 0 || (n > 0 && (s.position < 0 || s.position >= n))) return false;
    if (n == 0 && s.position != 0) return false;
    final first = s.wrapFirst;
    if (first != null && (first < 0 || first >= n)) return false;
    final order = s.order;
    if (s.range) {
      if (n == 0 || n > maxRangeLength || order != null) return false;
    } else if (n > 0) {
      if (order == null || order.length != n) return false;
      final seen = List<bool>.filled(n, false);
      for (final e in order) {
        if (e < 0 || e >= n || seen[e]) return false;
        seen[e] = true;
      }
    }
    _count = n;
    _range = s.range;
    _pos = s.position;
    _shuffle = s.shuffle;
    _repeat = s.repeat;
    _rng.state = s.rng;
    _order
      ..clear()
      ..addAll(order ?? const []);
    _wrapFirst = first;
    _libKey = s.rangeKey & 0xFFFFFFFF;
    _libRot = s.rangeRotation;
    return true;
  }

  // Play Next and Add to Queue plug in here, once the owner has decided what
  // they do (an open question; the firmware has neither). They would add
  // entries to a list queue's list order and its play order (_order), with
  // _count, _pos and _wrapFirst kept in step; what is theirs to decide: the
  // slot each uses, what shuffle on and off does to added songs, and whether
  // a range queue (which holds no array) becomes a list queue first.

  /* ---- internals, named after the C ---- */

  void _identity() {
    _order
      ..clear()
      ..addAll(List<int>.generate(_count, (i) => i));
  }

  /// `shuffle_from`: entry [first] at slot 0, all the others after it in a
  /// Fisher-Yates permutation of slots 1 to n - 1. pos goes to 0.
  void _shuffleFrom(int first) {
    final n = _count;
    _order
      ..clear()
      ..add(first);
    for (var e = 0; e < n; e++) {
      if (e != first) _order.add(e);
    }
    for (var i = n - 1; i >= 2; i--) {
      final j = 1 + _rng.below(i); // 1..i
      final t = _order[i];
      _order[i] = _order[j];
      _order[j] = t;
    }
    _pos = 0;
    _wrapFirst = null;
  }

  /// `pick_wrap_first`: the entry that opens the next round of a shuffled
  /// repeat all, anything but the one that just ended if there is a choice.
  int _pickWrapFirst() {
    final last = _range ? _rangeEntryOfSlot(_pos) : _order[_pos];
    if (_count < 2) return last;
    final r = _rng.below(_count - 1);
    return r >= last ? r + 1 : r;
  }

  /// `wrap`: a new round. Shuffled, [forced] (or a pick that is not the
  /// entry that just ended) opens it; unshuffled it is list order again.
  QueueMove _wrap(int? forced) {
    if (_shuffle != ShuffleMode.off) {
      final first = forced ?? _pickWrapFirst();
      if (_range) {
        _rangeShuffleFrom(first);
      } else {
        _shuffleFrom(first);
      }
    } else {
      _pos = 0;
      _wrapFirst = null;
    }
    return QueueMove.wrapped;
  }

  /// `lib_entry_of_slot_as` / `lib_entry_of_slot`.
  int _rangeEntryOfSlot(int slot, {bool? shuffled}) {
    if (!(shuffled ?? _shuffle != ShuffleMode.off)) return slot;
    final s = slot + _libRot;
    return feistelPermute(s >= _count ? s - _count : s, _count, _libKey);
  }

  /// `lib_shuffle_from`: a new permutation with [first] at slot 0 (pos 0).
  void _rangeShuffleFrom(int first) {
    _libKey = _rng.next();
    _libRot = feistelPermute(first, _count, _libKey, inverse: true);
    _pos = 0;
    _wrapFirst = null;
  }
}
