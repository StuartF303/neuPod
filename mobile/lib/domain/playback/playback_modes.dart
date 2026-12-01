// SPDX-License-Identifier: MPL-2.0

/// The saved playback settings, as the firmware keeps them
/// (`app/runtime/player.c`: `player_shuffle`, `player_repeat`,
/// `player_gapless_enabled`): shuffle off, repeat off and gapless on by
/// default. Shuffle and repeat are applied to every new queue; gapless to
/// the engine.
library;

import 'package:neupod/domain/playback/player_state.dart';

/// Shuffle, repeat and gapless.
final class PlaybackModes {
  const PlaybackModes({
    this.shuffle = false,
    this.repeat = RepeatMode.off,
    this.gapless = true,
  });

  /// The firmware's defaults.
  static const defaults = PlaybackModes();

  /// Shuffle songs (`PQ_SHUFFLE_SONGS`) or off.
  final bool shuffle;
  final RepeatMode repeat;
  final bool gapless;

  PlaybackModes copyWith({bool? shuffle, RepeatMode? repeat, bool? gapless}) =>
      PlaybackModes(
        shuffle: shuffle ?? this.shuffle,
        repeat: repeat ?? this.repeat,
        gapless: gapless ?? this.gapless,
      );

  @override
  bool operator ==(Object other) =>
      other is PlaybackModes &&
      other.shuffle == shuffle &&
      other.repeat == repeat &&
      other.gapless == gapless;

  @override
  int get hashCode => Object.hash(shuffle, repeat, gapless);

  @override
  String toString() =>
      'PlaybackModes(shuffle: $shuffle, repeat: ${repeat.name}, '
      'gapless: $gapless)';
}

/// The repeat cycle of the device's Now Playing and Settings
/// (`app/ui/ui_nowplaying.c`, `app/ui/ui_settings.c`): Off, One, All, Off.
RepeatMode nextRepeat(RepeatMode mode) => switch (mode) {
  RepeatMode.off => RepeatMode.one,
  RepeatMode.one => RepeatMode.all,
  RepeatMode.all => RepeatMode.off,
};

/// Where the saved modes live. Never throws: unreadable is the defaults,
/// and a failed write is dropped.
abstract interface class PlaybackSettingsStore {
  Future<PlaybackModes> load();

  Future<void> save(PlaybackModes modes);
}
