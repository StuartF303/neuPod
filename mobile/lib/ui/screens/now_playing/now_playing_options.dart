// SPDX-License-Identifier: MPL-2.0

/// Now Playing's design-gate switches, and the few things it keeps until the
/// phases that own them land.
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:neupod/app/library_view_providers.dart';
import 'package:neupod/app/playback_providers.dart';
import 'package:neupod/app/providers.dart';
import 'package:neupod/domain/library_view/library_view.dart';
import 'package:neupod/domain/playback/playback_modes.dart';
import 'package:neupod/domain/playback/player_state.dart';
import 'package:neupod/domain/playback/queue_controller.dart';
import 'package:neupod/domain/wheel/system_volume_port.dart';
import 'package:neupod/ui/components/status_bar.dart';

/// Where the rating stars go. The mock-ups have none and the specification
/// requires them, so the owner picks at the gate; both are built.
enum RatingPlacement {
  /// Candidate 1: a Rating row on page 2 only (the firmware's NP-3). Page 1
  /// is as drawn in the mock-ups.
  page2,

  /// Candidate 2: the stars also show at rest, under the format line, as a
  /// display. They are still set on page 2: on page 1 the wheel is the
  /// volume.
  belowFormat,
}

/// The rating placement switch.
class RatingPlacementNotifier extends Notifier<RatingPlacement> {
  @override
  RatingPlacement build() => RatingPlacement.page2;

  /// Chooses a placement.
  void set(RatingPlacement value) => state = value;
}

/// The chosen rating placement.
final ratingPlacementProvider =
    NotifierProvider<RatingPlacementNotifier, RatingPlacement>(
      RatingPlacementNotifier.new,
    );

/// Shuffle and repeat as Now Playing's page 2 shows and sets them: the
/// saved modes of the queue controller (`playbackModesProvider`), applied
/// to the queue playing and every new one. Ratings are the library's
/// (decision 0011, `trackStatsProvider`).
@immutable
class PlaybackChoices {
  /// The choices.
  const PlaybackChoices({this.shuffle = false, this.repeat = RepeatState.off});

  /// Shuffle is on.
  final bool shuffle;

  /// Repeat off, all or one.
  final RepeatState repeat;

  /// A copy with other values.
  PlaybackChoices copyWith({bool? shuffle, RepeatState? repeat}) =>
      PlaybackChoices(
        shuffle: shuffle ?? this.shuffle,
        repeat: repeat ?? this.repeat,
      );
}

/// The status bar's repeat glyph for [mode] (the device's: `repeat` for
/// all, `repeat-1` for one).
RepeatState repeatStateOf(RepeatMode mode) => switch (mode) {
  RepeatMode.off => RepeatState.off,
  RepeatMode.one => RepeatState.one,
  RepeatMode.all => RepeatState.all,
};

/// Holds the [PlaybackChoices], following the controller's saved modes.
class PlaybackChoicesNotifier extends Notifier<PlaybackChoices> {
  @override
  PlaybackChoices build() {
    final modes = ref.watch(playbackModesProvider).value;
    if (modes == null) return stateOrNull ?? const PlaybackChoices();
    return PlaybackChoices(
      shuffle: modes.shuffle,
      repeat: repeatStateOf(modes.repeat),
    );
  }

  QueueController get _controller => ref.read(queueControllerProvider);

  /// Shuffle on or off (`player_set_shuffle`).
  void toggleShuffle() {
    state = state.copyWith(shuffle: !state.shuffle);
    unawaited(_controller.setShuffle(state.shuffle));
  }

  /// Repeat off, then one, then all, then off: the device's cycle
  /// (`ui_nowplaying.c`, `ui_settings.c`).
  void cycleRepeat() {
    final next = nextRepeat(_controller.modes.repeat);
    state = state.copyWith(repeat: repeatStateOf(next));
    unawaited(_controller.setRepeat(next));
  }
}

/// Shuffle and repeat.
final playbackChoicesProvider =
    NotifierProvider<PlaybackChoicesNotifier, PlaybackChoices>(
      PlaybackChoicesNotifier.new,
    );

/// The last time the system volume would not move, for the gate and debug
/// builds (owner decision 10: if the platform's way of setting the volume
/// stops working, the fallback is the owner's to choose, so it must be seen).
@immutable
class VolumeFailure {
  /// A failure of [status], the [count]th since the app started.
  const VolumeFailure(this.status, this.count, {this.error});

  /// Why it did not move; null when the port threw instead ([error]).
  final SystemVolumeStatus? status;

  /// What the port threw, if it did.
  final Object? error;

  /// How many steps have failed.
  final int count;

  @override
  String toString() =>
      'Volume step failed: ${status?.name ?? 'error: $error'} (x$count)';
}

/// Holds the latest [VolumeFailure], null while every step worked.
class VolumeFailureNotifier extends Notifier<VolumeFailure?> {
  @override
  VolumeFailure? build() => null;

  /// Records a failed step.
  void record(SystemVolumeStatus? status, {Object? error}) {
    state = VolumeFailure(status, (state?.count ?? 0) + 1, error: error);
    debugPrint('neupod: $state');
  }

  /// Forgets the failure (a step worked again).
  void clear() => state = null;
}

/// The latest system-volume failure, if any: the gate shows it.
final volumeFailureProvider =
    NotifierProvider<VolumeFailureNotifier, VolumeFailure?>(
      VolumeFailureNotifier.new,
    );

/// Where the song playing lives in the library, for page 2's Go to album and
/// Go to artist (`player_now_handle()` and `library_track_ids()` in the
/// firmware): its album, and the album's artist. The artist is null for a
/// compilation, as the firmware's `artist_id` is `LIB_NONE` there.
@immutable
class PlayingPlace {
  /// A place.
  const PlayingPlace({this.album, this.artist});

  /// The song's album, or null when the song is not in the library.
  final Album? album;

  /// The album's artist, or null (not in the library, or a compilation).
  final Artist? artist;
}

/// The [PlayingPlace] of the song now loaded; an empty one while nothing is
/// loaded or the song is not in the library.
final playingPlaceProvider = FutureProvider<PlayingPlace>((ref) async {
  final id = ref.watch(playerStateProvider.select((s) => s.value?.current?.id));
  if (id == null) return const PlayingPlace();
  final library = await ref.watch(libraryViewProvider.future);
  final song = await library.song(id);
  if (song == null) return const PlayingPlace();
  final album = (await library.album(song.albumId))?.album;
  final artistId = album?.artistId;
  final artist = artistId == null || (album?.compilation ?? false)
      ? null
      : await library.artist(artistId);
  return PlayingPlace(album: album, artist: artist);
});
