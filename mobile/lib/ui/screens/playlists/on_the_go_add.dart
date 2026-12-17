// SPDX-License-Identifier: MPL-2.0

/// `Add to On-The-Go`, from a row's menu and from Now Playing's page 2 (owner
/// decision 22): the songs go to On-The-Go, never to the play queue.
///
/// What the device says after an add (`p2_otg_poll` in
/// `app/ui/ui_nowplaying.c`) goes to the UI styles design's places, since the
/// app has no toasts:
///
/// | Device toast | Here |
/// | --- | --- |
/// | `Added to On-The-Go` | the row flashes with a tick |
/// | `Already in On-The-Go`, `On-The-Go is full`, `Can't add this` | the status bar title (a transient refusal) |
/// | `Card error` (`PLS_ERROR`: the file was not written) | a centred panel (something was lost) |
///
/// Several songs at once (an album) are added as that many adds would be:
/// any added is a success; if On-The-Go filled up on the way, the status
/// bar says `On-The-Go is full` as well.
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:neupod/app/playlist_providers.dart';
import 'package:neupod/domain/library_view/library_view.dart';
import 'package:neupod/domain/playlists/playlist.dart';
import 'package:neupod/ui/screens/shell/shell_state.dart';
import 'package:neupod/ui/screens/shell/status_message.dart';

/// The panel's words when On-The-Go could not be written.
const String onTheGoSaveFailedTitle = "Can't add";
const String onTheGoSaveFailedMessage = "On-The-Go couldn't be saved.";

/// Where an add's outcome is shown.
@immutable
class OnTheGoFeedback {
  /// An outcome.
  const OnTheGoFeedback({required this.worked, this.say, this.panel = false});

  /// At least one song went in: the row flashes with a tick.
  final bool worked;

  /// Words for the status bar title, or null.
  final String? say;

  /// The list was not written: a panel.
  final bool panel;
}

/// Where [r]'s outcome goes.
OnTheGoFeedback onTheGoFeedback(OnTheGoAdd r) => switch (r.status) {
  PlaylistStatus.ok => OnTheGoFeedback(
    worked: true,
    say: r.leftOut > 0 ? PlaylistStatus.full.text : null,
  ),
  PlaylistStatus.error => const OnTheGoFeedback(worked: false, panel: true),
  _ => OnTheGoFeedback(worked: false, say: r.status.text),
};

/// Shows a panel saying On-The-Go was not written.
void showOnTheGoSaveFailed(WidgetRef ref) => unawaited(
  ref
      .read(shellProvider.notifier)
      .showPanel(
        title: onTheGoSaveFailedTitle,
        message: onTheGoSaveFailedMessage,
      ),
);

/// Adds [songs] to On-The-Go and says how it went; true when the row should
/// flash with a tick.
Future<bool> addToOnTheGo(WidgetRef ref, List<Song> songs) async {
  OnTheGoAdd r;
  try {
    r = await ref.read(playlistActionsProvider).addToOnTheGo(songs);
  } on Object catch (e) {
    debugPrint('neupod: add to On-The-Go failed: $e');
    r = const OnTheGoAdd(status: PlaylistStatus.error);
  }
  final f = onTheGoFeedback(r);
  if (f.say != null) ref.read(statusMessageProvider.notifier).say(f.say!);
  if (f.panel) showOnTheGoSaveFailed(ref);
  return f.worked;
}
