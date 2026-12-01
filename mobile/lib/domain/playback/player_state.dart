// SPDX-License-Identifier: MPL-2.0

import 'package:neupod/domain/playback/queue_item.dart';

/// What the engine is doing, independent of whether the user asked to play.
enum PlaybackStatus {
  /// Nothing loaded, stopped after an error ([PlayerState.error]), or
  /// stopped by a command with the queue kept: a plain Stop, or Next on the
  /// last entry with repeat off or one ([PlayerState.stopReason] says
  /// which).
  idle,

  /// Opening or buffering the current item.
  loading,

  /// Ready: playing if [PlayerState.playWhenReady], otherwise paused.
  ready,

  /// The last entry played to its end by itself with nothing to follow
  /// (repeat off): the firmware's `PLAYER_ENDED`. The queue and the index
  /// are kept, on the last entry at its end. Never the result of a command.
  ended,
}

/// Why a command stopped the player with the queue kept
/// ([PlayerState.stopReason]).
enum StopReason {
  /// A plain Stop (Bluetooth, a car, a watch, the notification): the queue
  /// stays, as the firmware's `player_stop` keeps the place to resume.
  stop,

  /// Next on the last entry with repeat off or one, from the lock screen, a
  /// headset, Bluetooth or a car: the firmware's `player_next` at `PQ_END`
  /// ends the queue, and so does the queue controller.
  nextAtEnd,
}

/// Repeat, as on the device (`pq_repeat_t`, app/include/play_queue.h).
enum RepeatMode {
  /// The queue stops after its last entry.
  off,

  /// A track that ends by itself plays again; Next and Previous still move.
  one,

  /// The queue wraps to its first entry, in a new shuffled order when
  /// shuffled (`Player.setNextRound`).
  all,
}

/// Where the sound goes (decision 0002). The icon rule (owner decision 13):
/// the speaker shows none, wired outputs the jack plug, wireless ones the
/// external-speaker icon, Bluetooth its own.
enum OutputRoute {
  /// Not reported, or the platform does not say.
  unknown,

  /// The phone's own speaker or earpiece.
  speaker,

  /// Wired headphones or a headset.
  wiredHeadphones,

  /// Another wired output: line out, a dock.
  lineOut,

  /// A USB DAC or headset.
  usb,

  /// HDMI or DisplayPort.
  hdmi,

  bluetooth,

  /// AirPlay, or another wireless or network output.
  wireless,

  /// CarPlay, Android Auto, a car's audio bus.
  car,

  hearingAid,

  /// Reported, but none of the above.
  other,
}

/// The output in use, as the platform reports it: never a claim of
/// bit-perfect output (spec, Playback). Null fields are not reported.
final class AudioOutput {
  const AudioOutput({
    this.route = OutputRoute.unknown,
    this.name,
    this.sampleRate,
    this.bitDepth,
  });

  static const unknown = AudioOutput();

  final OutputRoute route;

  /// The output's product name, where the platform gives one.
  final String? name;

  /// The rate the output runs at: the achieved rate for the format line.
  final int? sampleRate;

  /// The bit depth handed to the output.
  final int? bitDepth;

  @override
  bool operator ==(Object other) =>
      other is AudioOutput &&
      other.route == route &&
      other.name == name &&
      other.sampleRate == sampleRate &&
      other.bitDepth == bitDepth;

  @override
  int get hashCode => Object.hash(route, name, sampleRate, bitDepth);

  @override
  String toString() =>
      'AudioOutput(${route.name}, $name, $sampleRate Hz, '
      '${bitDepth ?? '?'} bit)';
}

/// The decoded stream as the platform reports it; null fields are unknown.
/// Feeds the Now Playing format line (`FLAC 16/44.1`) in phase 5.
final class StreamFormat {
  const StreamFormat({
    this.codec,
    this.sampleRate,
    this.channelCount,
    this.bitsPerSample,
  });

  final String? codec;
  final int? sampleRate;
  final int? channelCount;
  final int? bitsPerSample;

  @override
  bool operator ==(Object other) =>
      other is StreamFormat &&
      other.codec == codec &&
      other.sampleRate == sampleRate &&
      other.channelCount == channelCount &&
      other.bitsPerSample == bitsPerSample;

  @override
  int get hashCode =>
      Object.hash(codec, sampleRate, channelCount, bitsPerSample);

  @override
  String toString() =>
      'StreamFormat($codec, $sampleRate Hz, $channelCount ch, '
      '${bitsPerSample ?? '?'} bit)';
}

/// A snapshot of the player, as every screen and the lock screen see it.
final class PlayerState {
  const PlayerState({
    this.status = PlaybackStatus.idle,
    this.playWhenReady = false,
    this.suppressed = false,
    this.queue = const [],
    this.index,
    this.position = Duration.zero,
    this.duration,
    this.format,
    this.error,
    this.repeatMode = RepeatMode.off,
    this.startCount = 0,
    this.round = 0,
    this.gapless = true,
    this.output = AudioOutput.unknown,
    this.stopReason,
  });

  static const empty = PlayerState();

  final PlaybackStatus status;

  /// The user's intent: true after play, false after pause.
  final bool playWhenReady;

