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
///   playback comes back playing only when it was playing and Resume
///   playing is on (`player_resume_autoplay() && r.playing`; owner decision
///   23, default On here), otherwise paused.
///
/// Where the app keeps more than the device: the device rebuilds its folder
/// queue with the saved modes and a fresh shuffle; the app keeps the whole
/// queue (its tracks in list order, and the play queue's state, so the
/// shuffled order too) as the lead asked. The record is two parts, as the
/// device's is: the queue ([ResumeQueue], written when the queue changes)
/// and the place in it ([ResumePlace], written on every event), tied by a
/// generation number so that a mixed pair never loads (the device's path
/// check across its two settings items).
///
/// Finding the saved songs again, at launch: by file (the library database
/// is not backed up, and a rebuild gives new ids). A song still in the
/// library that cannot play now is not gone. A song not found is gone only
/// when every folder has been listed in full at least once
/// (`sources.last_complete_scan`; a scan with a folder unavailable or a walk
/// cut short does not count); otherwise it is not known yet
/// ([ResumeTrack.unknown]). Songs not playable or not known are left out of
/// a restored queue; if the saved song is one of them, nothing is restored
/// and the record is kept, and the app looks again when a folder's first
/// complete scan lands. The record is dropped only when every song is gone,
/// or the pair does not hold together.
///
/// A song whose file is not found may be the same file under a new folder
/// identity (a folder removed and added again, picked again after a phone
/// restore, an iOS app container that moved). The record also keeps where
/// each file was ([ResumePlaces]: the library's folders when saved, and each
/// file's folder, path and size), and the library finds it again by that
/// only when exactly one file fits (decision 0017): by its path in the same
/// folder, or, when that folder is gone, by its path in the one folder of
/// that kind and name that is new since the record was saved. Never a guess
/// between two candidates, never another copy that was there all along;
/// while a folder that could hold it has not been listed in full, nothing
/// is restored and the whole record is kept.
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
    required this.uris,
    required this.state,
    this.engineQueueId,
    this.places,
  });

  /// Ties this to its [ResumePlace].
  final int generation;

  /// The library ids of the queue's entries, in list order (entry 0 first),
  /// when saved. The library database is not backed up and a rebuild gives
  /// new ids, so an entry is found again by its file ([uris]).
  final List<String> trackIds;

  /// Each entry's file (its queue item's URI), as [trackIds].
  final List<String> uris;

  /// The play queue: kind, play order, position, modes, generator.
  final PlayQueueState state;

  /// The id the engine knew this queue by ([Player.queueId]) when saved:
  /// tells whether an ended queue the engine remembers
  /// ([Player.queueEndedWhileAway]) is this one. Null in a record saved
  /// before it was kept, or when the saved value does not read.
  final String? engineQueueId;

  /// Where the entries' files were, null when not known (a record saved
  /// before these were kept, or before the library answered). Added to
  /// version 2 (an older build ignores it).
  final ResumePlaces? places;

  /// The newest version [toJson] writes. Version 3 (decision 22) is a
  /// queue with the owner's entries ([PlayQueueState.added]): added songs
  /// are entries after the list's and the play order may put them
  /// anywhere. A build from before would take that order for the list's (a
  /// list queue without shuffle plays in entry order there), so it must not
  /// read one: a queue with no owner's entries is still written as version
  /// 2, which it reads correctly.
  static const version = 3;

  /// The entries, for a [ResumeResolver].
  List<ResumeEntry> get entries => [
    for (var i = 0; i < trackIds.length; i++)
      ResumeEntry(trackIds[i], uris[i], places?.whereIs(i)),
  ];

  Map<String, Object?> toJson() => {
    'v': state.edited ? version : 2,
    'generation': generation,
    'trackIds': trackIds,
    'uris': uris,
    'state': state.toJson(),
    if (engineQueueId != null) 'engineQueueId': engineQueueId,
    ...?places?.toJson(),
  };

  /// Null when [json] is not a record of version 2 or 3 (a version 1
  /// record, with ids and no files, is none). Version 2, from before queue
  /// edits, reads as a queue with no owner's marks: its state has none.
  static ResumeQueue? fromJson(Object? json) {
    if (json is! Map || (json['v'] != 2 && json['v'] != version)) return null;
    final gen = json['generation'];
    final ids = json['trackIds'];
    final uris = json['uris'];
    final state = PlayQueueState.fromJson(json['state']);
    if (gen is! int || ids is! List || uris is! List || state == null) {
      return null;
    }
    if (ids.any((e) => e is! String) ||
        uris.any((e) => e is! String) ||
        ids.length != state.length ||
        uris.length != state.length) {
      return null;
    }
    // The optional parts: one that does not read is left out, not the
    // reason the record goes. Where the files were: the songs are then
    // found by URI only. The engine's queue id: the record is then taken
    // for none the engine remembers.
    final places = ResumePlaces.fromJson(json, state.length);
    final rawEngineId = json['engineQueueId'];
    final engineQueueId = rawEngineId is String ? rawEngineId : null;
    return ResumeQueue(
      generation: gen,
      trackIds: List<String>.unmodifiable(ids),
      uris: List<String>.unmodifiable(uris),
      state: state,
      engineQueueId: engineQueueId,
      places: places,
    );
  }
}

