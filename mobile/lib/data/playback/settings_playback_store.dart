// SPDX-License-Identifier: MPL-2.0

import 'package:neupod/domain/playback/playback_modes.dart';
import 'package:neupod/domain/playback/player_state.dart';
import 'package:neupod/domain/settings/settings_store.dart';

/// The saved shuffle, repeat and gapless settings, as keys of the app's
/// settings file (`SettingsStore`, backed up with the rest, owner decision
/// 20): `playback.shuffle` (true or false), `playback.repeat` (`off`, `one`
/// or `all`) and `playback.gapless` (true or false). A missing or unreadable
/// value is the firmware's default (off, off, on).
class SettingsPlaybackStore implements PlaybackSettingsStore {
  SettingsPlaybackStore(this.store);

  final SettingsStore store;

  static const shuffleKey = 'playback.shuffle';
  static const repeatKey = 'playback.repeat';
  static const gaplessKey = 'playback.gapless';

  @override
  Future<PlaybackModes> load() async {
    final all = await store.read();
    final shuffle = all[shuffleKey];
    final repeat = RepeatMode.values.asNameMap()[all[repeatKey]];
    final gapless = all[gaplessKey];
    return PlaybackModes(
      shuffle: shuffle is bool ? shuffle : false,
      repeat: repeat ?? RepeatMode.off,
      gapless: gapless is bool ? gapless : true,
    );
  }

  @override
  Future<void> save(PlaybackModes modes) async {
    await store.put(shuffleKey, modes.shuffle);
    await store.put(repeatKey, modes.repeat.name);
    await store.put(gaplessKey, modes.gapless);
  }
}
