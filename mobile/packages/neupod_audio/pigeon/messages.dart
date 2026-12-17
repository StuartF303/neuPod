// SPDX-License-Identifier: MPL-2.0

// The Dart <-> native contract of the neuPod audio engine (decisions 0001,
// 0002 and 0014 in docs/app/decisions/). After editing, regenerate from
// mobile/packages/neupod_audio:
//
//   dart run pigeon --input pigeon/messages.dart
//   dart format lib
//
// Times are milliseconds. Indexes are positions in the native queue, which
// always mirrors the order the Dart side set: the shuffle order is a Dart
// rule (decision 0001). Repeat and gapless are applied natively, because the
// lock screen, Bluetooth and the end of a track reach the engine without
// Dart; the order of a shuffled repeat-all's next round is handed over in
// advance ([AudioHostApi.setNextRound]). What each engine must do with the
// phase 4 contract: decision 0014 and this package's README, "Phase 4
// contract".

import 'package:pigeon/pigeon.dart';

@ConfigurePigeon(
  PigeonOptions(
    dartPackageName: 'neupod_audio',
    dartOut: 'lib/src/messages.g.dart',
    dartOptions: DartOptions(),
    copyrightHeader: 'pigeon/copyright.txt',
    kotlinOut: 'android/src/main/kotlin/net/stuartfraser/neupod/neupod_audio/Messages.g.kt',
    kotlinOptions: KotlinOptions(
      package: 'net.stuartfraser.neupod.neupod_audio',
    ),
    swiftOut: 'ios/neupod_audio/Sources/neupod_audio/Messages.g.swift',
  ),
)
/// What the engine is doing, independent of whether the user asked to play.
enum EngineStatus {
  /// Nothing loaded, stopped after an error, or stopped by a command with
  /// the queue kept and no [EngineEvent.errorMessage]: a plain Stop, or Next
  /// on the last entry with repeat off or one ([EngineEvent.stopReason] says
  /// which).
  idle,

  /// Opening or buffering the current item.
  loading,

  /// Ready: playing if [EngineEvent.playWhenReady], otherwise paused.
  ready,

  /// The last entry played to its end by itself and nothing follows
  /// (repeat off). The queue and the index stay as they were, on the last
  /// entry at its end: the engine never empties a queue on its own. Only an
  /// entry that played out ends this way, never a command.
  ended,
}

/// Why a command stopped the engine with the queue kept
/// ([EngineEvent.stopReason]).
enum EngineStopReason {
  /// A plain Stop: a Bluetooth device's, a car's, a watch's or the
  /// notification's (on Android, the session's `stop`). The firmware's
  /// `player_stop` keeps the place to resume: the queue stays.
  stop,

  /// Next on the last entry with repeat off or one, from any path (the app,
  /// the lock screen, the notification, a headset, Bluetooth, a car): the
  /// firmware's `player_next` at `PQ_END`, which ends the queue
  /// (`rs_queue_clear`, `go_idle`). The engine keeps the queue all the same;
  /// the Dart side ends it. After a plain [stop], Next behaves as when not
  /// stopped: it moves on, and on the last entry gives this reason.
  nextAtEnd,
}

/// Repeat, as the firmware's `pq_repeat_t` (app/include/play_queue.h).
enum EngineRepeatMode {
  /// The queue stops after its last entry.
  off,

  /// An entry that ends by itself starts again from its top (gaplessly
  /// where it can). Only automatic advances repeat: Next, Previous and
  /// skipTo still move.
  one,

  /// After the last entry the queue wraps to its first, in the order given
  /// with [AudioHostApi.setNextRound] if there is one (a new shuffled
  /// round), otherwise in the same order. Next on the last entry wraps too;
  /// Previous on the first entry does not (it restarts).
  all,
}

/// Where the sound goes: the device the platform routes the media stream
/// to. Drives the output icon (owner decision 13) and says why a sample
/// rate was or was not passed through.
enum EngineRoute {
  /// Not reported (yet), or the platform does not say.
  unknown,

  /// The phone's own speaker (or its earpiece).
  speaker,

  /// Wired headphones or a headset, on the jack or an adapter.
  wiredHeadphones,

  /// Any other wired output: analog or digital line out, a dock.
  lineOut,

  /// A USB audio device: a DAC, a USB headset.
  usb,

  /// HDMI or DisplayPort.
  hdmi,

