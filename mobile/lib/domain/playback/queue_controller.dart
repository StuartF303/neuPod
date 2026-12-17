// SPDX-License-Identifier: MPL-2.0

/// The queue controller: the firmware's player (`app/runtime/player.c`) on
/// top of the [Player] port. It owns a [QueueSession] (the queue rules) and
/// drives the player with what the session decides; what the engine does by
/// itself (the end of a track, a gapless advance, a repeat-all wrap, the
/// lock screen's Next and Previous, an unplayable entry skipped) it follows
/// and hands to the session.
///
/// - **The player holds the play order.** The player's queue is the
///   queue's entries in slot order ([PlayQueue.entryAt]), so the player's
///   index is the queue's position. Turning shuffle on or off mid-queue
///   reorders the player's queue around the song playing (a new queue at
///   the same place: the contract has no reorder, so there may be a short
///   gap at the toggle).
/// - **Saved modes.** Shuffle and repeat are saved settings applied to every
///   new queue (`player_play_*`); gapless is a saved setting the engine
///   applies (`player_gapless_enabled`, default on). Shuffle Songs shuffles
///   from a random start without changing the setting.
/// - **The next round.** Under shuffle and repeat all the next round's
///   order is made by the queue's own rules on a copy (the wrap's
///   `pick_wrap_first` and `shuffle_from`) and handed over with
///   [Player.setNextRound] after every new queue, reorder, round change and
///   mode change, again when it is refused. At the wrap the queue takes that
///   round, whichever side wraps (the engine, or the controller after a
///   track that ended or a Next).
/// - **The end of the queue** (Next on the last song without repeat all, the
///   last song ending without repeat): the queue is dropped, the resume
///   record cleared, and the player emptied, so Now Playing shows
///   "Nothing playing" (`go_idle`, `rs_queue_clear`).
/// - **Previous** uses the session's whole-seconds rule (restart from 4.0 s);
///   **seek** the session's (refused with no length, when the track cannot
///   seek or failed; to or past the end is the end of the track).
/// - **Next and Previous start the song playing**, as `begin_track` does on
///   the device, even from pause; a seek keeps the pause.
/// - **Unplayable songs**: exactly one side skips them (decision 0014,
///   `EngineEvent.skipsUnplayable`): the engine, or the Dart player's
///   interim skip. The controller follows the move it makes and does not
///   skip as well. While the song playing shows an error, a seek is refused
///   (the session's `isFailed` rule, given as not seekable).
/// - **Resume** ([launch]): on Android a queue the service kept playing is
///   adopted ([Player.adoptQueue]); otherwise the saved record is restored
///   by [resumePlan] and comes back paused.
/// - With no queue of its own (a player some other code set up), the keys
///   pass straight to the player.
/// - **Queue edits** (spec owner decision 22: [playNext], [addToQueue],
///   [move], [remove], [clearAfterCurrent]) change the session's queue by
///   its rules (`PlayQueue`'s edits) and give the player the same edit, slot
///   for slot ([Player.insert], [Player.removeAt], [Player.move]), so the
///   engine's queue stays the play order and the song playing plays on: the
///   engine's next song is the queue's look-ahead, and it joins gaplessly
///   (the engine re-plans what follows the song playing after an edit). An
///   edit drops the next round handed over (decision 0014), so it is
///   planned and handed over again ([_handPlan]), and the queue is saved,
///   with the owner's marks, for resume. With nothing playing, Play Next
///   and Add to Queue play the songs, as Play does.
/// - **Up Next** ([upNext], [upNextChanges]): the queue in play order, with
///   an id for each entry that stays with it through edits and rounds.
library;

import 'dart:async';

import 'package:neupod/domain/playback/play_queue.dart' as pq;
import 'package:neupod/domain/playback/playback_modes.dart';
import 'package:neupod/domain/playback/player.dart';
import 'package:neupod/domain/playback/player_state.dart';
import 'package:neupod/domain/playback/queue_actions.dart';
import 'package:neupod/domain/playback/queue_item.dart';
import 'package:neupod/domain/playback/queue_session.dart';
import 'package:neupod/domain/playback/resume.dart';

/// The size of [item]'s file in bytes, 0 when unknown.
typedef TrackSize = Future<int> Function(QueueItem item);

/// Where [items]' files are in the library, with its folders
/// ([ResumePlaces], files as [items], null for one not known).
typedef TrackPlaces = Future<ResumePlaces> Function(List<QueueItem> items);

/// A queue edit given up: the engine kept moving on by itself (four
/// times in a row it was no longer where the edit was worked out), so
/// nothing was changed. The screen may say so, or let the owner try again.
final class QueueEditGaveUp implements Exception {
  const QueueEditGaveUp();

  @override
  String toString() =>
      'QueueEditGaveUp: the queue moved on while the edit was made';
}

/// See the library comment.
final class QueueController {
  QueueController({
    required this.player,
    required this.settings,
    required this.resume,
    required this.entropy,
    required this.nowMs,
    this.resolve,
    this.sizeOf,
    this.placesOf,
    this.resumePlaying,
    this.resumeEvery = resumePeriod,
    void Function(String message)? log,
  }) : _log = log ?? _noLog;

  static void _noLog(String message) {}

  /// Where failures that are not thrown are reported (the app's debug log).
  final void Function(String message) _log;

  final Player player;
  final PlaybackSettingsStore settings;
  final ResumeStore resume;

  /// The moment of the user's action, for reseeding the shuffle (the
  /// firmware's tick count).
  final int Function() entropy;

  /// A monotonic clock in milliseconds (the resume rate limit).
  final int Function() nowMs;

  /// Finds saved tracks at launch; without it nothing is restored.
  final ResumeResolver? resolve;

  /// Sizes for the resume record; without it the size is unknown (0).
  final TrackSize? sizeOf;

  /// Where the queue's files are, for the resume record (decision 0017:
  /// finding them again under a new folder identity); without it the
  /// record finds songs by URI only.
  final TrackPlaces? placesOf;

  /// Resume playing (owner decision 23, the firmware's
  /// `player_resume_autoplay`), read when a saved record is restored: true
  /// carries on playing if the record says it was playing
  /// (`storage_service.c`: `player_resume_autoplay() && r.playing`); false,
  /// or without it, the queue comes back paused.
  final Future<bool> Function()? resumePlaying;