/// A folder of the library when a record was saved: its folder-access id
/// (`sources.uri_or_bookmark`: an Android tree URI, an iOS bookmark id,
/// `documents`, `mediastore:audio`), its kind (`sources.kind`) and its name
/// as shown (`sources.display_name`).
final class ResumeFolder {
  const ResumeFolder(this.id, this.kind, this.name, {this.gone = false});

  final String id;
  final String kind;
  final String name;

  /// Already gone when the record was saved: away, with no songs, never
  /// listed in full (a bookmark that no longer resolves). Not a twin of the
  /// folder picked in its place ([ResumeWhere.hadTwin]), but still a folder
  /// of the time, never "new since the save".
  final bool gone;

  @override
  bool operator ==(Object other) =>
      other is ResumeFolder &&
      other.id == id &&
      other.kind == kind &&
      other.name == name &&
      other.gone == gone;

  @override
  int get hashCode => Object.hash(id, kind, name, gone);

  @override
  String toString() => 'ResumeFolder($kind $name [$id]${gone ? ', gone' : ''})';
}

/// Where one entry's file was: its folder (an index into
/// [ResumePlaces.folders]), its path in the folder (`tracks.rel_path`) and
/// its size (0 when unknown).
final class ResumeFile {
  const ResumeFile(this.folder, this.path, [this.size = 0]);

  final int folder;
  final String path;
  final int size;

  @override
  bool operator ==(Object other) =>
      other is ResumeFile &&
      other.folder == folder &&
      other.path == path &&
      other.size == size;

  @override
  int get hashCode => Object.hash(folder, path, size);

  @override
  String toString() => 'ResumeFile($folder, $path, $size)';
}

/// Where a saved queue's files were (decision 0017): every folder the
/// library had when it was saved, once, and each entry's [ResumeFile] (null
/// for one the library did not hold).
final class ResumePlaces {
  ResumePlaces(List<ResumeFolder> folders, List<ResumeFile?> files)
    : folders = List.unmodifiable(folders),
      files = List.unmodifiable(files);

  final List<ResumeFolder> folders;
  final List<ResumeFile?> files;

  /// Entry [i]'s file, with its folder and the folders of the time.
  ResumeWhere? whereIs(int i) {
    final f = i < files.length ? files[i] : null;
    if (f == null) return null;
    return ResumeWhere(folders[f.folder], f.path, f.size, folders);
  }

  /// The record's `folders` and `files` keys: `folders` as `[id, kind,
  /// name]`, with a fourth element `true` for one [ResumeFolder.gone],
  /// `files` as `[folder, path, size]` or null.
  Map<String, Object?> toJson() => {
    'folders': [
      for (final f in folders) [f.id, f.kind, f.name, if (f.gone) true],
    ],
    'files': [
      for (final f in files) f == null ? null : [f.folder, f.path, f.size],
    ],
  };

