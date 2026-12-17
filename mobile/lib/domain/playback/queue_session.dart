// SPDX-License-Identifier: MPL-2.0

/// The queue decisions of the firmware's player, ported from
/// `app/runtime/player.c` (constitution II; ADR 0022): which saved modes a
/// new queue gets, Shuffle Songs, what Next, Previous, the end of a track and
/// a seek past the end do to the queue, and when a song that cannot be
/// played is skipped. The engine and everything else the player does are
/// not here; the queue controller calls these and starts or stops the
/// engine as the returned [QueueStep] says.
///
/// The rules, with the C they come from:
///
/// - Every new queue takes the saved shuffle and repeat settings
///   (`player_play_folder`, `player_play_library`, `player_play_paths`), and
///   the generator is reseeded from the moment of the user's action mixed
///   with its state (`reseed`; the app injects that value as `entropy`).
/// - Shuffle Songs shuffles whatever the shuffle setting says, from a random
///   start, and does not change the setting (`player_play_library`,
///   `shuffle_all`).
/// - Next on the last song without repeat all, and the end of the last song
///   without repeat, stop and empty the queue (`player_next`, `track_over`,
///   `go_idle`); the modes are kept.
/// - A seek to or past the end of the track is the end of the track, as if
///   it had played out (`player_seek`): repeat one restarts it. A track that
///   cannot seek, or whose length is not known, refuses the seek.
/// - Previous compares whole seconds played (`player_prev`: frames / rate).
/// - A song the queue moved on to by itself (the end of a track, a skip)
///   that cannot be played is skipped with a press of Next's move, not
///   repeat one's (`service`, `player.c:412-424`); without repeat all only
///   while a later slot follows, under repeat all for at most one lap in a
///   row (the queue's length in skips), so an all-broken queue ends in the
///   error. A song the user chose (a new queue, Next, Previous) that cannot
///   be played is not skipped: the error shows. Any successful start resets
///   the count. The firmware tests this on every poll while the error
///   shows, so a later mode change (shuffle on gives the failed song a next
///   slot; repeat all) starts the skip then: [QueueSession.service].
///
/// Where the app differs from the firmware: the skip count is not 16 bits
/// (see [QueueSession.skips]); the firmware's is a bug beyond 65,535
/// unplayable songs under repeat all.
///
/// Where this disagrees with the spec (`docs/app/README.md`), the C is
/// ported and the difference noted:
///
/// - Skip back is "after three seconds" in the spec, at 4.0 s here (see
///   `play_queue.dart`).
/// - Owner decision 19 leaves unplayable songs out of the queue and says
///   Shuffle Songs never starts on one. The firmware picks Shuffle Songs'
///   first song from the whole range and relies on the skip rule above
///   (backlog UI-24 is the device's follow-up). The app's ranges and lists
///   are built from playable songs, so the skip rule is only reached by a
///   song that fails when it is opened.
library;

import 'package:neupod/domain/playback/play_queue.dart';
import 'package:neupod/domain/playback/shuffle.dart';

/// Why a track is started; the strings the firmware logs (`begin_track`,
/// `apply_next`).
enum StartReason {
  /// A new queue ("start").
  start,

  /// Shuffle Songs ("shuffle all").
  shuffleAll,

  /// A press of Next ("next").
  next,

  /// Next, or the end of a track, at the end of a repeat-all round ("wrap").
  wrap,

  /// Previous went back a song ("prev").
  previous,

  /// Previous restarted the song ("restart").
  restart,

  /// The track ended and the queue went on ("auto").
  auto,

  /// The track ended under repeat one ("repeat").
  repeat,

  /// The song the queue moved to cannot be played: the next one ("skip").
  skip,

  /// The engine went on by itself, gaplessly ("gapless").
  gapless,

  /// ... to the same entry again, under repeat one ("gapless repeat").
  gaplessRepeat,

  /// ... to the opener of a new round ("gapless wrap").
  gaplessWrap,
}

/// What the controller is to do after a queue decision.
sealed class QueueStep {
  const QueueStep();
}

/// Start (or restart) the entry at the queue's position, from the beginning.
/// [automatic]: the queue moved on by itself, so a failure to open it is
/// skipped ([QueueSession.failed]). For the gapless reasons the engine is
/// already playing it: only the display follows.
final class StartEntry extends QueueStep {
  const StartEntry(this.entry, this.reason, {required this.automatic});
  final int entry;
  final StartReason reason;
  final bool automatic;

  @override
  bool operator ==(Object other) =>
      other is StartEntry &&
      other.entry == entry &&
      other.reason == reason &&
      other.automatic == automatic;