  /// While playing, the place is saved this often (`RESUME_PERIOD_MS`): the
  /// engines send no state for the position alone, so without it a phone
  /// that kills the app mid-song would resume where the song started.
  final Duration resumeEvery;

  /// Runs while playing: the periodic resume update.
  Timer? _tick;

  /// One look at the engine's repeat once [repeatSettle] has passed.
  Timer? _repeatRecheck;

  /// The engine's start count at the last state seen.
  int? _startCountSeen;

  /// When repeat was last sent to the engine (null: never). For
  /// [repeatSettle] after it, a different engine report is one of ours
  /// still in flight (several quick taps send several), not a change from a
  /// Bluetooth or system control.
  int? _repeatSentAt;

  /// How long after the last repeat sent the engine's reports are not
  /// taken as its own changes.
  static const repeatSettle = 2000;

  /// How often the timer looks whether a periodic resume update is due, so
  /// one is never later than [resumeEvery] by more than this.
  Duration get _tickEvery => resumeEvery < const Duration(seconds: 5)
      ? resumeEvery
      : const Duration(seconds: 5);

  /// The song start (index, startCount) a seek of the controller's is under
  /// way in, until it has opened (`g_seeking`); null when there is none.
  (int?, int)? _seeking;

  /// The player was opening at the last state seen.
  bool _wasLoading = false;

  final QueueSession _session = QueueSession();
  late final ResumeWrites _writes = ResumeWrites(period: resumeEvery);
  final _modesOut = StreamController<PlaybackModes>.broadcast();

  PlaybackModes _modes = PlaybackModes.defaults;
  Future<void> _chain = Future<void>.value();
  StreamSubscription<PlayerState>? _sub;
  Future<void>? _started;
  bool _disposed = false;
  bool _modesSet = false;

  /// The tracks of the queue, in list order (entry order).
  List<QueueItem> _items = const [];

  /// The Up Next id of each entry, as [_items] (decision 22).
  List<int> _ids = const [];

  /// The next Up Next id to give.
  int _nextId = 0;

  final _upNextOut = StreamController<UpNext>.broadcast();

  /// What the last Up Next was made from: (tracks, play order, position).
  (List<QueueItem>, List<int>, int)? _upNextOf;
  UpNext _upNext = UpNext.empty;

  /// The play order the player holds: entry by player index.
  List<int> _order = const [];

  /// The player's round for [_order].
  int _round = 0;

  /// The next round as planned and handed over: the queue's state at its
  /// start and its order (entries by slot).
  pq.PlayQueueState? _plan;
  List<int>? _planOrder;

  /// A non-null order was handed to the player and not yet used or dropped.
  bool _handed = false;

  /// Repeat and gapless have been given to the player.
  bool _engineModesSet = false;

  /// The resume generation (ties the two parts of the record).
  int _generation = 0;

  /// What the last place record saw, so that only a change is an event.
  (int?, int, bool)? _lastPlace;

  /// The ended state already handled: (round, index, startCount).
  (int, int?, int)? _endedSeen;

  /// File sizes by URI, so a track's is read once.
  final Map<String, int> _sizes = {};

  /// The queue [_places] is for, or is being looked up for: a new queue
  /// (a new [_items]) looks again, so nothing is kept from an old one.
  List<QueueItem>? _placesFor;

  /// Where [_placesFor]'s files are ([placesOf]), once found.
  ResumePlaces? _places;

  /// The saved modes, as last set.
  PlaybackModes get modes => _modes;

  /// Every change of [modes].
  Stream<PlaybackModes> get modeChanges => _modesOut.stream;

  /// The controller holds a queue of its own.
  bool get hasQueue => !_session.queue.isEmpty;

  /// A queue is there, the controller's or one the player holds (set by
  /// other code, or adopted): a record is never restored over it.
  bool get _busy => hasQueue || player.state.queue.isNotEmpty;

  /// The session (tests read its position and modes).
  QueueSession get session => _session;

  /// The queue now, in play order (decision 22's Up Next).
  UpNext get upNext {
    _refreshUpNext();
    return _upNext;
  }

  /// [upNext] now, then every change of it. The changes are listened to
  /// before the first value is taken, so none is lost in between.
  Stream<UpNext> get upNextChanges {
    StreamSubscription<UpNext>? changes;
    late final StreamController<UpNext> out;
    out = StreamController<UpNext>(
      onListen: () {
        changes = _upNextOut.stream.listen(out.add, onDone: out.close);
        out.add(upNext);
      },
      onPause: () => changes?.pause(),
      onResume: () => changes?.resume(),
      onCancel: () => changes?.cancel(),
    );
    return out.stream;
  }

  /// Loads the saved modes and starts following the player. Idempotent;
  /// every command waits for it.
  Future<void> start() => _started ??= _start();

  Future<void> _start() async {
    final saved = await settings.load();
    // A new record never reuses a generation on disk (a pair half cleared
    // by a crash must not match a new half).
    final (q, p) = await resume.load();
    final onDisk = [?q?.generation, ?p?.generation];
    if (onDisk.isNotEmpty) {
      _generation = onDisk.reduce((a, b) => a > b ? a : b) + 1;
    }
    if (_disposed) return;
    // A mode set while the settings were loading wins.
    if (!_modesSet) {
      _modes = saved;
      _modesOut.add(_modes);
    }
    _sub = player.states.listen((_) => _serial(_follow));
  }

  /// At app launch: adopts the queue an engine is still playing (Android's
  /// service outlives the app), or else restores the saved record, paused.
  ///
  /// The library is looked up outside the command queue, so a Play or Next
  /// pressed meanwhile is not held up; one that made a queue wins over the
  /// record.
  Future<void> launch() async {
    await start();
    var settled = false;
    await _serial(() async {
      if (await player.adoptQueue()) {
        await _adopt();
        settled = true;
      } else if (await player.queueEndedWhileAway() case final ended?) {
        final (saved, _) = await resume.load();
        if (saved?.engineQueueId == ended) {
          // Next on the last song ended the saved queue with no Dart
          // running, and the process died before it could say so: end it
          // now (`rs_queue_clear`), rather than bring it back.
          await resume.clear();
          settled = true;
        }
        // Either way the engine forgets the id (another queue's is stale).
        await player.clear();
      }
    });
    if (settled || _disposed) return;
    await restoreSaved();
  }

