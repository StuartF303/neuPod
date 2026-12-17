// SPDX-License-Identifier: MPL-2.0

/// The neuPod audio engine: a thin bridge to Media3 ExoPlayer inside a
/// MediaSessionService on Android, and to AVAudioEngine with the system media
/// controls on iOS (docs/app/decisions/0001-audio-engine.md and
/// 0002-media-session.md).
///
/// The app's audio layer (`mobile/lib/audio/`) wraps this in the domain's
/// `Player` interface; nothing else should use it directly.
library;

import 'dart:async';

import 'package:flutter/foundation.dart';

import 'package:neupod_audio/src/messages.g.dart';

export 'package:neupod_audio/src/messages.g.dart'
    show
        EngineEvent,
        EngineFormat,
        EngineItem,
        EngineOutput,
        EngineQueue,
        EngineRepeatMode,
        EngineRoute,
        EngineStatus,
        EngineStopReason,
        PcmCapture,
        PcmCaptureMark,
        SessionInfo;

/// Commands to the native engine and its stream of [EngineEvent]s.
///
/// One instance per app: the native side has one engine and one media
/// session.
class NeupodAudio {
  NeupodAudio({@visibleForTesting AudioHostApi? hostApi})
    : _host = hostApi ?? AudioHostApi() {
    _registered = this;
    AudioFlutterApi.setUp(_Receiver(_events));
  }

  /// The instance whose handler receives native events: the newest one.
  static NeupodAudio? _registered;

  final AudioHostApi _host;
  final StreamController<EngineEvent> _events =
      StreamController<EngineEvent>.broadcast();

  /// Every change of state the engine reports, in order.
  Stream<EngineEvent> get events => _events.stream;

  /// Replaces the queue; [queueId] comes back in every [EngineEvent] about
  /// it (see [EngineEvent.queueId]).
  Future<void> setQueue(
    String queueId,
    List<EngineItem> items, {
    int startIndex = 0,
    int startPositionMs = 0,
  }) => _host.setQueue(queueId, items, startIndex, startPositionMs);

  /// The queue edits take an optional guard (see the contract): with
  /// [expectedItemId], the edit is applied only while that entry is
  /// current in round [expectedRound]; otherwise it throws a
  /// PlatformException with code `stale-queue` and changes nothing.
  Future<void> insert(
    int index,
    List<EngineItem> items, {
    String? expectedItemId,
    int? expectedRound,
  }) => _host.insert(index, items, expectedItemId, expectedRound);

  Future<void> remove(
    int index, {
    String? expectedItemId,
    int? expectedRound,
  }) => _host.remove(index, expectedItemId, expectedRound);

  /// Removes entries [start] up to, not including, [end] at once.
  Future<void> removeRange(
    int start,
    int end, {
    String? expectedItemId,
    int? expectedRound,
  }) => _host.removeRange(start, end, expectedItemId, expectedRound);

  Future<void> move(
    int from,
    int to, {
    String? expectedItemId,
    int? expectedRound,
  }) => _host.move(from, to, expectedItemId, expectedRound);

  Future<void> clear() => _host.clear();

  /// The engine's queue, to adopt one the Android service kept playing.
  Future<EngineQueue> getQueue() => _host.getQueue();

  /// Repeat, applied natively (the lock screen's Next and the end of a
  /// track reach the engine without Dart).
  Future<void> setRepeatMode(EngineRepeatMode mode) =>
      _host.setRepeatMode(mode);

  /// The order of the round after [afterRound], as entry ids; null for the
  /// same order. Dropped by any queue change; refused with `stale-round`
  /// once the engine's round has moved past [afterRound] (see the contract).
  Future<void> setNextRound(int afterRound, List<String>? itemIds) =>
      _host.setNextRound(afterRound, itemIds);

  Future<void> setGapless(bool on) => _host.setGapless(on);

  Future<void> play() => _host.play();

  Future<void> pause() => _host.pause();

  Future<void> seekTo(int positionMs) => _host.seekTo(positionMs);

  Future<void> skipTo(int index) => _host.skipTo(index);

  Future<void> skipToNext() => _host.skipToNext();

  Future<void> skipToPrevious() => _host.skipToPrevious();

  Future<EngineEvent> getState() => _host.getState();

  /// What the lock screen and notification currently show.
  Future<SessionInfo> getSessionInfo() => _host.getSessionInfo();

  /// Test hook, debug builds only: records the engine's rendered PCM to a
  /// WAV file at [path] for at most [maxDuration], or until
  /// [stopPcmCapture]. For the gapless join and decode checksum tests. In a
  /// release build it throws without reaching the engine (which has the
  /// capture compiled out or inert as well).
  ///
  /// [holdAtEnd]: see [AudioHostApi.startPcmCapture]; false for a capture
  /// kept only for its dropouts under a play timed by the clock.
  Future<void> startPcmCapture(
    String path, {
    required Duration maxDuration,
    bool holdAtEnd = true,
  }) {
    if (kReleaseMode) {
      return Future.error(
        UnsupportedError('PCM capture is for debug builds only'),
      );
    }
    return _host.startPcmCapture(path, maxDuration.inMilliseconds, holdAtEnd);
  }

  /// Ends a capture and describes the file written; null if none ran.
  Future<PcmCapture?> stopPcmCapture() {
    if (kReleaseMode) return Future.value();
    return _host.stopPcmCapture();
  }

  /// Test hooks, debug builds only (iOS), for the engine's handling of the
  /// system stopping it; returns what was done. [action] is one of:
  ///
  /// - `configurationChange`: the engine stopped under the node, then the
  ///   configuration change, in the order that races.
  /// - `stopOnly`: the engine stopped with no notification.
  /// - `earlyCompletion`: the current segment's completion delivered while
  ///   the node still plays it.
  /// - `freezeNode`: the engine's reading of the node's time pinned (a fake
  ///   of a node whose time stops while it says it plays), then the
  ///   completion delivered early.
  /// - `failNextStart`: the next start of the output fails (cleared by
  ///   [clear]).
  /// - `mediaServicesReset`: the media services reset notification posted.
  /// - `ioBuffer:<seconds>`: the session's IO buffer preference (about
  ///   0.093 when locked in the background); the reply gives what the
  ///   session gave and the preference before.
  Future<String> debugEngine(String action) {
    if (kReleaseMode) {
      return Future.error(UnsupportedError('A debug-only test hook'));
    }
    return _host.debugEngine(action);
  }

  /// Stops listening for events. The native engine keeps running (it belongs
  /// to the media session, which outlives the Flutter engine on Android).
  ///
  /// The handler is cleared only if it is still this instance's, so
  /// disposing an old instance never cuts off a newer one.
  Future<void> dispose() async {
    if (identical(_registered, this)) {
      _registered = null;
      AudioFlutterApi.setUp(null);
    }
    await _events.close();
  }
}

class _Receiver implements AudioFlutterApi {
  _Receiver(this._sink);

  final StreamController<EngineEvent> _sink;

  @override
  void onEvent(EngineEvent event) {
    if (!_sink.isClosed) _sink.add(event);
  }
}
