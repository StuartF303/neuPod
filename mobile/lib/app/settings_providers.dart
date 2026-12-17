// SPDX-License-Identifier: MPL-2.0

/// Settings that belong to neither the style nor the device view: Resume
/// playing (owner decision 23) and Reset ratings and play counts.
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:neupod/app/providers.dart';
import 'package:neupod/data/db/drift_track_stats_store.dart';
import 'package:neupod/data/settings/resume_playing_setting.dart';

/// Holds Resume playing (On by default), kept in the settings file. This is
/// the Settings row's value; the queue controller reads the file itself
/// when it restores a saved queue (`queueControllerProvider`).
class ResumePlayingNotifier extends Notifier<bool> {
  bool _changed = false;

  /// Completes when the stored value has been read (and applied, unless it
  /// was changed meanwhile). Never completes with an error.
  Future<void> loaded = Future<void>.value();

  @override
  bool build() {
    loaded = _load();
    return true;
  }

  Future<void> _load() async {
    try {
      final on = await readResumePlaying(ref.read(settingsStoreProvider));
      if (!_changed && ref.mounted) state = on;
    } on Object catch (e) {
      debugPrint('neupod: Resume playing not loaded: $e');
    }
  }

  /// Sets it and saves it.
  void set(bool on) {
    _changed = true;
    if (on == state) return;
    state = on;
    unawaited(ref.read(settingsStoreProvider).put(resumePlayingKey, on));
  }
}

/// Resume playing.
final resumePlayingProvider = NotifierProvider<ResumePlayingNotifier, bool>(
  ResumePlayingNotifier.new,
);

/// Clears every rating and play count (`stats.sqlite`), for Settings' Reset
/// ratings and play counts once it has been confirmed.
final statsResetProvider = Provider<Future<void> Function()>(
  (ref) => () async {
    await DriftTrackStatsStore(
      ref.read(libraryDatabaseProvider),
      ref.read(statsDatabaseProvider),
    ).clearAll();
  },
);