  /// Looks the saved record up and restores it, paused, unless the
  /// controller has a queue by then. The app calls it again once the
  /// library's first full scan is done, when launch found the library not
  /// ready to look in.
  ///
  /// Never throws: a restore that fails (the player refusing the queue, a
  /// record that cannot be read) is logged and leaves nothing playing, the
  /// record as it was.
  Future<void> restoreSaved() async {
    try {
      await _restoreSaved();
    } on Object catch (e) {
      _log('restore failed: $e');
    }
  }

  Future<void> _restoreSaved() async {
    await start();
    if (_busy || _disposed) return;
    final verdict = await _lookUp();
    if (verdict == null) return;
    await _serial(() async {
      if (_busy) return; // something was played meanwhile
      switch (verdict) {
        case _Found(:final saved):
          // Still the record looked at: launch, or an end of the queue, may
          // have cleared it while the library was looked in.
          final (now, _) = await resume.load();
          if (now?.generation != saved.generation) return;
          await _restore(verdict);
        case _Drop(:final generation):
          // Only the record that was looked at: a queue played meanwhile
          // has saved its own.
          final (q, p) = await resume.load();
          if (q?.generation == generation || p?.generation == generation) {
            await resume.clear();
          }
      }
    });
  }

  Future<void> dispose() async {
    _disposed = true;
    _tick?.cancel();
    _tick = null;
    _repeatRecheck?.cancel();
    _repeatRecheck = null;
    await _sub?.cancel();
    _sub = null;
    await _modesOut.close();
    await _upNextOut.close();
  }

  // ---- commands ------------------------------------------------------------

  /// Plays [items] (a list's playable songs, in its order) from [start]: a
  /// new queue with the saved shuffle and repeat (`player_play_library`).
  Future<void> play(List<QueueItem> items, int start) =>
      _command(() => _newQueue(items, start: start));

  /// Shuffle Songs: [items] shuffled from a random start, whatever the
  /// shuffle setting says, without changing it.
  Future<void> shuffleSongs(List<QueueItem> items) =>
      _command(() => _newQueue(items, shuffleSongs: true));

  /// Next (`player_next`).
  Future<void> next() => _command(() async {
    if (!hasQueue) return player.skipToNext();
    // At the end of a shuffled round the session's own wrap makes the round
    // that was planned and handed over (the plan is that wrap, made on a
    // copy from the same state).
    final step = _session.next();
    if (step is EndOfQueue) return _endOfQueue();
    if (step is StartEntry) {
      await _startSlot(wrapped: step.reason == StartReason.wrap);
    }
  });

  /// Previous (`player_prev`): back a song, or the same one again from 4.0 s
  /// (whole seconds), or on the first song.
  Future<void> previous() => _command(() async {
    if (!hasQueue) return player.skipToPrevious();
    final elapsed = await player.positions().first;
    final step = _session.previous(elapsed);
    if (step != null) await _startSlot();
  });

  /// A seek from the wheel's seek mode (`player_seek`). False when refused.
  Future<bool> seek(Duration to) async {
    var ok = false;
    await _command(() async {
      if (!hasQueue) {
        await player.seek(to);
        ok = true;
        return;
      }
      final s = player.state;
      final length = s.duration;
      // Playing or paused, and not failed (`player_seek`, the session's
      // isFailed): the error is the engine's to act on (see the library
      // comment), so it reaches the session as a track that cannot seek.
      // A seek of ours still opening may be followed by another
      // (`g_seeking && PLAYER_OPENING`).
      final seekable =
          s.error == null &&
          (s.status == PlaybackStatus.ready ||
              (_seeking == (s.index, s.startCount) &&
                  s.status == PlaybackStatus.loading));
      if (seekable && length != null && length > Duration.zero) {
        if (to >= length) {
          ok = true;
          return _trackOver(); // as if it had played out
        }
      }
      final step = _session.seek(to, length, seekable: seekable);
      if (step is SeekWithinTrack) {
        ok = true;
        _seeking = (s.index, s.startCount);
        await player.seek(step.to);
        await _savePlace(force: true, position: step.to);
      }
    });
    return ok;
  }

  /// Play, or pause.
  Future<void> playPause() => _command(() async {
    if (player.state.current == null) return;
    await (player.state.playWhenReady ? player.pause() : player.play());
  });

  /// Shuffle on or off (`player_set_shuffle`): saved, and applied to the
  /// queue playing, the song playing staying current.
  Future<void> setShuffle(bool on) {
    _setModes(_modes.copyWith(shuffle: on));
    return _command(() async {
      final mode = on ? pq.ShuffleMode.songs : pq.ShuffleMode.off;
      final q = _session.queue;
      if (q.isEmpty) {
        q.prepare(shuffle: mode, repeat: q.repeat);
        return;
      }
      if (q.shuffle == mode) return;
      _session.setShuffle(mode, entropy: entropy());
      await _reorder();
    });
  }

  /// Repeat off, one or all (`player_set_repeat`): saved, and applied to the
  /// queue playing and the engine.
  Future<void> setRepeat(RepeatMode mode) {
    // From the tap: the engine's reports until it has the new mode, even
    // those taken in before this command runs, are the old one's.
    if (_engineModesSet) _repeatSentAt = nowMs();
    _setModes(_modes.copyWith(repeat: mode));
    return _command(() async {
      final q = _session.queue;
      if (q.isEmpty) {
        q.prepare(shuffle: q.shuffle, repeat: _pqRepeat(mode));
      } else {
        _session.setRepeat(_pqRepeat(mode));
      }
      if (_engineModesSet || hasQueue) {
        await _sendRepeat(_effectiveRepeat);
        _engineModesSet = true;
      }
      if (hasQueue) {
        await _handPlan();
        await _saveQueue();
      }
    });
  }

  /// The device's repeat cycle: Off, One, All, Off.
  Future<void> cycleRepeat() => setRepeat(nextRepeat(_modes.repeat));

  /// Gapless on or off (a saved setting; its Settings row is phase 6).
  Future<void> setGapless(bool on) {
    _setModes(_modes.copyWith(gapless: on));
    return _command(() async {
      if (_engineModesSet || hasQueue) await player.setGapless(on);
    });
  }

  /// Saves where playback is now (the app going to the background).
  Future<void> saveNow() => _command(() => _savePlace(force: true));

  // ---- queue edits (decision 22) -------------------------------------------

