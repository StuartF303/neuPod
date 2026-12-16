// SPDX-License-Identifier: MPL-2.0

import 'package:neupod/domain/settings/settings_store.dart';

/// Resume playing (owner decision 23), as on the device (the firmware's
/// `player_resume_autoplay`): the queue, the song and the position always
/// come back (decision 0017); On carries on playing if it was playing, Off
/// comes back paused. On by default. Kept in the app's settings file under
/// this key as `true` or `false`.
const String resumePlayingKey = 'playback.resume';

/// Resume playing as stored in [all]: On unless the stored value is `false`
/// (a missing or unreadable value is the default, On).
bool resumePlayingFrom(Map<String, Object?> all) {
  final v = all[resumePlayingKey];
  return v is bool ? v : true;
}

/// Resume playing as [store] holds it. Never throws: a store that cannot be
/// read is the default, On.
Future<bool> readResumePlaying(SettingsStore store) async {
  try {
    return resumePlayingFrom(await store.read());
  } on Object {
    return true;
  }
}
