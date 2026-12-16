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
/// What the app adds (spec owner decision 22; the device has no queue
/// edits, so none of this changes what it does): Play Next
/// ([PlayQueue.insertAt] after the current slot), Add to Queue (at the end),
/// Move ([PlayQueue.moveSlot]), Remove ([PlayQueue.removeAt]) and Clear
/// Queue ([PlayQueue.clearAfterCurrent]).
///
/// - **A range queue becomes a list queue** at its first edit: its play
///   order is written out as the list queue's array, slot for slot, so
///   nothing playing or queued moves. A range holds no array to insert
///   into, and the songs added are not in the library range. From then on
///   shuffle uses the list queue's Fisher-Yates (`shuffle_from`), not the
///   range's Feistel; both are the firmware's own rules.
/// - **Owner-added entries** ([PlayQueue.isAdded]): songs added with Play
///   Next or Add to Queue, and songs the owner moved, are marked. Shuffle
///   on or off ([PlayQueue.setShuffle]) and a shuffled repeat-all round
///   reshuffle or restore **only the other entries** (the list that was
///   played), around them (owner, 16 December 2026):
///   - a song added with **Add to Queue** ([PlayQueue.isLast]) stays at the
///     end of the queue, whatever shuffle does;
///   - a song added with **Play Next**, or moved, keeps its place relative
///     to the song playing: it sits after a number of list songs (its
///     anchor, counted in the play order) and stays that many list songs
///     away from the song playing (clamped to the ends of the queue). A
///     shuffled repeat-all round keeps the anchors as they are, so it plays
///     at the same point of every round.
/// - **Clear Queue** ([PlayQueue.clearAfterCurrent]) also makes the song
///   playing the last one ([PlayQueue.stopsAfterCurrent]): it plays to its
///   end and the queue ends, whatever repeat says (owner, 16 December
///   2026: repeat has nothing left to repeat). That holds until another
///   song plays or songs are added.
/// - **Entries are renumbered** when one is removed: entries stay 0 to
///   [PlayQueue.length] - 1, in the order they were queued (the list first,
///   then the songs added, in the order added). The caller drops its track
///   for the entry the same way.
/// - With no added entry the queue runs the firmware's code exactly, edited
///   or not: removing entries keeps its invariants (unshuffled, the slot is
///   the entry), so parity with the C holds.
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
    this.added = const [],
    this.last = const [],
    this.stopAfter,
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

  /// The entries the owner added or moved (decision 22), ascending; empty
  /// for a queue with none (and in a record saved before version 3 of the
  /// resume record, which had none).
  final List<int> added;

  /// Of [added], those added with Add to Queue: kept at the end.
  final List<int> last;

  /// The entry after which the queue ends (Clear Queue), or null.
  final int? stopAfter;

  /// Holds something a record before version 3 could not keep.
  bool get edited => added.isNotEmpty || stopAfter != null;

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
    added: added,
    last: last,
    stopAfter: stopAfter,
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
    if (added.isNotEmpty) 'added': added,
    if (last.isNotEmpty) 'last': last,
    if (stopAfter != null) 'stopAfter': stopAfter,
  };

  /// Null when [json] is not one ([PlayQueue.import] checks the rest).
  static PlayQueueState? fromJson(Object? json) {
    if (json is! Map) return null;
    final length = json['length'], range = json['range'];
    final position = json['position'], rng = json['rng'];
    final order = json['order'], wrapFirst = json['wrapFirst'];
    final key = json['rangeKey'], rot = json['rangeRotation'];
    final added = json['added'];
    final last = json['last'];
    final stopAfter = json['stopAfter'];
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
        (order != null && (order is! List || order.any((e) => e is! int))) ||
        (added != null && (added is! List || added.any((e) => e is! int))) ||
        (last != null && (last is! List || last.any((e) => e is! int))) ||
        (stopAfter != null && stopAfter is! int)) {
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
      added: added == null
          ? const []
          : List<int>.unmodifiable((added as List).cast<int>()),
      last: last == null
          ? const []
          : List<int>.unmodifiable((last as List).cast<int>()),
      stopAfter: stopAfter as int?,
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

  /// Entry by entry, its owner's mark (decision 22): [_none], [_placed]
  /// (Play Next, or moved) or [_last] (Add to Queue); empty when no entry
  /// has one (always so for a range queue).
  final List<int> _added = [];
  static const _none = 0, _placed = 1, _last = 2;

  /// Clear Queue: the queue ends after this entry (null: no such end).
  int? _stopAfter;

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

  /// Entry [entry] was added or moved by the owner (decision 22): shuffle
  /// never moves it.
  bool isAdded(int entry) =>
      _added.isNotEmpty &&
      entry >= 0 &&
      entry < _count &&
      _added[entry] != _none;

  /// Entry [entry] was added with Add to Queue: it stays at the end of the
  /// queue, whatever shuffle does.
  bool isLast(int entry) =>
      _added.isNotEmpty &&
      entry >= 0 &&
      entry < _count &&
      _added[entry] == _last;

  /// Clear Queue was used on the song playing, and nothing since: the queue
  /// ends when it does, whatever repeat says. Next ends it too.
  bool get stopsAfterCurrent =>
      _stopAfter != null && _stopAfter == current && !hasNext;

  /// Lifts a Clear Queue's end once it no longer holds: another song is
  /// current, or songs follow the current one again (shuffle on brought
  /// the played ones back, a song was moved after it). Called after every
  /// change of the position or the order (#215's re-review).
  void _syncStop() {
    if (_stopAfter != null && (_stopAfter != current || hasNext)) {
      _stopAfter = null;
    }
  }

  /// Some entry is the owner's ([isAdded]).
  bool get hasAdded => _added.isNotEmpty;

  /// `pq_clear`: empty the queue; the shuffle and repeat modes are kept.
  void clear() {
    _count = 0;
    _pos = 0;
    _wrapFirst = null;
    _range = false;
    _added.clear();
    _stopAfter = null;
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
    _setShuffle(mode);
    _syncStop();
  }

  void _setShuffle(ShuffleMode mode) {
    final was = _shuffle != ShuffleMode.off;
    _shuffle = mode;
    _wrapFirst = null;
    final on = mode != ShuffleMode.off;
    if (_count == 0 || was == on) return;
    if (hasAdded) {
      _shuffleAround(on);
      return;
    }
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
    if (stopsAfterCurrent) return QueueMove.end;
    if (hasNext) {
      _pos++;
      _syncStop();
      return QueueMove.moved;
    }
    if (_count != 0 && _repeat == RepeatMode.all) return _wrap(_wrapFirst);
    return QueueMove.end;
  }

  /// `pq_auto_next`, the track ended by itself: as [next], except repeat one
  /// answers [QueueMove.restart].
  QueueMove autoNext() {
    if (stopsAfterCurrent) return QueueMove.end;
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
    _stopAfter = null;
    return QueueMove.moved;
  }

  /// `pq_peek_auto`: the entry [autoNext] would play next (the gapless
  /// look-ahead), or null if it would stop. At the end of a repeat-all
  /// shuffled round this fixes the next round's opener.
  int? peekAuto() {
    if (_count == 0 || stopsAfterCurrent) return null;
    if (_repeat == RepeatMode.one) return entryAt(_pos);
    if (hasNext) return entryAt(_pos + 1);
    if (_repeat == RepeatMode.all) {
      if (_shuffle != ShuffleMode.off) {
        final first = _wrapFirst ??= _pickWrapFirst();
        // An added entry before every list entry opens the round itself.
        if (hasAdded && (first == null || _added[_order[0]] != _none)) {
          return _order[0];
        }
        return first;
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
    final mv = _commit(entry);
    _syncStop();
    return mv;
  }

  QueueMove _commit(int entry) {
    if (_count == 0 || entry < 0 || entry >= _count) return QueueMove.end;
    if (entryAt(_pos) == entry) return QueueMove.restart;
    if (hasAdded) return _commitAround(entry);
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
    added: hasAdded
        ? List.unmodifiable([
            for (var e = 0; e < _count; e++)
              if (_added[e] != _none) e,
          ])
        : const [],
    last: hasAdded
        ? List.unmodifiable([
            for (var e = 0; e < _count; e++)
              if (_added[e] == _last) e,
          ])
        : const [],
    stopAfter: _stopAfter,
  );

  /// Makes this queue [s] (from [export]). False, and nothing changed, when
  /// [s] does not hold together: a position outside the queue, a list
  /// queue's order that is not a permutation of its entries, a range queue
  /// too long, a next-round opener that is not an entry, or added entries
  /// that are not entries of a list queue.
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
    final added = s.added;
    if (added.isNotEmpty && s.range) return false;
    if (added.any((e) => e < 0 || e >= n)) return false;
    if (s.last.any((e) => !added.contains(e))) return false;
    final stop = s.stopAfter;
    if (stop != null && (stop < 0 || stop >= n)) return false;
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
    _added.clear();
    if (added.isNotEmpty) {
      _added.addAll(List<int>.filled(n, _none));
      for (final e in added) {
        _added[e] = _placed;
      }
      for (final e in s.last) {
        _added[e] = _last;
      }
    }
    _stopAfter = stop;
    _syncStop();
    return true;
  }

  /* ---- the app's edits (decision 22; not in the C) ---- */

  /// The slot entry [entry] plays at; null when it is not an entry.
  int? slotOf(int entry) {
    if (entry < 0 || entry >= _count) return null;
    if (!_range) return _order.indexOf(entry);
    if (_shuffle == ShuffleMode.off) return entry;
    final s = feistelPermute(entry, _count, _libKey, inverse: true) - _libRot;
    return s < 0 ? s + _count : s;
  }

  /// Play Next (at slot [position] + 1) and Add to Queue (at slot
  /// [length], with [last]: kept at the end): [count] new entries,
  /// numbered from [length] on, marked as the owner's, played from [slot]
  /// on in the order given. The current entry stays current; a Clear
  /// Queue's end ([stopsAfterCurrent]) is lifted, since there is more to
  /// play. Returns the first new entry; null, and nothing changed, for an
  /// empty queue, no entries or a slot outside 0 to [length].
  int? insertAt(int slot, int count, {bool last = false}) {
    if (_count == 0 || count <= 0 || slot < 0 || slot > _count) return null;
    _toList();
    _markable();
    _stopAfter = null;
    final first = _count;
    _order.insertAll(slot, [for (var i = 0; i < count; i++) first + i]);
    _added.addAll(List<int>.filled(count, last ? _last : _placed));
    _count += count;
    if (slot <= _pos) _pos += count;
    _wrapFirst = null;
    return first;
  }

  /// Move: the entry at slot [from] ends up at slot [to], marked as the
  /// owner's; the current entry stays current wherever it moves. False, and
  /// nothing changed, for a slot outside the queue; moving an entry to its
  /// own slot changes nothing.
  bool moveSlot(int from, int to) {
    if (from < 0 || from >= _count || to < 0 || to >= _count) return false;
    if (from == to) return true;
    _toList();
    _markable();
    final e = _order.removeAt(from);
    _order.insert(to, e);
    _added[e] = _placed;
    if (_pos == from) {
      _pos = to;
    } else if (from < _pos && to >= _pos) {
      _pos--;
    } else if (from > _pos && to <= _pos) {
      _pos++;
    }
    _wrapFirst = null;
    _syncStop();
    return true;
  }

  /// Remove the entry at [slot]; later entries are renumbered down. Null
  /// when it was not the current one (the current entry stays current) or
  /// [slot] is outside the queue. The current one moves on as Next's move
  /// does (`pq_next`, the firmware's skip): [QueueMove.moved] when a later
  /// slot followed (it is now current), [QueueMove.wrapped] at the last
  /// slot under repeat all (a new round, reshuffled under shuffle, from its
  /// first slot), else [QueueMove.end]: nothing follows (the queue is left
  /// at its new last slot, or empty).
  QueueMove? removeAt(int slot) {
    if (slot < 0 || slot >= _count) return null;
    final current = slot == _pos;
    final wasLast = !hasNext;
    final stop = stopsAfterCurrent;
    dropEntries({entryAt(slot)!});
    if (!current) return null;
    if (_count == 0) return QueueMove.end;
    if (!wasLast) return QueueMove.moved; // the next slot took its place
    if (_repeat == RepeatMode.all && !stop) {
      return _wrap(null, ended: () => null);
    }
    return QueueMove.end;
  }

  /// Clear Queue: every entry after the current slot is removed; those
  /// before it and the current one stay, and the queue ends when the
  /// current one does, whatever repeat says ([stopsAfterCurrent]; owner, 16
  /// December 2026). Returns the entries removed (their numbers before the
  /// renumbering), ascending.
  List<int> clearAfterCurrent() {
    if (_count == 0) return const [];
    final gone = <int>{for (var s = _pos + 1; s < _count; s++) entryAt(s)!};
    dropEntries(gone);
    _stopAfter = current;
    return gone.toList()..sort();
  }

  /// Removes [entries] from the queue (the app's edits, and a restored
  /// queue some of whose songs have gone), renumbering the rest down in
  /// order. The current entry stays current when it stays; when it goes,
  /// the entry that takes its slot is current (the new last one at the
  /// end). The play order of the rest is kept; a range queue becomes a list
  /// queue.
  void dropEntries(Set<int> entries) {
    final gone = {
      for (final e in entries)
        if (e >= 0 && e < _count) e,
    };
    if (gone.isEmpty) return;
    _toList();
    var before = 0; // slots before the current one that go
    for (var s = 0; s < _pos; s++) {
      if (gone.contains(_order[s])) before++;
    }
    final shift = List<int>.filled(_count, 0);
    var dropped = 0;
    for (var e = 0; e < _count; e++) {
      shift[e] = dropped;
      if (gone.contains(e)) dropped++;
    }
    final order = [
      for (final e in _order)
        if (!gone.contains(e)) e - shift[e],
    ];
    if (_added.isNotEmpty) {
      final marks = [
        for (var e = 0; e < _count; e++)
          if (!gone.contains(e)) _added[e],
      ];
      _added.clear();
      if (marks.any((m) => m != _none)) _added.addAll(marks);
    }
    final stop = _stopAfter;
    _stopAfter = stop == null || gone.contains(stop)
        ? null
        : stop - shift[stop];
    _order
      ..clear()
      ..addAll(order);
    _count = order.length;
    _wrapFirst = null;
    if (_count == 0) {
      clear();
      return;
    }
    _pos -= before;
    if (_pos >= _count) _pos = _count - 1;
    _syncStop();
  }

  /// Makes slot [slot] current (a restored queue's song), with no
  /// next-round opener. False for a slot outside the queue.
  bool moveTo(int slot) {
    if (slot < 0 || slot >= _count) return false;
    _pos = slot;
    _wrapFirst = null;
    _syncStop();
    return true;
  }

  /// A range queue is written out as a list queue in the same play order
  /// (the first edit); the range key and rotation are kept, as the C keeps
  /// them when a list is built.
  void _toList() {
    if (!_range) return;
    final order = [for (var s = 0; s < _count; s++) entryAt(s)!];
    _range = false;
    _order
      ..clear()
      ..addAll(order);
  }

  /// Gives every entry a mark (none added yet).
  void _markable() {
    if (_added.length != _count) {
      _added
        ..clear()
        ..addAll(List<int>.filled(_count, _none));
    }
  }

  /// The play order split into the list's entries (in play order) and the
  /// added ones with their anchors: the index in the list's play order of
  /// the list entry just before it (-1: before every list entry).
  (List<int>, List<(int, int, int)>) _split() {
    final list = <int>[];
    final added = <(int, int, int)>[]; // (entry, anchor, slot)
    for (var s = 0; s < _count; s++) {
      final e = _order[s];
      if (_added[e] != _none) {
        added.add((e, list.length - 1, s));
      } else {
        list.add(e);
      }
    }
    return (list, added);
  }

  /// The play order from the list's new order [list] and the added entries
  /// at their anchors: each anchor's entries in the order they had. Those
  /// added with Add to Queue and still to come (after slot [playedTo] of
  /// the old order) go after every list entry, last of all, in the order
  /// they had; one playing or played keeps its anchor as any other (moved
  /// to the end it would play again, or put a song added with Play Next
  /// after it before it: #215's re-review).
  void _merge(
    List<int> list,
    List<(int, int, int)> added, {
    required int playedTo,
  }) {
    final end = list.length - 1;
    bool last(int e, int slot) => _added[e] == _last && slot > playedTo;
    added = [
      for (final (e, anchor, slot) in added)
        (e, last(e, slot) ? end : anchor, slot),
    ];
    final lastOnes = {
      for (final (e, _, slot) in added)
        if (last(e, slot)) e,
    };
    int key(int e) => lastOnes.contains(e) ? 1 : 0;
    added.sort((a, b) {
      var by = a.$2.compareTo(b.$2);
      if (by == 0) by = key(a.$1).compareTo(key(b.$1));
      return by != 0 ? by : a.$3.compareTo(b.$3);
    });
    _order.clear();
    var k = 0;
    for (var l = -1; l < list.length; l++) {
      if (l >= 0) _order.add(list[l]);
      while (k < added.length && added[k].$2 <= l) {
        _order.add(added[k++].$1);
      }
    }
    while (k < added.length) {
      _order.add(added[k++].$1);
    }
  }

  /// The list's entries in list order (entry order).
  List<int> _listEntries() => [
    for (var e = 0; e < _count; e++)
      if (_added[e] == _none) e,
  ];

  /// `shuffle_from` over the list's entries only: [first], then the rest of
  /// [entries] (in list order) in a Fisher-Yates permutation, drawn as the C
  /// draws it. With every entry a list entry it is `shuffle_from` exactly.
  List<int> _shuffledFrom(int first, List<int> entries) {
    final out = [first, ...entries.where((e) => e != first)];
    for (var i = out.length - 1; i >= 2; i--) {
      final j = 1 + _rng.below(i);
      final t = out[i];
      out[i] = out[j];
      out[j] = t;
    }
    return out;
  }

  /// Shuffle on or off with added entries (decision 22): the list's entries
  /// are reshuffled from the song playing (or from the list song before it,
  /// when an added one plays) or put back in list order; each added entry
  /// keeps its distance from the song playing, in list songs, clamped to
  /// the queue's ends.
  void _shuffleAround(bool on) {
    final cur = _order[_pos];
    final (list, added) = _split();
    final m = list.length;
    // The list song playing, or the one before the added song playing.
    final ref = _added[cur] != _none
        ? added.firstWhere((a) => a.$1 == cur).$2
        : list.indexOf(cur);
    final refEntry = ref >= 0 ? list[ref] : null;
    final entries = _listEntries();
    final List<int> next;
    final int ref2;
    if (on) {
      if (refEntry != null) {
        next = _shuffledFrom(refEntry, entries);
        ref2 = 0;
      } else {
        next = m == 0
            ? const []
            : _shuffledFrom(entries[_rng.below(m)], entries);
        ref2 = -1;
      }
    } else {
      next = entries;
      ref2 = refEntry == null ? -1 : next.indexOf(refEntry);
    }
    final kept = [
      for (final (e, anchor, slot) in added)
        (e, (ref2 + anchor - ref).clamp(-1, m - 1), slot),
    ];
    _merge(next, kept, playedTo: _pos);
    _pos = _order.indexOf(cur);
    _wrapFirst = null;
  }

  /// `pq_commit` with added entries: the planned move, or a jump to the
  /// entry; at the end of the round, the wrap that opens with it.
  QueueMove _commitAround(int entry) {
    if (hasNext && _order[_pos + 1] == entry) {
      _pos++;
      _wrapFirst = null;
      return QueueMove.moved;
    }
    if (hasNext) {
      _pos = _order.indexOf(entry);
      _wrapFirst = null;
      return QueueMove.moved;
    }
    if (_shuffle != ShuffleMode.off) {
      _wrap(_added[entry] != _none ? _wrapFirst : entry);
      // The engine's opener is current, wherever the new round put it (an
      // added entry opening the round, or the plan made before an edit).
      _pos = _order.indexOf(entry);
      return QueueMove.wrapped;
    }
    _pos = _order.indexOf(entry);
    _wrapFirst = null;
    return QueueMove.wrapped;
  }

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
  ///
  /// With added entries (decision 22) it is a list entry: anything but the
  /// one that just ended when there is a choice; null when the queue has no
  /// list entry. [ended] gives the entry that just ended when it is not the
  /// one at the position (null: none, it was removed).
  int? _pickWrapFirst({int? Function()? ended}) {
    final last = ended != null
        ? ended()
        : _range
        ? _rangeEntryOfSlot(_pos)
        : _order[_pos];
    if (hasAdded) {
      final list = _listEntries();
      if (list.isEmpty) return null;
      final at = last == null ? -1 : list.indexOf(last);
      if (at < 0) {
        return list.length < 2 ? list[0] : list[_rng.below(list.length)];
      }
      if (list.length < 2) return last;
      final r = _rng.below(list.length - 1);
      return list[r >= at ? r + 1 : r];
    }
    if (last == null) return _count < 2 ? 0 : _rng.below(_count);
    if (_count < 2) return last;
    final r = _rng.below(_count - 1);
    return r >= last ? r + 1 : r;
  }

  /// `wrap`: a new round. Shuffled, [forced] (or a pick that is not the
  /// entry that just ended) opens it; unshuffled it is list order again.
  ///
  /// With added entries (decision 22) only the list's entries are
  /// reshuffled; each added entry keeps its anchor, so it plays at the same
  /// point of the new round. [ended] as for [_pickWrapFirst].
  QueueMove _wrap(int? forced, {int? Function()? ended}) {
    if (_shuffle != ShuffleMode.off) {
      final first = forced ?? _pickWrapFirst(ended: ended);
      if (hasAdded) {
        final (_, added) = _split();
        _merge(
          first == null ? const [] : _shuffledFrom(first, _listEntries()),
          added,
          playedTo: -1, // a new round: all of it is still to come
        );
        _pos = 0;
        _wrapFirst = null;
      } else if (_range) {
        _rangeShuffleFrom(first!);
      } else {
        _shuffleFrom(first!);
      }
    } else {
      _pos = 0;
      _wrapFirst = null;
    }
    _syncStop();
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