  /// Play Next: [items], in this order, right after the song playing in the
  /// play order in use. With no queue, plays them from the first, as
  /// [play] does.
  Future<void> playNext(List<QueueItem> items) =>
      _command(() => _add(items, next: true));

  /// Add to Queue: [items], in this order, at the end of the play order in
  /// use, where they stay whatever shuffle does. With no queue, plays them
  /// from the first, as [play] does.
  Future<void> addToQueue(List<QueueItem> items) =>
      _command(() => _add(items, next: false));

  /// [playNext] of the songs [load] gives, worked out in turn with the
  /// other commands: two quick Play Nexts, or Play Next then Next, keep
  /// their order however long the songs take to load.
  Future<void> playNextFrom(Future<List<QueueItem>> Function() load) =>
      _command(() async => _add(await load(), next: true));

  /// [addToQueue] of the songs [load] gives, as [playNextFrom].
  Future<void> addToQueueFrom(Future<List<QueueItem>> Function() load) =>
      _command(() async => _add(await load(), next: false));

  /// Moves the entry with Up Next id [entryId] to just after the entry
  /// [afterEntryId]; right after the song playing when that is null, is the
  /// song playing, or has already played (the engine moved on while the
  /// owner was moving it: the intent was to play it soon, not to lose it
  /// among the songs played). The owner's from then on. Nothing for an id
  /// not in the queue.
  Future<void> move(int entryId, {int? afterEntryId}) => _command(
    () => _guarded(() async {
      if (!hasQueue) return true;
      final q = _session.queue;
      final from = _slotOfId(entryId);
      if (from == null) return true;
      final pos = q.position;
      final after = afterEntryId == null ? null : _slotOfId(afterEntryId);
      final anchor = after == null || after < pos ? pos : after;
      if (anchor == from) return true;
      // The slot it ends up at once taken out: after the anchor.
      final to = from < anchor ? anchor : anchor + 1;
      if (to == from) return true;
      if (!await player.move(from, to, guard: _guard)) return false;
      q.moveSlot(from, to);
      _order = _playOrder();
      await _edited();
      return true;
    }),
  );

  /// Removes the entry with Up Next id [entryId]. The song playing moves on
  /// as Next does (the firmware's skip; owner, 16 December 2026): the song
  /// after it starts playing, even from pause; under repeat all on the last
  /// song, a new round; on the last song otherwise, the end of the queue.
  Future<void> remove(int entryId) => _command(
    () => _guarded(() async {
      if (!hasQueue) return true;
      final q = _session.queue;
      final slot = _slotOfId(entryId);
      if (slot == null) return true;
      final entry = q.entryAt(slot)!;
      final current = slot == q.position;
      if (!current || q.hasNext) {
        // The player lands where the queue does: on the song that took the
        // removed one's slot, if it was playing (decision 0014's remove).
        if (!await player.removeAt(slot, guard: _guard)) return false;
        _session.remove(slot);
        _dropItems({entry});
        _order = _playOrder();
        if (current && !player.state.playWhenReady) await player.play();
        // A new song from its start, as Next saves it: the player's position
        // may still be the removed song's.
        await _edited(position: current ? Duration.zero : null);
        return true;
      }
      // The song playing is the last one: as Next on it.
      final step = _session.remove(slot);
      if (step is EndOfQueue) {
        await _endOfQueue();
        return true;
      }
      // Repeat all: a new round from its start, given whole (a remove
      // first would leave the engine ended on the song before).
      _dropItems({entry});
      await _setPlayerQueue();
      await _saveQueue();
      if (!player.state.playWhenReady) await player.play();
      await _savePlace(force: true, position: Duration.zero);
      await _handPlan();
      return true;
    }),
  );

  /// Clear Queue: keeps the song playing and removes every entry after it,
  /// at once, without touching the song playing; playback stops when that
  /// song ends, whatever repeat says (owner, 16 December 2026). The engine
  /// is given repeat off until then ([_effectiveRepeat]).
  Future<void> clearAfterCurrent() => _command(
    () => _guarded(() async {
      if (!hasQueue) return true;
      final q = _session.queue;
      final pos = q.position;
      final length = q.length;
      // Repeat off first: the song may end before the saves below are
      // done, and the engine must not repeat or wrap it (#215's re-review).
      // If the edit is refused, the sync after the command gives the saved
      // mode back.
      if (_engineModesSet) await _sendRepeat(RepeatMode.off);
      // Guarded even with nothing after the song (an empty range): an
      // engine that has just wrapped is not on the song the owner cleared.
      if (!await player.removeRange(pos + 1, length, guard: _guard)) {
        return false;
      }
      _dropItems(q.clearAfterCurrent().toSet());
      _order = _playOrder();
      await _edited();
      return true;
    }),
  );

  Future<void> _add(List<QueueItem> items, {required bool next}) async {
    if (items.isEmpty) return;
    await _guarded(() async {
      if (!hasQueue) {
        await _newQueue(items);
        return true;
      }
      final q = _session.queue;
      final slot = next ? q.position + 1 : q.length;
      if (!await player.insert(slot, items, guard: _guard)) return false;
      q.insertAt(slot, items.length, last: !next);
      _items = List.unmodifiable([..._items, ...items]);
      _ids = List.unmodifiable([..._ids, for (final _ in items) _nextId++]);
      _order = _playOrder();
      await _edited();
      return true;
    });
  }

  /// Where the edits expect the engine to be: at the queue's position (the
  /// player's index) in the round last followed.
  QueueGuard get _guard => QueueGuard(_session.queue.position, _round);

  /// Runs [edit] (with a queue) until the engine takes it: an edit the
  /// engine refuses has seen it move on by itself (an advance or a wrap
  /// not followed yet), so what it did is taken in ([_follow]) and the edit
  /// is worked out again on the queue as it now is. [edit] changes the
  /// queue only once the player has taken its part, and answers false when
  /// the player refused it. Given up, and logged, after [_editAttempts].
  ///
  /// Throws [QueueEditGaveUp] when given up, so the caller (the screen that
  /// asked) knows the edit was not made.
  Future<void> _guarded(Future<bool> Function() edit) async {
    for (var attempt = 0; attempt < _editAttempts; attempt++) {
      if (attempt > 0) await _follow();
      if (!hasQueue && attempt > 0) return;
      if (await edit()) return;
    }
    _log('a queue edit was given up: the engine kept moving on');
    throw const QueueEditGaveUp();
  }

