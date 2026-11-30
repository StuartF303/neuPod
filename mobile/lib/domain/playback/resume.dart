// SPDX-License-Identifier: MPL-2.0

/// Resume: what was playing, kept so that reopening the app restores the
/// queue, the track and the position (spec, Playback), with the firmware's
/// rules from `app/runtime/resume.c` and `app/include/resume.h`:
///
/// - the record is cleared when the queue runs out (`rs_queue_clear` in
///   `player_next` and `track_over`): nothing to resume after a queue that
///   ended;
/// - events (a track start, pause, play, a seek, a mode change) are stored
///   at once; a periodic update while playing at most every
///   [resumePeriod] (`RESUME_PERIOD_MS`; [ResumeWrites]);
/// - at launch, [resumePlan] decides where to start (`resume_plan`), and
///   playback comes back paused (`player_resume_folder` with the default
///   "Resume playing" off; that setting is an open owner question, so the
///   app does not have it).
///
/// Where the app keeps more than the device: the device rebuilds its folder
/// queue with the saved modes and a fresh shuffle; the app keeps the whole
/// queue (its tracks in list order, and the play queue's state, so the
/// shuffled order too) as the lead asked. The record is two parts, as the
/// device's is: the queue ([ResumeQueue], written when the queue changes)
/// and the place in it ([ResumePlace], written on every event), tied by a
/// generation number so that a mixed pair never loads (the device's path
/// check across its two settings items).
library;

import 'package:neupod/domain/playback/play_queue.dart';
import 'package:neupod/domain/playback/queue_item.dart';

/// `RESUME_PERIOD_MS`: a periodic update while playing is stored at most
/// this often.
const Duration resumePeriod = Duration(seconds: 30);

/// The queue part of the record.
final class ResumeQueue {
  const ResumeQueue({
    required this.generation,
    required this.trackIds,
    required this.state,
  });

  /// Ties this to its [ResumePlace].
  final int generation;

  /// The library ids of the queue's entries, in list order (entry 0 first).
  final List<String> trackIds;

  /// The play queue: kind, play order, position, modes, generator.
  final PlayQueueState state;

  Map<String, Object?> toJson() => {
    'v': 1,
    'generation': generation,
    'trackIds': trackIds,
    'state': state.toJson(),
  };

  /// Null when [json] is not a record of this version.
  static ResumeQueue? fromJson(Object? json) {
    if (json is! Map || json['v'] != 1) return null;
    final gen = json['generation'];
    final ids = json['trackIds'];
    final state = PlayQueueState.fromJson(json['state']);
    if (gen is! int || ids is! List || state == null) return null;
    if (ids.any((e) => e is! String) || ids.length != state.length) {
      return null;
    }
    return ResumeQueue(
      generation: gen,
      trackIds: List<String>.unmodifiable(ids),
      state: state,
    );
  }
}

/// The place part of the record: `resume_state_t`.
final class ResumePlace {
  const ResumePlace({
    required this.generation,
    required this.entry,
    required this.trackId,
    required this.uri,
    required this.size,
    required this.position,
    required this.playing,
  });

  /// The [ResumeQueue.generation] this belongs to.
  final int generation;

  /// The current entry (list order): `index`, the fallback when the song is
  /// gone.
  final int entry;

  /// The current song's library id and file: `path`.
  final String trackId;
  final String uri;

  /// The file's size in bytes when saved, 0 when unknown: a different size
  /// means the file was replaced.
  final int size;

  /// `frame`.
  final Duration position;

  /// Playing or paused when saved; the app comes back paused either way.
  final bool playing;

  Map<String, Object?> toJson() => {
    'v': 1,
    'generation': generation,
    'entry': entry,
    'trackId': trackId,
    'uri': uri,
    'size': size,
    'positionMs': position.inMilliseconds,
    'playing': playing,
  };