  @override
  int get hashCode => Object.hash(entry, reason, automatic);

  @override
  String toString() => 'StartEntry($entry, $reason, automatic: $automatic)';
}

/// The queue ended: stop; the queue is now empty ("queue end").
final class EndOfQueue extends QueueStep {
  const EndOfQueue();
}

/// A failed song stays failed: show the error, do not move ("error").
final class StayFailed extends QueueStep {
  const StayFailed();
}

/// Seek the current track to [to]; the queue does not move ("seek").
final class SeekWithinTrack extends QueueStep {
  const SeekWithinTrack(this.to);
  final Duration to;
}

/// The seek is refused: the track cannot seek, its length is not known, or
/// it failed. Nothing changes.
final class SeekRefused extends QueueStep {
  const SeekRefused();
}

/// The queue together with the player state its decisions read.
final class QueueSession {
  QueueSession([PlayQueue? queue]) : queue = queue ?? PlayQueue();

  final PlayQueue queue;

  bool _automatic = false; // g_auto
  int _skips = 0; // g_skips
  bool _failed = false; // g_info.state == PLAYER_ERROR for the current song

  /// The current track was started by the queue, not chosen by the user.
  bool get automatic => _automatic;

  /// Unplayable songs skipped in a row. A Dart int: the firmware's
  /// `g_skips` is a `uint16_t`, which wraps after 65,535 skips, so under
  /// repeat all a queue of more than 65,535 unplayable songs would skip
  /// forever there (a firmware bug). Here the lap ends as the rule says.
  int get skips => _skips;

  /// The song being played could not be started ([failed]) and nothing has
  /// started since.
  bool get isFailed => _failed;

  /// `player.c` `reseed()`.
  void _reseed(int entropy) => queue.seed(reseedValue(entropy, queue.rngState));

  /// `player_play_folder` / `player_play_paths`: a new list queue of [count]
  /// entries from [start], with the saved modes. Null (and the queue
  /// emptied, as `pq_build` leaves it) when [start] is not an entry.
  StartEntry? playList(
    int count,
    int start, {
    required ShuffleMode shuffle,
    required RepeatMode repeat,
    required int entropy,
  }) {
    _reseed(entropy);
    queue.prepare(shuffle: shuffle, repeat: repeat);
    if (!queue.buildList(count, start)) return null;
    return _begin(StartReason.start, automatic: false);
  }

  /// `player_play_library`: a new range queue of [count] songs from [start]
  /// (null: a random one) with the saved modes; [shuffleSongs] (Shuffle
  /// Songs) shuffles whatever [shuffle] says and leaves the setting alone.
  StartEntry? playRange(
    int count,
    int? start, {
    required ShuffleMode shuffle,
    required RepeatMode repeat,
    required int entropy,
    bool shuffleSongs = false,
  }) {
    _reseed(entropy);
    queue.prepare(
      shuffle: shuffleSongs ? ShuffleMode.songs : shuffle,
      repeat: repeat,
    );
    if (!queue.buildRange(count, start)) return null;
    return _begin(
      shuffleSongs ? StartReason.shuffleAll : StartReason.start,
      automatic: false,
    );
  }

  /// `player_set_shuffle`: reseed and switch; the track playing stays
  /// current. The caller saves the setting. While a song the queue reached
  /// stays failed, the switch can make it skippable: the skip the firmware's
  /// next `service()` poll would start is returned ([service]).
  StartEntry? setShuffle(ShuffleMode mode, {required int entropy}) {
    _reseed(entropy);
    queue.setShuffle(mode);
    return service();
  }

  /// `player_set_repeat`. The caller saves the setting. As [setShuffle],
  /// returns the skip a failed song may now get (repeat all).
  StartEntry? setRepeat(RepeatMode mode) {
    queue.setRepeat(mode);
    return service();
  }

  /// `service()`'s skip branch (`player.c:412-424`), which the firmware runs
  /// on every poll and first thing in `player_next`, `player_prev` and
  /// `player_seek`: while the song being played failed and the queue had
  /// moved to it by itself, skip to the next one when the rule allows. Null
  /// when there is nothing to do. [failed], [setShuffle], [setRepeat] and
  /// [seek] call it; a controller that learns of a failure or a gapless
  /// handoff late must deliver it ([failed], [gaplessAdvanced]), or call this,
  /// before it passes on a key press ([next], [previous]), which, unlike the
  /// firmware's, do not call it themselves.
  StartEntry? service() {
    final again = queue.repeat == RepeatMode.all
        ? _skips < queue.length
        : queue.hasNext;
    if (_failed && _automatic && !queue.isEmpty && again) {
      _skips++;
      queue.next();
      return _begin(StartReason.skip, automatic: true);
    }
    return null;
  }