  static const _editAttempts = 4;

  /// After an edit: the queue saved (the engine's queue id, the marks),
  /// the place (the song's entry number may have changed), and the next
  /// round handed over again (the edit dropped it).
  Future<void> _edited({Duration? position}) async {
    await _saveQueue();
    await _savePlace(force: true, position: position);
    await _handPlan();
  }

  /// The slot of the entry with Up Next id [id].
  int? _slotOfId(int id) {
    final entry = _ids.indexOf(id);
    if (entry < 0) return null;
    return _session.queue.slotOf(entry);
  }

  /// Drops [entries]' tracks and ids, as the queue renumbered them.
  void _dropItems(Set<int> entries) {
    _items = List.unmodifiable([
      for (final (e, item) in _items.indexed)
        if (!entries.contains(e)) item,
    ]);
    _ids = List.unmodifiable([
      for (final (e, id) in _ids.indexed)
        if (!entries.contains(e)) id,
    ]);
  }

  /// The session queue's play order, entry by slot.
  List<int> _playOrder() {
    final q = _session.queue;
    return List.unmodifiable([
      for (var s = 0; s < q.length; s++) q.entryAt(s)!,
    ]);
  }

  /// The tracks of a new queue, with new Up Next ids.
  void _setItems(List<QueueItem> items) {
    _items = List.unmodifiable(items);
    _ids = List.unmodifiable([for (final _ in items) _nextId++]);
  }

  /// Makes [_upNext] what the queue is now, when that has changed.
  void _refreshUpNext() {
    final q = _session.queue;
    final pos = q.position;
    final was = _upNextOf;
    if (was != null &&
        identical(was.$1, _items) &&
        identical(was.$2, _order) &&
        was.$3 == pos) {
      return;
    }
    _upNextOf = (_items, _order, pos);
    if (!hasQueue || _order.length != q.length) {
      _upNext = UpNext.empty;
      return;
    }
    final items = _items, ids = _ids, order = _order;
    final added = List<bool>.unmodifiable([
      for (var e = 0; e < items.length; e++) q.isAdded(e),
    ]);
    _upNext = UpNext(
      (slot) => UpNextEntry(
        id: ids[order[slot]],
        track: items[order[slot]],
        isCurrent: slot == pos,
        added: added[order[slot]],
      ),
      length: order.length,
      current: pos,
    );
  }

  /// Sends Up Next when it changed.
  void _publishUpNext() {
    final before = _upNext;
    _refreshUpNext();
    if (!identical(before, _upNext) && !_upNextOut.isClosed) {
      _upNextOut.add(_upNext);
    }
  }

  // ---- following the player -----------------------------------------------

  /// Takes in what the player did by itself since the last look.
  Future<void> _follow() async {
    if (_disposed) return;
    final s = player.state;
    // The engine's start count dropped: a new engine (Android's service
    // recreated, or a new plugin), not anything done to this one.
    final seen = _startCountSeen;
    final freshEngine = seen != null && s.startCount < seen;
    _startCountSeen = s.startCount;
    // A seek is over once it has opened (loading, then not), or when another
    // song start replaced it.
    final loading = s.status == PlaybackStatus.loading;
    if ((_wasLoading && !loading) || _seeking != (s.index, s.startCount)) {
      _seeking = null;
    }
    _wasLoading = loading;
    if (!hasQueue) {
      _stopTick();
      return;
    }
    final queue = s.queue;
    if (queue.isEmpty) {
      // Emptied without a command from here (every end of the queue here
      // forgets the queue first).
      _forget();
      if (freshEngine) {
        // Android's service was recreated under the live app, and the
        // plugin reports the fresh one: not an end. The record stays, and
        // the queue comes back from it, paused, as at launch.
        unawaited(restoreSaved());
      } else {
        // Cleared on purpose by other code (the player debug screen): the
        // queue is gone, and with it what there was to resume.
        await resume.clear();
      }
      return;
    }
    if (queue.length != _order.length) {
      // Someone else replaced the player's queue: ours is gone (its own
      // queue saves its own record).
      _forget();
      return;
    }
    if (s.round != _round) {
      if (!_wrapped(s)) {
        _forget();
        return;
      }
      await _handPlan();
      await _saveQueue();
      await _savePlace(force: true);
      return;
    }
    final index = s.index;
    if (index == null) return;
    if (queue[index].id != _items[_order[index]].id) {
      _forget(); // not our queue any more
      return;
    }
    if (index != _session.queue.position) _moveTo(index);
    if (s.stopReason == StopReason.nextAtEnd) {
      // Next on the last song reached the engine without us (the lock
      // screen, a headset, Bluetooth, a car): the end of the queue, as
      // `player_next` at PQ_END (`rs_queue_clear`, `go_idle`).
      return _endOfQueue();
    }
    if (s.status == PlaybackStatus.ended) {
      final key = (s.round, s.index, s.startCount);
      if (_endedSeen != key) {
        _endedSeen = key;
        // The last song played out and the engine had nothing to follow
        // (`track_over`): repeat and the wrap, if the engine did not apply
        // them, or the end of the queue.
        return _trackOver();
      }
    }
    // A plain Stop (Bluetooth, a car, a watch, the notification; idle with
    // the queue kept, [StopReason.stop]) is left alone: the queue and the
    // record stay, as `player_stop` keeps the place to resume.
    await _followRepeat(s);
    if (s.isPlaying) {
      _tick ??= Timer.periodic(
        _tickEvery,
        (_) => _serial(() => _savePlace(periodic: true)),
      );
    } else {
      _stopTick();
    }
    await _savePlace();
  }

  /// Gives the engine repeat [mode], noting when ([_followRepeat]).
  Future<void> _sendRepeat(RepeatMode mode) async {
    _repeatSentAt = nowMs();
    _repeatSent = mode;
    await player.setRepeatMode(mode);
  }

  /// The repeat last given to the engine.
  RepeatMode? _repeatSent;

  /// The repeat the engine is to apply: the saved mode, except off while a
  /// Clear Queue's song plays out (`stopsAfterCurrent`; owner, 16 December
  /// 2026): the engine applies repeat by itself, so it must not repeat or
  /// wrap. The saved mode is not changed.
  RepeatMode get _effectiveRepeat =>
      _session.queue.stopsAfterCurrent ? RepeatMode.off : _modes.repeat;

