// SPDX-License-Identifier: MPL-2.0

// What a queue edit did to the song playing (A), from a capture
// (gapless_join_test.dart): A's end against its mark (late), and how many of
// A's frames came out silent against how many are silent in A itself. Pure
// Dart, so test/integration_support/edit_check_test.dart checks it on
// synthetic captures.
//
// Silence and skipped audio must not net out: a stretch of A skipped next to
// as much silence leaves A's end where its mark puts it, but more silent
// frames than A has. Repeated audio puts A's end late with no silence to
// account for it.

import 'dart:math' as math;

/// A frame is silent when both channels are within 1 of zero (16-bit
/// scale).
bool isSilent(int Function(int frame, int channel) sample, int frame) =>
    sample(frame, 0).abs() <= 1 && sample(frame, 1).abs() <= 1;

/// Silent frames in [from] up to, not including, [to].
int silentFrames(
  int Function(int frame, int channel) sample,
  int from,
  int to,
) {
  var n = 0;
  for (var f = from; f < to; f++) {
    if (isSilent(sample, f)) n++;
  }
  return n;
}

/// One frame of the fixtures' sweep (manifest "signal"): channel 0 at
/// amplitude 0.5, channel 1 at 0.25, frame [i] of the whole signal.
int sweepSample(
  int i,
  int channel, {
  required double f0,
  required double f1,
  required int total,
  required int rate,
}) {
  final k = (f1 - f0) / total;
  final amp = channel == 0 ? 0.5 : 0.25;
  return (amp * 32767 * math.sin(2 * math.pi * (f0 * i + k * i * i / 2) / rate))
      .round();
}

/// Silent frames in the sweep's first [frames] (A of a pair).
int sweepSilentFrames({
  required double f0,
  required double f1,
  required int total,
  required int rate,
  required int frames,
}) => silentFrames(
  (f, c) => sweepSample(f, c, f0: f0, f1: f1, total: total, rate: rate),
  0,
  frames,
);

/// Null when the edit left A whole: its end within [slack] of its mark and
/// no more silent frames than A has (within [slack]); or, when
/// [silenceAllowed] is above 0 (iOS inside the line-up window, the owner's
/// interim limit), late by a silence of at most [silenceAllowed] frames
/// that the extra silent frames account for. Otherwise what went wrong.
///
/// [late]: frames A's end is after its mark (negative: early). [silent]:
/// silent frames in the capture over A. [baselineSilent]: silent frames in
/// A's own source.
String? editVerdict({
  required int late,
  required int silent,
  required int baselineSilent,
  required int slack,
  int silenceAllowed = 0,
}) {
  final extra = silent - baselineSilent;
  if (late < -slack) return 'A ends ${-late} frames early: some of it skipped';
  if (extra > late + slack) {
    return '$extra more silent frames than A has, but A ends only $late '
        'frames late: some of A skipped, hidden by silence';
  }
  if (late <= slack) return null;
  if (silenceAllowed <= 0) {
    return 'A ends $late frames late: played twice, or a silence';
  }
  if (late > silenceAllowed) {
    return 'A ends $late frames late, more than the $silenceAllowed allowed';
  }
  if (extra < late - slack) {
    return 'A ends $late frames late but only $extra more frames are silent: '
        'some of A played twice';
  }
  return null;
}