  /// Bluetooth: A2DP, LE Audio or the hands-free profile.
  bluetooth,

  /// AirPlay, or another wireless or network output the system drives.
  wireless,

  /// A car: CarPlay, Android Auto, a car's audio bus.
  car,

  /// A hearing aid the phone streams to.
  hearingAid,

  /// Reported by the platform, but none of the above.
  other,
}

/// The output as the platform reports it. A rate or depth is what the
/// platform says the output runs at, never a claim of bit-perfect output
/// (spec, Playback; decision 0001). Null fields are not reported.
class EngineOutput {
  EngineOutput({required this.route});

  EngineRoute route;

  /// The output's product name where the platform gives one (a Bluetooth
  /// headset's or a DAC's name). For the debug screen and logs.
  String? name;

  /// The sample rate the output runs at.
  int? sampleRate;

  /// The bit depth of the samples handed to the output.
  int? bitDepth;
}

/// One entry of the queue. [uri] is `content://` on Android or `file://` on
/// iOS (decision 0004); the engine never opens anything else.
class EngineItem {
  EngineItem({required this.id, required this.uri});

  /// The entry's id: opaque to the engine, unique within its queue, and
  /// kept by the entry through every insert, remove, move and wrap. Echoed
  /// back in [EngineEvent.itemId]; [AudioHostApi.setNextRound] names
  /// entries by it. The Dart side makes it `<queueId>:<n>`, n counting every
  /// entry ever added to that queue.
  String id;
  String uri;

  /// The library's id for the track (the same track may be queued twice;
  /// [id] tells the entries apart). Opaque to the engine and kept with the
  /// entry, so a queue read back with [AudioHostApi.getQueue] maps to
  /// library tracks again.
  String? trackId;
  String? title;
  String? artist;
  String? album;

  /// Local artwork (`file://` or `content://`) for the lock screen and the
  /// notification. When null the engine may use art embedded in the file.
  String? artUri;

  /// Known duration, shown before the file is opened.
  int? durationMs;
}

/// The decoded stream as the engine reports it. Fields are null when the
/// platform does not say.
class EngineFormat {
  /// For example `audio/flac` (Android MIME type) or `flac` (iOS).
  String? codec;
  int? sampleRate;
  int? channelCount;
  int? bitsPerSample;
}

/// A snapshot of the engine, sent on every change. Position is not streamed:
/// the Dart side extrapolates from [positionMs] while playing.
class EngineEvent {
  EngineEvent({
    required this.status,
    required this.playWhenReady,
    required this.isPlaying,
    required this.positionMs,
    required this.queueLength,
    required this.skipsUnplayable,
    required this.startCount,
    required this.round,
    required this.repeatMode,
    required this.output,
  });

  /// The id given to the [AudioHostApi.setQueue] call that made the current
  /// queue; null for a queue no setQueue made (a fresh engine, or [clear]).
  /// The Dart side ignores events whose queueId is not its own, so an event
  /// about an earlier queue (even one set before this Flutter engine
  /// started, while the Android service lived on) never moves the new one.
  String? queueId;

  EngineStatus status;

  /// The user's intent: true after play, false after pause.
  bool playWhenReady;

  /// Sound is being produced now. False while ready and playWhenReady if
  /// playback is suppressed (a transient loss of audio focus, an
  /// interruption), so the position must not be extrapolated.
  bool isPlaying;

  /// Index of the current item, null when the queue is empty.
  int? index;
  String? itemId;
  int positionMs;
  int? durationMs;
  int queueLength;
  EngineFormat? format;

  /// Set when the current item failed to open or decode.
  ///
  /// Unplayable entries (the firmware's rule, `service()` in
  /// app/runtime/player.c; `QueueSession.service` in the Dart port): an
  /// entry the queue reached by itself (the end of a track, a gapless or
  /// loaded advance, a wrap, or an earlier skip) that fails is skipped with
  /// Next's move (`pq_next`), never repeat one's: without repeat all only
  /// while a later entry follows, under repeat all wrapping, for at most
  /// one lap of failed entries in a row (the queue's length in skips), so an
  /// all-broken queue ends in the error. An entry the user chose (setQueue,
  /// skipTo, Next, Previous, play) that fails is not skipped: the error
  /// stays. Any entry that starts playing resets the count. The engine
  /// applies the rule itself, because on Android the session may play on
  /// with no Flutter engine: see [skipsUnplayable].
  String? errorMessage;