  /// Gives the engine [_effectiveRepeat] when it has another: after every
  /// command and every move followed (a Clear Queue, a song added after
  /// it, Previous off its song, the end of the queue).
  Future<void> _syncEngineRepeat() async {
    if (!_engineModesSet || _disposed) return;
    final want = _effectiveRepeat;
    if (_repeatSent != want) await _sendRepeat(want);
  }

  void _stopTick() {
    _tick?.cancel();
    _tick = null;
  }

  /// Repeat changed on the engine's side (Android's session, from a
  /// Bluetooth or system control): it becomes the saved mode, as if set
  /// here. Within [repeatSettle] of a mode sent from here, any other
  /// report is one of ours still in flight, ignored.
  Future<void> _followRepeat(PlayerState s) async {
    final engine = s.repeatMode;
    if (!_engineModesSet || engine == _effectiveRepeat) return;
    final sent = _repeatSentAt;
    if (sent != null && nowMs() - sent < repeatSettle) {
      // Look again once the window has passed, so an engine change made
      // inside it is not left waiting for the next state.
      _repeatRecheck?.cancel();
      _repeatRecheck = Timer(
        Duration(milliseconds: repeatSettle - (nowMs() - sent)),
        () => _serial(() async {
          if (hasQueue) await _followRepeat(player.state);
        }),
      );
      return;
    }
    _setModes(_modes.copyWith(repeat: engine));
    _session.setRepeat(_pqRepeat(engine));
    // While a Clear Queue's song plays out the engine stays off; the change
    // is kept as the saved mode for afterwards.
    _repeatSent = engine;
    await _syncEngineRepeat();
    await _handPlan();
    await _saveQueue();
  }

  /// The player's index moved by itself within the round: an automatic or
  /// gapless advance, the lock screen's Next or Previous, a skip.
  void _moveTo(int index) {
    final q = _session.queue;
    if (index == q.position + 1) {
      _session.gaplessAdvanced(_order[index]);
    } else {
      // Step by step, as the device would; a step that does not move (the
      // queue says it ends there) stops it rather than looping for ever.
      while (q.position > index && !q.isEmpty) {
        final at = q.position;
        _session.previous(Duration.zero);
        if (q.position == at) break;
      }
      while (q.position < index && !q.isEmpty) {
        final at = q.position;
        if (q.stopsAfterCurrent) break;
        _session.next();
        if (q.position == at) break;
      }
    }
  }

  /// The engine wrapped (its round moved): into the round handed over, or
  /// in the same order (none was taken). Told apart by the order the
  /// player now holds, so a hand-over that crossed the wrap cannot mislead
  /// it. False when the order is neither: the queue is no longer ours.
  bool _wrapped(PlayerState s) {
    final index = s.index ?? 0;
    final plan = _plan;
    final planOrder = _planOrder;
    final queue = s.queue;
    bool holds(List<int> order) {
      if (order.length != queue.length) return false;
      for (var k = 0; k < order.length; k++) {
        if (queue[k].id != _items[order[k]].id) return false;
      }
      return true;
    }

    if (plan != null && planOrder != null && holds(planOrder)) {
      _session.queue.import(plan.at(index));
      _order = planOrder;
    } else if (holds(_order)) {
      _session.queue.import(_session.queue.export().at(index));
    } else {
      return false;
    }
    _round = s.round;
    _handed = false;
    _plan = null;
    _planOrder = null;
    return true;
  }

  /// `track_over`: the song ended (or a seek went to its end) and nothing
  /// followed.
  Future<void> _trackOver() async {
    final step = _session.trackEnded();
    if (step is EndOfQueue) return _endOfQueue();
    if (step is StartEntry) {
      await _startSlot(wrapped: step.reason == StartReason.wrap, play: true);
    }
  }

  // ---- driving the player -------------------------------------------------

  Future<void> _newQueue(
    List<QueueItem> items, {
    int start = 0,
    bool shuffleSongs = false,
  }) async {
    if (items.isEmpty) return;
    final step = _session.playRange(
      items.length,
      shuffleSongs ? null : start,
      shuffle: _modes.shuffle ? pq.ShuffleMode.songs : pq.ShuffleMode.off,
      repeat: _pqRepeat(_modes.repeat),
      entropy: entropy(),
      shuffleSongs: shuffleSongs,
    );
    if (step == null) return;
    _setItems(items);
    await _setPlayerQueue();
    // The record next, naming the engine's new queue: nothing below needs
    // to come first, and a death before it would leave the old queue's id.
    _generation++;
    await _saveQueue();
    await player.play();
    await _syncEngineModes();
    await _savePlace(force: true, position: Duration.zero);
    await _handPlan();
  }

  /// Starts the queue's current slot from its top: a jump within the
  /// player's order, or, after a wrap that reordered, the new round.
  Future<void> _startSlot({bool wrapped = false, bool play = true}) async {
    final q = _session.queue;
    if (wrapped && !_sameOrder()) {
      await _setPlayerQueue();
      await _saveQueue(); // the new queue's id, before anything else
      await _handPlan();
    } else {
      await player.skipTo(q.position);
    }
    if (play && !player.state.playWhenReady) await player.play();
    await _savePlace(force: true, position: Duration.zero);
  }

  /// The queue's order changed around the song playing (shuffle on or off):
  /// the player takes it, at the same place, and the queue is saved (with
  /// the engine's new queue id, when it took a new queue).
  Future<void> _reorder() async {
    if (!_sameOrder()) {
      final position = await player.positions().first;
      await _setPlayerQueue(position: position);
    }
    await _saveQueue();
    await _handPlan();
  }

  bool _sameOrder() {
    final q = _session.queue;
    if (_order.length != q.length) return false;
    for (var s = 0; s < _order.length; s++) {
      if (_order[s] != q.entryAt(s)) return false;
    }
    return true;
  }

  /// Gives the player the queue in play order, at the current slot.
  Future<void> _setPlayerQueue({Duration position = Duration.zero}) async {
    final q = _session.queue;
    _order = List.unmodifiable([
      for (var s = 0; s < q.length; s++) q.entryAt(s)!,
    ]);
    _round = 0;
    _plan = null;
    _planOrder = null;
    _handed = false;
    _endedSeen = null;
    await player.setQueue(
      [for (final e in _order) _items[e]],
      startIndex: q.position,
      startPosition: position,
    );
  }

