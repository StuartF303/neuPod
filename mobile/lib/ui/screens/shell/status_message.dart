// SPDX-License-Identifier: MPL-2.0

/// A message in the status bar's title, for about two seconds (UI styles
/// design, "Feedback: three places": the status bar title takes the
/// transient refusals, such as `Already in On-The-Go` or `On-The-Go is
/// full`, which the device shows as toasts). Every `ShellFrame` shows it
/// when its screen gives no message of its own.
library;

import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

/// How long a status bar message stays (the design's "about 2 s", as Now
/// Playing's own messages).
const Duration statusMessageHold = Duration(seconds: 2);

/// The message on show, or null.
class StatusMessage extends Notifier<String?> {
  Timer? _timer;

  @override
  String? build() {
    ref.onDispose(() => _timer?.cancel());
    return null;
  }

  /// Shows [text] for [statusMessageHold]; a newer message replaces it.
  void say(String text) {
    _timer?.cancel();
    state = text;
    _timer = Timer(statusMessageHold, () => state = null);
  }
}

/// The shell's status bar message.
final statusMessageProvider = NotifierProvider<StatusMessage, String?>(
  StatusMessage.new,
);