  /// True when this engine applies the unplayable-entry rule (see
  /// [errorMessage]) itself; the Dart side then never skips. False in an
  /// engine that does not yet (the contract PR's stubs): until it does, the
  /// Dart player skips any failed entry once, as phase 1 did. Exactly one
  /// side acts.
  bool skipsUnplayable;

  /// Counts track starts: up by one each time an entry starts from its top
  /// or is loaded to play, whether a new entry (a new queue, a skip, an
  /// automatic or gapless advance, a wrap, a resume at a position) or the
  /// same entry again (Previous after three seconds, repeat one, play after
  /// the end). Not on a seek, a pause or play, or the engine rescheduling
  /// itself after a route change or an interruption. The firmware's
  /// `track_id` (app/runtime/player.c); play counts key on it (decision
  /// 0011). Only its changes mean anything: a new engine (on Android, a new
  /// Flutter engine's plugin until the count moves into the service) may
  /// start it anywhere, from 0 again. A consumer counts a change as a start
  /// only while the engine is the same one; a drop is never a start.
  int startCount;

  /// Counts the repeat-all wraps of the current queue: 0 after setQueue, up
  /// by one at each wrap. When it moves, the queue may have been reordered
  /// into the round given with [AudioHostApi.setNextRound].
  int round;

  EngineRepeatMode repeatMode;

  /// Why the engine stopped, while it is [EngineStatus.idle] with a queue
  /// and no [errorMessage] because a command stopped it; null at every
  /// other time (a start, a play, a new queue or [AudioHostApi.clear]
  /// drops it). A state rather than a one-off event, so a Dart side that
  /// was not listening when it happened (Android's service lives on
  /// without one) still reads it.
  EngineStopReason? stopReason;

  /// Where the sound goes, and at what rate and depth.
  EngineOutput output;
}

/// The engine's queue as [AudioHostApi.getQueue] reads it back.
class EngineQueue {
  EngineQueue({
    required this.items,
    required this.round,
    required this.repeatMode,
    required this.gapless,
  });

  /// As in [EngineEvent.queueId].
  String? queueId;
  List<EngineItem> items;

  /// The current entry, null when the queue is empty.
  int? index;
  int round;
  EngineRepeatMode repeatMode;
  bool gapless;

  /// The id of a queue that Next on its last entry ended
  /// ([EngineStopReason.nextAtEnd]) and that nothing has replaced or played
  /// since, kept on disk, so it outlives the process: when the engine has
  /// no queue at launch (the process died after a Bluetooth Next with no
  /// Dart running), it says the queue the saved record describes was ended.
  /// Null otherwise. Any new queue, insert into an empty queue, [clear],
  /// removal of the current entry, or start of that queue again drops it.
  /// The Dart side matches it against the id its saved record was made
  /// with, and clears only that record.
  String? endedQueueId;
}

/// Where one entry's audio starts within a PCM capture.
class PcmCaptureMark {
  PcmCaptureMark({required this.itemId, required this.frame});

  /// [EngineItem.id] of the entry.
  String itemId;

  /// Frames from the start of the capture.
  int frame;
}

/// A finished PCM capture (debug builds only, [AudioHostApi.startPcmCapture]).
class PcmCapture {
  PcmCapture({
    required this.path,
    required this.sampleRate,
    required this.channelCount,
    required this.bitsPerSample,
    required this.isFloat,
    required this.frameCount,
    required this.marks,
    required this.dropouts,
  });

  /// The WAV file written.
  String path;
  int sampleRate;
  int channelCount;
  int bitsPerSample;

  /// IEEE float samples (WAV format 3) rather than integer PCM.
  bool isFloat;
  int frameCount;

  /// Where each entry's audio starts in the capture, in order. A join
  /// between two entries is at the second one's mark.
  List<PcmCaptureMark> marks;

  /// Where the output dropped out while the capture ran, as capture frames
  /// (approximate, to the render cycle), in order; empty when it ran
  /// without a break. A dropout is an audio overload: the system's output
  /// thread skipped a render cycle, the player's timeline moved on through
  /// it, and that stretch of the entry was never rendered (the capture holds
  /// silence there instead). A capture with a dropout is not the engine's
  /// whole output, so a test that measures it sets the case up again.
  /// iOS: a break in the output unit's sample time between two render
  /// cycles. Android: always empty (no such signal is read there).
  List<int> dropouts;

