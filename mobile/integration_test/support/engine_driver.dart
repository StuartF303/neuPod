// SPDX-License-Identifier: MPL-2.0

// How the phase 4 tests drive the engine through NeupodAudio: wait for a
// state of one queue, keep a log of every event, capture PCM.

import 'dart:async';
import 'dart:io';

import 'package:neupod_audio/neupod_audio.dart';

import 'wav.dart';

const defaultTimeout = Duration(seconds: 30);

/// How many times a measured play is set up when the output dropped out
/// ([PcmCapture.dropouts]) while it played.
const maxAttempts = 3;

/// Every event about [queueId] from creation on, in order.
class EventLog {
  EventLog(NeupodAudio audio, this.queueId) {
    _sub = audio.events.listen((e) {
      if (e.queueId == queueId) events.add(e);
    });
  }

  final String queueId;
  final List<EngineEvent> events = [];
  late final StreamSubscription<EngineEvent> _sub;

  Future<void> close() => _sub.cancel();

  /// Indexes in the order the engine moved through them, repeats collapsed.
  List<int> get indexes {
    final out = <int>[];
    for (final e in events) {
      final i = e.index;
      if (i != null && (out.isEmpty || out.last != i)) out.add(i);
    }
    return out;
  }
}

class EngineDriver {
  EngineDriver(this.audio);

  final NeupodAudio audio;

  /// Empty, paused, repeat off, gapless on: what each test starts from
  /// (clear keeps repeat and gapless, so they are set back here).
  Future<void> reset() async {
    await audio.clear();
    await audio.setRepeatMode(EngineRepeatMode.off);
    await audio.setGapless(true);
  }

  /// The first engine state about [queueId] that passes [test], now or
  /// later; throws a TimeoutException naming [reason] and the last state.
  Future<EngineEvent> reaches(
    String queueId,
    bool Function(EngineEvent e) test, {
    String? reason,
    Duration timeout = defaultTimeout,
  }) async {
    final found = Completer<EngineEvent>();
    EngineEvent? last;
    void check(EngineEvent e) {
      if (e.queueId != queueId) return;
      last = e;
      if (test(e) && !found.isCompleted) found.complete(e);
    }

    final sub = audio.events.listen(check);
    try {
      check(await audio.getState());
      return await found.future.timeout(
        timeout,
        onTimeout: () => throw TimeoutException(
          '${reason ?? 'state'} not reached; last: ${describe(last)}',
        ),
      );
    } finally {
      await sub.cancel();
    }
  }

  /// That [test] stays false for [duration] (an engine that moves on late
  /// fails it); returns the last state seen.
  Future<EngineEvent> staysFor(
    String queueId,
    bool Function(EngineEvent e) test,
    Duration duration, {
    required String reason,
  }) async {
    EngineEvent? bad;
    EngineEvent? last;
    final sub = audio.events.listen((e) {
      if (e.queueId != queueId) return;
      last = e;
      if (test(e)) bad ??= e;
    });
    try {
      await Future<void>.delayed(duration);
      final now = await audio.getState();
      if (now.queueId == queueId && test(now)) bad ??= now;
      if (bad != null) {
        throw StateError('$reason, but saw ${describe(bad)}');
      }
      return last ?? now;
    } finally {
      await sub.cancel();
    }
  }

  static String describe(EngineEvent? e) => e == null
      ? 'no event'
      : 'queue ${e.queueId}, index ${e.index}, status ${e.status.name}, '
            'playWhenReady ${e.playWhenReady}, isPlaying ${e.isPlaying}, '
            'position ${e.positionMs}, start ${e.startCount}, '
            'round ${e.round}, repeat ${e.repeatMode.name}, '
            'error ${e.errorMessage}';

  /// Starts a capture to a new file, runs [run] (which starts playback),
  /// and returns the parsed capture once [run] has returned. The capture is
  /// stopped even if [run] throws.
  Future<CapturedPcm> capture(
    String name,
    Future<void> Function() run, {
    Duration max = const Duration(seconds: 20),
  }) async {
    final path = '${Directory.systemTemp.path}/neupod_capture/$name.wav';
    await File(path).parent.create(recursive: true);
    if (File(path).existsSync()) File(path).deleteSync();
    await audio.startPcmCapture(path, maxDuration: max);
    PcmCapture? info;
    try {
      await run();
    } finally {
      info = await audio.stopPcmCapture();
    }
    if (info == null) {
      throw StateError('stopPcmCapture returned null: no capture was running');
    }
    return CapturedPcm(info, await WavPcm.read(info.path));
  }
}

