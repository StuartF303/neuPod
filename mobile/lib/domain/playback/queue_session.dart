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
///   it had played out (`player_seek`): repeat one restarts it.
/// - Previous compares whole seconds played (`player_prev`: frames / rate).
/// - A song the queue moved on to by itself (the end of a track, a skip)
///   that cannot be played is skipped with a press of Next's move, not
///   repeat one's (`service`, `player.c:412-424`); without repeat all only
///   while a later slot follows, under repeat all for at most one lap in a
///   row (the queue's length in skips), so an all-broken queue ends in the
///   error. A song the user chose (a new queue, Next, Previous) that cannot
///   be played is not skipped: the error shows. Any successful start resets
///   the count.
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

/// The queue together with the player state its decisions read.
final class QueueSession {
  QueueSession([PlayQueue? queue]) : queue = queue ?? PlayQueue();

  final PlayQueue queue;

  bool _automatic = false; // g_auto
  int _skips = 0; // g_skips

  /// The current track was started by the queue, not chosen by the user.
  bool get automatic => _automatic;

  /// Unplayable songs skipped in a row.
  int get skips => _skips;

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
  /// current. The caller saves the setting.
  void setShuffle(ShuffleMode mode, {required int entropy}) {
    _reseed(entropy);
    queue.setShuffle(mode);
  }

  /// `player_set_repeat`. The caller saves the setting.
  void setRepeat(RepeatMode mode) => queue.setRepeat(mode);

  /// `player_next`: a press of Next (or the headset's). Null when there is no
  /// queue.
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
  /// count. Null when there is no queue.
  StartEntry? previous(Duration elapsed) {
    if (queue.isEmpty) return null;
    final mv = queue.prev(elapsed.inSeconds);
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

  /// `player_seek`: a seek to [to] in a track of [length]. To or past the end
  /// it is the end of the track ([trackEnded]); otherwise null, the queue
  /// does not move (the engine seeks).
  QueueStep? seek(Duration to, Duration length) =>
      to >= length ? trackEnded() : null;

  /// The entry being started cannot be played (`service`, the skip).
  QueueStep failed() {
    final again = queue.repeat == RepeatMode.all
        ? _skips < queue.length
        : queue.hasNext;
    if (_automatic && !queue.isEmpty && again) {
      _skips++;
      queue.next();
      return _begin(StartReason.skip, automatic: true);
    }
    return const StayFailed();
  }

  /// `player_file_started`: the entry being started is playing.
  void started() => _skips = 0;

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
    _automatic = automatic;
    if (!automatic) _skips = 0;
    return StartEntry(queue.current!, reason, automatic: automatic);
  }

  /// `go_idle`.
  EndOfQueue _end() {
    queue.clear();
    _automatic = false;
    return const EndOfQueue();
  }
}