  /// Android: how far the capture was cut back at each queue edit's
  /// re-seek, in frames, in order (0 when nothing was): what the sink had
  /// taken but the AudioTrack had not played (at most the AudioTrack's
  /// buffer). One per re-seek, as [reseekLeads]. Null on iOS, which has no
  /// such cut.
  List<int>? cutBacks;

  /// Android: at each queue edit's re-seek, where Media3 went on in the
  /// entry minus its position there when the edit was made, in ms, in
  /// order. About zero or more: a re-seek goes on from where it is; a
  /// restart of the entry would be about minus that position. One per
  /// re-seek; the most negative int when the position could not be worked
  /// out. Null on iOS.
  List<int>? reseekLeads;
}

/// What the system media session shows (the lock screen and the
/// notification), for tests and the debug screen.
class SessionInfo {
  SessionInfo({required this.hasArtwork});

  String? title;
  String? artist;
  String? album;
  int? durationMs;
  int? positionMs;
  double? playbackRate;
  bool hasArtwork;

  /// Remote commands the session currently offers, e.g. `play`, `pause`,
  /// `next`, `previous`, `seek`.
  List<String>? commands;
}

@HostApi()
abstract class AudioHostApi {
  /// Replaces the queue with [items], identified by [queueId], and prepares
  /// [startIndex] at [startPositionMs]. The play intent is kept: if playing,
  /// the new queue plays; if paused, it stays paused. An empty list empties
  /// the queue as [clear] does, but keeps [queueId]. The round goes to 0 and
  /// any next round is dropped; repeat and gapless are kept.
  @async
  void setQueue(
    String queueId,
    List<EngineItem> items,
    int startIndex,
    int startPositionMs,
  );

  /// Inserts [items] before [index] (index == length appends), into the
  /// current queue (its queueId is kept). The current entry plays on; into
  /// an empty queue, the first inserted entry is loaded.
  ///
  /// Every queue edit (insert, remove, removeRange, move) takes a guard:
  /// with [expectedItemId] given, the edit is applied only while the
  /// current entry is [expectedItemId] and the round is [expectedRound]
  /// (checked after a gapless join that has happened is taken in). An
  /// engine that has moved on by itself (the end of a track, a repeat-all
  /// wrap, the lock screen) since the caller last heard throws with code
  /// `stale-queue` and changes nothing: the caller's indexes are about a
  /// queue that is no longer there. It takes the state in and decides
  /// again. Null applies the edit unconditionally.
  @async
  void insert(
    int index,
    List<EngineItem> items,
    String? expectedItemId,
    int? expectedRound,
  );

  /// Removes the entry at [index]. Removing the current entry loads the one
  /// that takes its place, or ends on the new last entry. Guarded as
  /// [insert].
  @async
  void remove(int index, String? expectedItemId, int? expectedRound);

  /// Removes the entries from [start] up to, not including, [end] at once
  /// (Clear Queue). With the current entry outside the range, it plays on
  /// untouched; with it inside, as [remove] of it. Guarded as [insert].
  @async
  void removeRange(
    int start,
    int end,
    String? expectedItemId,
    int? expectedRound,
  );

  /// Moves the entry at [from] so that it ends up at [to]. The current
  /// entry plays on wherever it moves. Guarded as [insert].
  @async
  void move(int from, int to, String? expectedItemId, int? expectedRound);

  /// Empties the queue, stops, and drops the play intent. The queueId
  /// becomes null. Repeat and gapless are kept.
  @async
  void clear();

  /// Reads the queue back: its entries, the current one, the round and the
  /// modes. The app adopts a queue the Android service kept playing while
  /// the app was gone with it.
  @async
  EngineQueue getQueue();

  /// Sets repeat ([EngineRepeatMode], the firmware's rules). Kept across
  /// setQueue and clear, as the firmware keeps it across `pq_clear`.
  @async
  void setRepeatMode(EngineRepeatMode mode);