extension PlayCaptured on EngineDriver {
  /// Sets [items] as queue [queueId] (repeat off), captures, plays to the end
  /// ([EngineStatus.ended]) and returns the capture.
  Future<CapturedPcm> playToEnd(
    String queueId,
    List<EngineItem> items, {
    Duration timeout = defaultTimeout,
  }) => capture(queueId, () async {
    await audio.setRepeatMode(EngineRepeatMode.off);
    await audio.setQueue(queueId, items);
    await audio.play();
    await reaches(
      queueId,
      (e) => e.status == EngineStatus.ended,
      reason: 'the queue played to its end',
      timeout: timeout,
    );
  });
}

extension Undisturbed on EngineDriver {
  /// Runs [attempt] (which plays the case with capture on and returns the
  /// capture) until a capture has no dropout, and returns that one; at most
  /// [maxAttempts] times, with [reset] after each disturbed one. See
  /// [untilUndisturbed].
  Future<CapturedPcm> undisturbed(
    String what,
    Future<CapturedPcm> Function() attempt,
  ) => untilUndisturbed(what, () async {
    final cap = await attempt();
    return (cap, cap.info);
  }, reset: reset);
}

/// Runs [attempt] (which sets the case up from scratch, plays it under a
/// PCM capture, and returns what it measured with that capture) until a
/// capture has no dropout, and returns what that attempt measured; at most
/// [maxAttempts] times, calling [reset] after each disturbed one.
///
/// A dropout is an audio overload: the system's output thread skipped a
/// render cycle and that stretch of the entry was never rendered
/// ([PcmCapture.dropouts], iOS; a loaded CI simulator logs "IOWorkLoop:
/// skipping cycle due to overload"). Such a play is not the engine's whole
/// output (and ends that much early by the clock), so it is not measured:
/// the case is set up again. What an attempt with no dropout measured is
/// returned for the caller's checks, which fail the test as they would on
/// the first attempt. Every attempt with a dropout is printed (`DROPOUT`),
/// and if all of them had one the test fails ("nothing measured").
///
/// [stallOf], for a play timed by the wall clock: how long the app's main
/// thread stood still during the attempt ([watchingStalls]). An attempt
/// with a stall over [maxStall] is not measured either, and is printed
/// (`STALL`); the same three attempts in all.
Future<T> untilUndisturbed<T>(
  String what,
  Future<(T, PcmCapture)> Function() attempt, {
  required Future<void> Function() reset,
  Duration Function(T result)? stallOf,
}) async {
  final seen = <String>[];
  for (var i = 1; i <= maxAttempts; i++) {
    final (result, cap) = await attempt();
    final stall = stallOf?.call(result);
    final stalled = stall != null && stall > maxStall;
    if (cap.dropouts.isEmpty && !stalled) return result;
    final String line;
    if (cap.dropouts.isNotEmpty) {
      line =
          'attempt $i of $maxAttempts: the output dropped out at capture '
          'frame(s) ${cap.dropouts}';
      // ignore: avoid_print
      print('DROPOUT $what: $line; setting the case up again');
    } else {
      line =
          'attempt $i of $maxAttempts: the main thread stood still for '
          '${stall!.inMilliseconds} ms';
      // ignore: avoid_print
      print('STALL $what: $line; setting the case up again');
    }
    seen.add(line);
    await reset();
  }
  throw StateError(
    '$what: the output dropped out or the main thread stalled in every '
    'attempt, nothing measured: ${seen.join('; ')}',
  );
}

/// The longest the main thread may stand still in a play timed by the
/// wall clock ([untilUndisturbed] `stallOf`).
const maxStall = Duration(milliseconds: 500);