  /// From a record's `folders` and `files`, for a queue of [length]; null
  /// when they are missing or do not read.
  static ResumePlaces? fromJson(Map<dynamic, dynamic> json, int length) {
    final rawFolders = json['folders'], rawFiles = json['files'];
    if (rawFolders is! List || rawFiles is! List || rawFiles.length != length) {
      return null;
    }
    final folders = <ResumeFolder>[];
    for (final f in rawFolders) {
      if (f is! List || f.length < 3 || f.length > 4) return null;
      final id = f[0], kind = f[1], name = f[2];
      final gone = f.length == 4 ? f[3] : false;
      if (id is! String || kind is! String || name is! String) return null;
      if (gone is! bool) return null;
      folders.add(ResumeFolder(id, kind, name, gone: gone));
    }
    final files = <ResumeFile?>[];
    for (final f in rawFiles) {
      if (f == null) {
        files.add(null);
        continue;
      }
      if (f is! List || f.length != 3) return null;
      final [folder, path, size] = f;
      if (folder is! int ||
          folder < 0 ||
          folder >= folders.length ||
          path is! String ||
          size is! int) {
        return null;
      }
      files.add(ResumeFile(folder, path, size));
    }
    return ResumePlaces(folders, files);
  }
}

/// Where a saved entry's file was, as the library is asked about it: its
/// [folder], [path] and [size], and every folder the library had when the
/// record was saved ([then]).
final class ResumeWhere {
  const ResumeWhere(this.folder, this.path, this.size, this.then);

  final ResumeFolder folder;
  final String path;
  final int size;
  final List<ResumeFolder> then;

  /// Another folder of the same kind and name was there when saved, and
  /// not already gone ([ResumeFolder.gone]): the file is then never looked
  /// for in another folder (which one it was is not told by its name).
  bool get hadTwin => then.any(
    (f) =>
        !f.gone &&
        f.id != folder.id &&
        f.kind == folder.kind &&
        f.name == folder.name,
  );
}

/// A saved entry to look up: its library id and its file when saved, and
/// where that file was ([where], null when not kept).
final class ResumeEntry {
  const ResumeEntry(this.trackId, this.uri, [this.where]);

  final String trackId;
  final String uri;
  final ResumeWhere? where;
}

/// Looks the saved [entries] up in the library now, by file: each is the
/// track found (with its size, and whether it can be played now), or null
/// when its file is no longer in the library. The whole answer is null when
/// the library could not be looked in (not loaded, empty before its first
/// scan, a read that failed): then nothing is gone, and the record is kept.
typedef ResumeResolver = Future<List<ResumeTrack?>?> Function(
  List<ResumeEntry> entries,
);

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

/// A saved entry as the library has it now, with its file's size (0 when
/// unknown).
final class ResumeTrack {
  const ResumeTrack(
    this.item, {
    this.size = 0,
    this.playable = true,
    this.savedAs,
  }) : known = true;

  /// An entry not found in a library some of whose folders have never been
  /// listed in full: it may be in one of them, so it is neither there nor
  /// gone. Left out of a restored queue; if it is the saved song, nothing is
  /// restored yet and the record is kept.
  ResumeTrack.unknown(ResumeEntry entry)
    : item = QueueItem(id: entry.trackId, uri: entry.uri),
      size = 0,
      playable = false,
      savedAs = null,
      known = false;

  final QueueItem item;
  final int size;

  /// The saved URI this file was found for, when it was found by where it
  /// was ([ResumeWhere]) under a URI of its own; null when found by that
  /// URI. The saved song is matched by it.
  final String? savedAs;

  /// Found in the library, or known to be gone; false for [unknown].
  final bool known;

  /// It can be played now. A song still in the library that cannot play
  /// for the moment (an iCloud file not on the phone, a folder whose
  /// permission lapsed) is not gone: it is left out of the queue, but never
  /// the reason a record is dropped.
  final bool playable;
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
/// out; songs that cannot be played now are given as null here). The saved
/// song is the one at [ResumePlace.entry] when it is the same file
/// ([ResumePlace.uri], or [ResumeTrack.savedAs] for a file found again
/// under a new folder identity); a saved size of 0 is not compared.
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
  // The same file (found by it; its library id may have changed).
  if (saved != null && (saved.savedAs ?? saved.item.uri) == place.uri) {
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