  static ResumePlace? fromJson(Object? json) {
    if (json is! Map || json['v'] != 1) return null;
    final gen = json['generation'], entry = json['entry'];
    final id = json['trackId'], uri = json['uri'], size = json['size'];
    final ms = json['positionMs'], playing = json['playing'];
    if (gen is! int ||
        entry is! int ||
        entry < 0 ||
        id is! String ||
        uri is! String ||
        size is! int ||
        ms is! int ||
        playing is! bool) {
      return null;
    }
    return ResumePlace(
      generation: gen,
      entry: entry,
      trackId: id,
      uri: uri,
      size: size,
      position: Duration(milliseconds: ms < 0 ? 0 : ms),
      playing: playing,
    );
  }
}

/// Where the record is kept. Implementations never throw: a record that
/// cannot be read is none, and a write that fails is dropped.
abstract interface class ResumeStore {
  /// Both parts, or null for a part that is missing or unreadable.
  Future<(ResumeQueue?, ResumePlace?)> load();

  Future<void> saveQueue(ResumeQueue queue);

  Future<void> savePlace(ResumePlace place);

  /// Forgets the record (the queue ended).
  Future<void> clear();
}

/// A saved entry as the library has it now: playable, with its file's
/// size (0 when unknown).
final class ResumeTrack {
  const ResumeTrack(this.item, {this.size = 0});

  final QueueItem item;
  final int size;
}

/// `resume_plan_t`.
enum ResumePlanKind {
  /// The saved song is there, the same size: resume at the saved position.
  exact,

  /// It is there, but its size differs (replaced): the same song from its
  /// beginning.
  changed,

  /// It is gone: the song now at the saved place, from its beginning.
  gone,

  /// Nothing in the queue can be played: discard the record.
  nothing,
}

/// What [resumePlan] decided.
final class ResumePlan {
  const ResumePlan(this.kind, {this.entry = 0, this.position = Duration.zero});

  final ResumePlanKind kind;

  /// The entry to play, counted among the songs still there (in list
  /// order).
  final int entry;
  final Duration position;

  @override
  bool operator ==(Object other) =>
      other is ResumePlan &&
      other.kind == kind &&
      other.entry == entry &&
      other.position == position;

  @override
  int get hashCode => Object.hash(kind, entry, position);

  @override
  String toString() => 'ResumePlan(${kind.name}, $entry, $position)';
}

/// `resume_plan`: [now] is the saved queue's entries as the library has
/// them now, in list order, null for one that is gone or cannot be played
/// (the device's folder listing, with the files that are not audio left
/// out). The saved song is the one at [ResumePlace.entry] when it is the
/// same file ([ResumePlace.uri]); a saved size of 0 is not compared.
/// Otherwise the song now at the saved place among those left (or the last
/// of them), from its beginning.
ResumePlan resumePlan(ResumePlace place, List<ResumeTrack?> now) {
  var left = 0;
  for (final t in now) {
    if (t != null) left++;
  }
  if (left == 0) return const ResumePlan(ResumePlanKind.nothing);
  final at = place.entry;
  final saved = at < now.length ? now[at] : null;
  if (saved != null &&
      saved.item.id == place.trackId &&
      saved.item.uri == place.uri) {
    var entry = 0;
    for (var i = 0; i < at; i++) {
      if (now[i] != null) entry++;
    }
    if (place.size != 0 && saved.size != place.size) {
      return ResumePlan(ResumePlanKind.changed, entry: entry);
    }
    return ResumePlan(
      ResumePlanKind.exact,
      entry: entry,
      position: place.position,
    );
  }
  return ResumePlan(ResumePlanKind.gone, entry: at < left ? at : left - 1);
}

/// The firmware's rate limit for resume writes (`resume_save` with
/// `RESUME_EVENT` or `RESUME_PERIODIC`): an event is always stored; a
/// periodic update only when the last store is at least [period] old.
final class ResumeWrites {
  ResumeWrites({this.period = resumePeriod});

  final Duration period;
  int? _lastMs;

  /// A periodic update would be stored at [nowMs] (`resume_periodic_due`).
  bool periodicDue(int nowMs) {
    final last = _lastMs;
    return last == null || nowMs - last >= period.inMilliseconds;
  }

  /// Notes a store at [nowMs].
  void stored(int nowMs) => _lastMs = nowMs;
}