  /// `player_next`: a press of Next (or the headset's). Null when there is no
  /// queue. See [service] for what must be delivered first.
  QueueStep? next() {
    if (queue.isEmpty) return null;
    final mv = queue.next();
    if (mv == QueueMove.end) return _end();
    return _begin(
      mv == QueueMove.wrapped ? StartReason.wrap : StartReason.next,
      automatic: false,
    );
  }

  /// `player_prev`: [elapsed] is how far into the track; only whole seconds
  /// count (the firmware's count is unsigned: a negative [elapsed] is taken
  /// as 0). Null when there is no queue. See [service] for what must be
  /// delivered first.
  StartEntry? previous(Duration elapsed) {
    if (queue.isEmpty) return null;
    final mv = queue.prev(elapsed.isNegative ? 0 : elapsed.inSeconds);
    return _begin(
      mv == QueueMove.moved ? StartReason.previous : StartReason.restart,
      automatic: false,
    );
  }

  /// `track_over`: the track played to its end and nothing followed
  /// gaplessly.
  QueueStep trackEnded() {
    final mv = queue.isEmpty ? QueueMove.end : queue.autoNext();
    if (mv == QueueMove.end) return _end();
    return _begin(switch (mv) {
      QueueMove.restart => StartReason.repeat,
      QueueMove.wrapped => StartReason.wrap,
      _ => StartReason.auto,
    }, automatic: true);
  }

  /// `player_seek`: a seek to [to] in a track of [length] (null or zero: not
  /// known). First [service] (a skip it starts wins, and the seek is
  /// dropped). The seek is refused ([SeekRefused]) with no queue (the
  /// firmware has no file source then), while a failed song shows, when
  /// [seekable] is false (the track cannot seek) or the length is not known;
  /// to or past the end it is the end of the track ([trackEnded]); otherwise
  /// [SeekWithinTrack], the queue does not move (the engine seeks). The
  /// controller calls this only while a track is playing or paused (or a
  /// seek is still opening), as `player_seek` checks.
  QueueStep seek(Duration to, Duration? length, {bool seekable = true}) {
    final skip = service();
    if (skip != null) return skip;
    if (queue.isEmpty ||
        _failed ||
        !seekable ||
        length == null ||
        length <= Duration.zero) {
      return const SeekRefused();
    }
    return to >= length ? trackEnded() : SeekWithinTrack(to);
  }

  /// The entry being started cannot be played: the error shows, and
  /// [service] skips it when the rule allows.
  QueueStep failed() {
    _failed = true;
    return service() ?? const StayFailed();
  }

  /// `player_file_started`: the entry being started is playing.
  void started() {
    _failed = false;
    _skips = 0;
  }

  /// The owner removed the entry at [slot] (decision 22; not in the C).
  /// Null when it was not the song playing (nothing starts) or not in the
  /// queue. Removing the song playing moves on as a press of Next does
  /// (the firmware's skip is Next's move): the song now in its slot, a new
  /// round under repeat all ([StartReason.wrap]), or the end of the queue.
  QueueStep? remove(int slot) {
    final mv = queue.removeAt(slot);
    if (mv == null) return null;
    if (mv == QueueMove.end) return _end();
    return _begin(
      mv == QueueMove.wrapped ? StartReason.wrap : StartReason.next,
      automatic: false,
    );
  }

  /// `pq_peek_auto`: what to offer the engine to follow gaplessly.
  int? lookAhead() => queue.peekAuto();

  /// `apply_next`: the engine went on to [entry] by itself. Null when it is
  /// not an entry of the queue (nothing changes).
  StartEntry? gaplessAdvanced(int entry) {
    final mv = queue.commit(entry);
    if (mv == QueueMove.end) return null;
    return StartEntry(queue.current!, switch (mv) {
      QueueMove.restart => StartReason.gaplessRepeat,
      QueueMove.wrapped => StartReason.gaplessWrap,
      _ => StartReason.gapless,
    }, automatic: _automatic);
  }

  /// `begin_track`.
  StartEntry _begin(StartReason reason, {required bool automatic}) {
    _failed = false;
    _automatic = automatic;
    if (!automatic) _skips = 0;
    return StartEntry(queue.current!, reason, automatic: automatic);
  }

  /// `go_idle`.
  EndOfQueue _end() {
    queue.clear();
    _failed = false;
    _automatic = false;
    return const EndOfQueue();
  }
}