/// iOS, under `xcodebuild test`: waits (at most 20 s) for XCTest to load its
/// test bundle into the app, then for the main thread to run 1 s with no
/// stall over 100 ms (at most 10 s more), and says what it saw. XCTest
/// starts its session inside the app on the main thread some seconds after
/// launch, usually during a file's warm-up but on CI once 6 s and once
/// 8.6 s in, in the middle of the timed plays (`Test Suite 'All tests'
/// started`), standing the main thread still for up to about 2 s. A timed
/// test calls this in setUpAll so that it times the engine, not XCTest.
Future<String> afterXcTestStarted(NeupodAudio audio) async {
  final clock = Stopwatch()..start();
  var state = await audio.debugEngine('xctest');
  while (state == 'pending' && clock.elapsed < const Duration(seconds: 20)) {
    await Future<void>.delayed(const Duration(milliseconds: 100));
    state = await audio.debugEngine('xctest');
  }
  final loadedAt = clock.elapsedMilliseconds;
  if (state == 'none') return 'not under XCTest';
  final quietBy = clock.elapsed + const Duration(seconds: 10);
  var stall = Duration.zero;
  do {
    (_, stall) = await watchingStalls(
      () => Future<void>.delayed(const Duration(seconds: 1)),
    );
  } while (stall > const Duration(milliseconds: 100) &&
      clock.elapsed < quietBy);
  return 'XCTest bundle $state after $loadedAt ms; main thread quiet '
      '(last stall ${stall.inMilliseconds} ms) after '
      '${clock.elapsedMilliseconds} ms';
}

/// Runs [run] and returns its result with the longest time the Dart event
/// loop went without running meanwhile (a 20 ms periodic timer's longest
/// gap between ticks).
///
/// On iOS Dart runs on the app's main thread (Flutter's merged platform and
/// UI threads), the thread that also runs the engine's completions and
/// sends its events, so while it stands still an `ended` cannot reach the
/// test, and the wall clock runs on. CI saw this when XCTest started its
/// session inside the app process (`Test Suite 'All tests' started`) in
/// the middle of a timed play, instead of during the warm-up as usual: a
/// 0.5 s ALAC file measured 2.17 s with no dropout. A stall the engine
/// itself caused on the main thread looks the same, so a stall in every
/// attempt still fails the test.
Future<(T, Duration)> watchingStalls<T>(Future<T> Function() run) async {
  final clock = Stopwatch()..start();
  var last = Duration.zero;
  var longest = Duration.zero;
  void tick() {
    final now = clock.elapsed;
    if (now - last > longest) longest = now - last;
    last = now;
  }

  final timer = Timer.periodic(const Duration(milliseconds: 20), (_) => tick());
  try {
    final result = await run();
    tick();
    return (result, longest);
  } finally {
    timer.cancel();
  }
}

/// Runs [run] under a PCM capture to [path] (replaced) and returns its
/// result with the capture; the capture is stopped even if [run] throws.
/// For a play measured by the clock or the events, whose capture is read
/// only for its dropouts ([untilUndisturbed]): by default the capture does
/// not hold the engine at the end of the queue, so the engine stops and
/// deactivates the session before reporting `ended`, as it does without a
/// capture, and a test timing the end times all of it. [holdAtEnd] true
/// for a capture whose file is read to its end (the tail must reach it).
Future<(T, PcmCapture)> underCapture<T>(
  NeupodAudio audio,
  String path,
  Future<T> Function() run, {
  Duration max = const Duration(seconds: 20),
  bool holdAtEnd = false,
}) async {
  await File(path).parent.create(recursive: true);
  if (File(path).existsSync()) File(path).deleteSync();
  await audio.startPcmCapture(path, maxDuration: max, holdAtEnd: holdAtEnd);
  final T result;
  PcmCapture? cap;
  try {
    result = await run();
  } finally {
    cap = await audio.stopPcmCapture();
  }
  if (cap == null) {
    throw StateError('stopPcmCapture returned null: no capture was running');
  }
  return (result, cap);
}

class CapturedPcm {
  CapturedPcm(this.info, this.wav);

  /// What the engine says it wrote (rate, frames, marks).
  final PcmCapture info;

  /// What the file holds.
  final WavPcm wav;

  /// Frame of the capture where entry [itemId] starts, or null.
  int? markOf(String itemId) {
    for (final m in info.marks) {
      if (m.itemId == itemId) return m.frame;
    }
    return null;
  }
}