  /// The order of the next repeat-all round: every [EngineItem.id] of the
  /// current queue exactly once, the first opening the round. At the wrap
  /// the engine reorders its queue to it, plays from index 0 (gaplessly
  /// where it can), counts [EngineEvent.round] up, and the order is used up.
  /// Null, or none given, wraps in the same order.
  ///
  /// The Dart side makes the order (the shuffle rules, among them the
  /// firmware's "never open a round with the song that just ended") and
  /// hands it over in advance, so a wrap needs no round trip to Dart, even
  /// from the lock screen with the Flutter engine gone. Any change to the
  /// queue (setQueue, insert, remove, move, clear) drops it: give it again
  /// after one.
  ///
  /// [afterRound] is the round the order follows: the engine takes it only
  /// while its [EngineEvent.round] is still [afterRound], so an order that
  /// arrives after the wrap it was meant for is never kept for the round
  /// after that. Throws, keeping no order, with code `stale-round` when the
  /// round has moved on (the caller makes the next round's order when it
  /// sees the new round), and with code `bad-round` unless [itemIds] are
  /// exactly the queue's ids.
  ///
  /// A later wrap with no new order keeps the queue's order, which is then
  /// the last round handed over: with no Dart running (the Flutter engine
  /// gone for more than one lap) that round is played again, where the
  /// firmware reshuffles every round. A known difference (decision 0014).
  @async
  void setNextRound(int afterRound, List<String>? itemIds);

  /// Gapless on (the default, as on the device) or off. Off still moves on
  /// to the next entry by itself, with an ordinary stop and start between
  /// the tracks (the firmware's `player_gapless_enabled`).
  @async
  void setGapless(bool on);

  @async
  void play();

  @async
  void pause();

  @async
  void seekTo(int positionMs);

  /// Jumps to the start of [index].
  @async
  void skipTo(int index);

  @async
  void skipToNext();

  /// The skip-back rule, the firmware's `pq_prev` (the same rule the lock
  /// screen's previous button follows): whole seconds played count, so from
  /// 4.0 s into the track (floor(position in s) > 3) it restarts the track,
  /// and before that it goes to the previous entry. On the first entry it
  /// always restarts, and never wraps to the last, even under repeat all.
  /// A restart counts a start ([EngineEvent.startCount]).
  @async
  void skipToPrevious();

  @async
  EngineEvent getState();

  @async
  SessionInfo getSessionInfo();

  /// Debug builds only: writes the PCM the engine renders from now on to a
  /// WAV file at [path] (a test's temporary file), for at most
  /// [maxDurationMs] or until [stopPcmCapture]. The samples are the
  /// engine's own output, decoded and before the system mixer: what the
  /// gapless join and decode checksum tests compare. A capture already
  /// running is replaced. In a release build it is compiled out (iOS) or
  /// inert (Android) and throws (code `unavailable`).
  ///
  /// [holdAtEnd] (iOS): at the end of the queue the engine is left running
  /// until the capture stops, so the last buffers reach the file; `ended`
  /// is reported before the engine stops. False: a capture kept only for
  /// its dropouts, with the engine's normal end path (stopped, session
  /// deactivated, then `ended`), for a play timed by the clock. Android
  /// ignores it.
  @async
  void startPcmCapture(String path, int maxDurationMs, bool holdAtEnd);

  /// Ends the capture and describes the file; null if none was running.
  @async
  PcmCapture? stopPcmCapture();

  /// Test hooks, debug builds only (iOS); returns what was done. [action]:
  ///
  /// - `configurationChange`: what the system does on a route or
  ///   hardware-format change, in the order that races: stops the engine
  ///   under the player node, lets the node's completion callbacks reach the
  ///   main thread, then posts `AVAudioEngineConfigurationChange`. The
  ///   engine must resume from where it was.
  /// - `stopOnly`: stops the engine with no notification; the engine must
  ///   reload by itself.
  /// - `earlyCompletion`: delivers the current segment's completion while
  ///   the node is still playing it; the engine must not end or advance.
  /// - `freezeNode`: the engine's reading of the node's time is pinned (a
  ///   fake of a node whose time stops while the engine runs), then its
  ///   completion comes early; the engine must take the standing time for a
  ///   stop and reload.
  /// - `failNextStart`: the next start of the output throws.
  /// - `mediaServicesReset`: posts the media services reset notification.
  /// - `ioBuffer:<seconds>`: asks the session for that IO buffer duration
  ///   (about 0.093 when iOS is locked in the background); the reply says
  ///   what was preferred before.
  ///
  /// Throws (code `unavailable`) in a release build and on Android.
  @async
  String debugEngine(String action);
}

@FlutterApi()
abstract class AudioFlutterApi {
  void onEvent(EngineEvent event);
}