  Future<void> _syncEngineModes() async {
    if (_engineModesSet) return;
    _engineModesSet = true;
    await _sendRepeat(_effectiveRepeat);
    await player.setGapless(_modes.gapless);
  }

  /// Plans the next round and hands it over (shuffled repeat all), or takes
  /// a handed one back when there is no longer one to plan.
  Future<void> _handPlan() async {
    final q = _session.queue;
    if (q.isEmpty) return;
    if (q.repeat != pq.RepeatMode.all ||
        q.shuffle == pq.ShuffleMode.off ||
        q.stopsAfterCurrent) {
      _plan = null;
      _planOrder = null;
      if (_handed) {
        _handed = false;
        await player.setNextRound(null);
      }
      return;
    }
    // The wrap, made on a copy by the queue's own rules: from the last slot,
    // a new round that does not open with the song that just ended.
    final now = q.export();
    final copy = pq.PlayQueue();
    if (!copy.import(now.at(now.length - 1))) return;
    copy.next();
    final plan = copy.export();
    final order = [for (var s = 0; s < copy.length; s++) copy.entryAt(s)!];
    final slotOf = List<int>.filled(_order.length, 0);
    for (final (slot, entry) in _order.indexed) {
      slotOf[entry] = slot;
    }
    _plan = plan;
    _planOrder = List.unmodifiable(order);
    _handed = false;
    for (var attempt = 0; attempt < 3; attempt++) {
      final round = _round;
      final taken = await player.setNextRound([
        for (final e in order) slotOf[e],
      ]);
      if (taken) {
        _handed = true;
        return;
      }
      // Refused: the round moved on (the wrap is followed, and planned
      // again, from its state change) or the queue changed meanwhile.
      if (player.state.round != round || _round != round) return;
    }
  }

  Future<void> _endOfQueue() async {
    _forget();
    // The record first: if the process dies in between, nothing comes back.
    await resume.clear();
    await player.clear();
  }

  void _forget() {
    _stopTick();
    _session.queue.clear();
    _items = const [];
    _ids = const [];
    _order = const [];
    _round = 0;
    _plan = null;
    _planOrder = null;
    _handed = false;
    _lastPlace = null;
    _endedSeen = null;
  }

  // ---- resume -------------------------------------------------------------

  /// Stores the queue at once, with where its files are when that is
  /// known for this queue; otherwise looks it up afterwards, outside the
  /// command queue, and stores the queue again ([_lookUpPlaces]), so that a
  /// Next or Pause right after a Play never waits for the library.
  Future<void> _saveQueue() async {
    final q = _session.queue;
    if (q.isEmpty) return;
    final items = _items;
    await resume.saveQueue(
      ResumeQueue(
        generation: _generation,
        trackIds: [for (final i in items) i.id],
        uris: [for (final i in items) i.uri],
        state: q.export(),
        engineQueueId: player.queueId,
        places: identical(_placesFor, items) ? _places : null,
      ),
    );
    _lookUpPlaces(items);
  }

  /// Looks up where [items]' files are, once per queue, and stores the
  /// queue again with them if it is still the queue. A lookup that fails
  /// leaves the record finding its songs by URI only.
  void _lookUpPlaces(List<QueueItem> items) {
    final find = placesOf;
    if (find == null || identical(_placesFor, items)) return;
    _placesFor = items;
    _places = null;
    unawaited(() async {
      try {
        final found = await find(items);
        if (!identical(_placesFor, items) ||
            found.files.length != items.length) {
          return;
        }
        _places = found;
        await _serial(() async {
          if (identical(_items, items)) await _saveQueue();
        });
      } on Object catch (e) {
        _log('where the files are not found for the resume record: $e');
      }
    }());
  }

  /// Stores the place: at once for an event (a track start, play or pause,
  /// a seek, [force]); a [periodic] update (the timer, while playing) only
  /// when the last store is [resumeEvery] old, with the position the player
  /// extrapolates.
  Future<void> _savePlace({
    bool force = false,
    bool periodic = false,
    Duration? position,
  }) async {
    final q = _session.queue;
    final entry = q.current;
    if (entry == null) return;
    final s = player.state;
    final key = (s.index, s.startCount, s.playWhenReady);
    final event = force || key != _lastPlace;
    final now = nowMs();
    if (!event && !(periodic && s.isPlaying && _writes.periodicDue(now))) {
      return;
    }
    _lastPlace = key;
    final item = _items[entry];
    final size = _sizes[item.uri] ??= await sizeOf?.call(item) ?? 0;
    final at = position ?? await player.positions().first;
    _writes.stored(now);
    await resume.savePlace(
      ResumePlace(
        generation: _generation,
        entry: entry,
        trackId: item.id,
        uri: item.uri,
        size: size,
        position: at,
        playing: s.playWhenReady,
      ),
    );
  }

  /// The engine kept a queue (Android's service lived on): it becomes the
  /// controller's. The saved record gives back the queue's state when it is
  /// the same queue; otherwise the order the engine has is taken as the
  /// list order.
  Future<void> _adopt() async {
    final s = player.state;
    if (s.stopReason == StopReason.nextAtEnd) {
      // Next on the last song ended the queue while no Dart was running
      // (Android's service lives on): end it now, as the device did.
      return _endOfQueue();
    }
    final queue = s.queue;
    final index = s.index ?? 0;
    final (saved, _) = await resume.load();
    final state = saved?.state;
    final copy = pq.PlayQueue();
    var restored = false;
    if (saved != null &&
        state != null &&
        saved.uris.length == queue.length &&
        copy.import(state)) {
      var same = true;
      for (var slot = 0; slot < copy.length && same; slot++) {
        same = saved.uris[copy.entryAt(slot)!] == queue[slot].uri;
      }
      if (same) {
        _session.queue.import(state.at(index));
        final items = List<QueueItem?>.filled(copy.length, null);
        for (var slot = 0; slot < copy.length; slot++) {
          items[copy.entryAt(slot)!] = queue[slot];
        }
        _setItems(items.cast<QueueItem>());
        _generation = saved.generation;
        restored = true;
      }
    }
    if (!restored) {
      _session.queue.import(
        pq.PlayQueueState(
          length: queue.length,
          range: false,
          position: index,
          shuffle: _modes.shuffle ? pq.ShuffleMode.songs : pq.ShuffleMode.off,
          repeat: _pqRepeat(_modes.repeat),
          rng: entropy(),
          order: List<int>.generate(queue.length, (i) => i),
        ),
      );
      _setItems(queue);
      _generation++;
    }
    _order = List.unmodifiable([
      for (var slot = 0; slot < queue.length; slot++)
        _session.queue.entryAt(slot)!,
    ]);
    _round = s.round;
    await _sendRepeat(_effectiveRepeat);
    await player.setGapless(_modes.gapless);
    _engineModesSet = true;
    await _saveQueue();
    await _savePlace(force: true);
    await _handPlan();
  }