  /// Ready and asked to play, but the platform is holding the sound back for
  /// a moment (a transient loss of audio focus, an interruption).
  final bool suppressed;

  final List<QueueItem> queue;

  /// Index of the current item in [queue]; null when there is none.
  final int? index;

  /// Position when this snapshot was taken. While playing, the player's
  /// position stream extrapolates from it.
  final Duration position;
  final Duration? duration;
  final StreamFormat? format;

  /// Why the current item could not be played, if it could not.
  final String? error;

  /// Repeat as the engine applies it (Android's session may change it from
  /// a Bluetooth or system control, so it is read back, not only set).
  final RepeatMode repeatMode;

  /// Counts track starts, the firmware's `track_id`: it moves each time an
  /// entry starts from its top, a new entry or the same one again (Previous
  /// after three seconds, repeat one), and not on a seek. Play counts key a
  /// track start on it (decision 0011). Only its changes mean anything, and only
  /// while the engine is the same one: a new engine (on Android, a new
  /// Flutter engine's plugin) may start again from 0, so a drop is never a
  /// start.
  final int startCount;

  /// Counts the repeat-all wraps of the queue: 0 when it is set, up by one
  /// at each wrap. When it moves, the queue has taken the order given with
  /// `Player.setNextRound` (that order is used up: give the next one).
  final int round;

  /// Gapless on (the default) or off, as last set or read back from the
  /// engine (a queue adopted from it).
  final bool gapless;

  /// Where the sound goes, and at what rate and depth.
  final AudioOutput output;

  /// Why a command stopped the player, while [status] is idle with the
  /// queue kept and no [error]; null otherwise.
  final StopReason? stopReason;

  QueueItem? get current {
    final i = index;
    return i != null && i >= 0 && i < queue.length ? queue[i] : null;
  }

  /// Sound is coming out: asked to play, ready, and not held back.
  bool get isPlaying =>
      playWhenReady && status == PlaybackStatus.ready && !suppressed;

  bool get hasNext => index != null && index! + 1 < queue.length;

  PlayerState copyWith({
    PlaybackStatus? status,
    bool? playWhenReady,
    bool? suppressed,
    List<QueueItem>? queue,
    int? Function()? index,
    Duration? position,
    Duration? Function()? duration,
    StreamFormat? Function()? format,
    String? Function()? error,
    RepeatMode? repeatMode,
    int? startCount,
    int? round,
    bool? gapless,
    AudioOutput? output,
    StopReason? Function()? stopReason,
  }) => PlayerState(
    status: status ?? this.status,
    playWhenReady: playWhenReady ?? this.playWhenReady,
    suppressed: suppressed ?? this.suppressed,
    queue: queue ?? this.queue,
    index: index != null ? index() : this.index,
    position: position ?? this.position,
    duration: duration != null ? duration() : this.duration,
    format: format != null ? format() : this.format,
    error: error != null ? error() : this.error,
    repeatMode: repeatMode ?? this.repeatMode,
    startCount: startCount ?? this.startCount,
    round: round ?? this.round,
    gapless: gapless ?? this.gapless,
    output: output ?? this.output,
    stopReason: stopReason != null ? stopReason() : this.stopReason,
  );

  @override
  bool operator ==(Object other) =>
      other is PlayerState &&
      other.status == status &&
      other.playWhenReady == playWhenReady &&
      other.suppressed == suppressed &&
      _sameItems(other.queue, queue) &&
      other.index == index &&
      other.position == position &&
      other.duration == duration &&
      other.format == format &&
      other.error == error &&
      other.repeatMode == repeatMode &&
      other.startCount == startCount &&
      other.round == round &&
      other.gapless == gapless &&
      other.output == output &&
      other.stopReason == stopReason;

  @override
  int get hashCode => Object.hash(
    status,
    playWhenReady,
    suppressed,
    Object.hashAll(queue),
    index,
    position,
    duration,
    format,
    error,
    repeatMode,
    startCount,
    round,
    gapless,
    output,
    stopReason,
  );

  @override
  String toString() =>
      'PlayerState($status, playWhenReady: $playWhenReady, '
      '${suppressed ? 'suppressed, ' : ''}'
      'index: $index/${queue.length}, position: $position, '
      'duration: $duration, start: $startCount, repeat: ${repeatMode.name}, '
      'error: $error${stopReason == null ? '' : ', ${stopReason!.name}'})';
}

/// What the system media session shows on the lock screen and in the
/// notification; read back for tests and the debug screen.
final class MediaSessionSnapshot {
  const MediaSessionSnapshot({
    this.title,
    this.artist,
    this.album,
    this.duration,
    this.position,
    this.playbackRate,
    this.hasArtwork = false,
    this.commands = const {},
  });

  final String? title;
  final String? artist;
  final String? album;
  final Duration? duration;
  final Duration? position;
  final double? playbackRate;
  final bool hasArtwork;

  /// Offered remote commands: `play`, `pause`, `next`, `previous`, `seek`.
  final Set<String> commands;

  @override
  String toString() =>
      'MediaSessionSnapshot($title, $artist, $album, duration: $duration, '
      'position: $position, rate: $playbackRate, art: $hasArtwork, '
      'commands: $commands)';
}

bool _sameItems(List<QueueItem> a, List<QueueItem> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