  /// Reads the record and looks its songs up in the library, outside the
  /// command queue. Null when there is nothing to restore now; the record is
  /// dropped only when it cannot be used (half of a pair, or every song in
  /// it gone from a library that was looked in), never because the library
  /// could not be looked in or songs cannot play for the moment.
  Future<_Verdict?> _lookUp() async {
    final find = resolve;
    if (find == null) return null;
    final (saved, place) = await resume.load();
    if (saved == null || place == null) return null;
    if (place.generation != saved.generation ||
        place.entry >= saved.trackIds.length) {
      return _Drop(place.generation);
    }
    final now = await find(saved.entries);
    if (now == null || now.length != saved.trackIds.length) return null;
    final current = now[place.entry];
    // There but unplayable for now, or not known yet (a folder never listed
    // in full): keep the record, restore later.
    if (current != null && !current.playable) return null;
    final playable = [for (final t in now) t != null && t.playable ? t : null];
    if (resumePlan(place, playable).kind == ResumePlanKind.nothing) {
      // Songs there but unplayable for now are not gone: keep the record.
      return now.every((t) => t == null) ? _Drop(saved.generation) : null;
    }
    return _Found(saved, place, playable);
  }

  /// Restores the record by `resume_plan`'s rules, paused.
  Future<void> _restore(_Found found) async {
    final _Found(:saved, :place, :now) = found;
    final plan = resumePlan(place, now);
    final left = [
      for (final t in now)
        if (t != null) t.item,
    ];
    final q = _session.queue;
    final everyone = left.length == now.length;
    final state = saved.state;
    var restored = false;
    if (everyone && q.import(state)) {
      // The same queue: its order and modes as they were, at the song.
      final slot = q.slotOf(plan.entry) ?? 0;
      restored = q.import(state.at(slot)) && q.current == plan.entry;
    } else if (state.edited && q.import(state)) {
      // An edited queue some of whose songs have gone (decision 22): the
      // rest as it was, in its order with the owner's marks, rather than a
      // new queue of the list, which would lose the edits.
      q.dropEntries({
        for (final (e, t) in now.indexed)
          if (t == null) e,
      });
      final slot = q.slotOf(plan.entry);
      restored =
          slot != null &&
          q.length == left.length &&
          q.moveTo(slot) &&
          q.current == plan.entry;
    }
    if (!restored) {
      // Songs have gone: a new queue of those left, with the saved modes
      // (`player_resume_folder`), from the song the plan chose.
      final shuffle = _modes.shuffle
          ? pq.ShuffleMode.songs
          : pq.ShuffleMode.off;
      final repeat = _pqRepeat(_modes.repeat);
      final step = state.range
          ? _session.playRange(
              left.length,
              plan.entry,
              shuffle: shuffle,
              repeat: repeat,
              entropy: entropy(),
            )
          : _session.playList(
              left.length,
              plan.entry,
              shuffle: shuffle,
              repeat: repeat,
              entropy: entropy(),
            );
      if (step == null) return;
    }
    _setItems(left);
    try {
      await _setPlayerQueue(position: plan.position);
    } on Object {
      // The player would not take it: no queue here, so that a state the
      // failure brings is not taken for one this controller set.
      _forget();
      rethrow;
    }
    await _syncEngineModes();
    for (final t in now) {
      if (t != null && t.size != 0) _sizes[t.item.uri] = t.size;
    }
    if (_generation <= saved.generation) _generation = saved.generation + 1;
    await _saveQueue();
    await _savePlace(force: true);
    await _handPlan();
    if (place.playing && await (resumePlaying?.call() ?? Future.value(false))) {
      await player.play();
    }
  }

  // ---- plumbing -----------------------------------------------------------

  void _setModes(PlaybackModes next) {
    _modesSet = true;
    if (next == _modes) return;
    _modes = next;
    if (!_modesOut.isClosed) _modesOut.add(next);
    unawaited(settings.save(next));
  }

  /// Runs [action] after everything before it, once started, having first
  /// taken in what the player did meanwhile (a handoff or a skip is
  /// delivered to the session before a key press is passed on).
  Future<void> _command(Future<void> Function() action) async {
    await start();
    return _serial(() async {
      await _follow();
      await action();
    });
  }

  Future<void> _serial(Future<void> Function() action) {
    final next = _chain.then((_) async {
      if (_disposed) return;
      try {
        await action();
      } finally {
        // Also after an action that threw (an edit given up, a platform
        // error): the engine gets the repeat it is to apply (a Clear Queue
        // sends off first, and is then refused). A failure here does not
        // hide the action's own.
        try {
          await _syncEngineRepeat();
        } on Object catch (e) {
          _log('repeat not given to the engine: $e');
        }
        if (!_disposed) _publishUpNext();
      }
    });
    // One failure does not stop the commands after it.
    _chain = next.catchError((Object _) {});
    return next;
  }

  static pq.RepeatMode _pqRepeat(RepeatMode m) => switch (m) {
    RepeatMode.off => pq.RepeatMode.off,
    RepeatMode.one => pq.RepeatMode.one,
    RepeatMode.all => pq.RepeatMode.all,
  };
}

/// What looking the record up decided, applied in the command queue.
sealed class _Verdict {
  const _Verdict();
}

/// The record of [generation] cannot be used: drop it (if it is still the
/// one on disk).
final class _Drop extends _Verdict {
  const _Drop(this.generation);

  final int generation;
}

/// A record found, with its songs as the library has them now (null for one
/// gone or not playable now).
final class _Found extends _Verdict {
  const _Found(this.saved, this.place, this.now);

  final ResumeQueue saved;
  final ResumePlace place;
  final List<ResumeTrack?> now;
}
