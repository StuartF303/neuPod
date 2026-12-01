// SPDX-License-Identifier: MPL-2.0

// The alignment-window procedure of integration_test/assets/audio/README.md
// (manifest `align` and `join_window`): normalised correlation of the
// manifest's source samples with the decoded frames, at lags -lag_search to
// +lag_search, both channels together.

import 'dart:math';

import 'wav.dart';

class LagResult {
  LagResult(this.bestLag, this.bestCorrelation, this.bestOtherCorrelation);

  /// The lag with the highest correlation.
  final int bestLag;
  final double bestCorrelation;

  /// The best correlation among the lags other than [bestLag].
  final double bestOtherCorrelation;

  @override
  String toString() =>
      'best lag $bestLag, correlation '
      '${bestCorrelation.toStringAsFixed(4)} '
      '(best other ${bestOtherCorrelation.toStringAsFixed(4)})';
}

/// [base] is the capture frame where the decoded file (or track A) starts.
/// [window] is a manifest `align` or `join_window` map. [pcm] frames count
/// from the first frame of the decoded file, or of track A for a pair.
LagResult lagCorrelation(
  WavPcm pcm,
  Map<String, dynamic> window, {
  int base = 0,
}) {
  const needed = ['first_frame', 'length', 'lag_search', 'ch0', 'ch1'];
  final missing = [
    for (final k in needed)
      if (window[k] == null) k,
  ];
  if (missing.isNotEmpty) {
    throw StateError(
      'the manifest window has no $missing (has ${window.keys.toList()}): '
      'only lossy windows carry the lag fields; a lossless one is compared '
      'sample for sample',
    );
  }
  final first = window['first_frame'] as int;
  final length = window['length'] as int;
  final search = window['lag_search'] as int;
  final src = [
    (window['ch0'] as List).cast<num>(),
    (window['ch1'] as List).cast<num>(),
  ];
  if (pcm.channels != 2) {
    throw StateError(
      'the alignment window is stereo; capture has '
      '${pcm.channels} channel(s)',
    );
  }
  if (first - search < 0 || base + first + length + search > pcm.frames) {
    throw StateError(
      'capture has ${pcm.frames} frames, the window needs '
      '${first - search} .. ${first + length + search}',
    );
  }
  var sumYY = 0.0;
  for (var c = 0; c < 2; c++) {
    for (var i = 0; i < length; i++) {
      sumYY += src[c][i] * src[c][i];
    }
  }
  final corr = <int, double>{};
  for (var lag = -search; lag <= search; lag++) {
    var xy = 0.0, xx = 0.0;
    for (var i = 0; i < length; i++) {
      for (var c = 0; c < 2; c++) {
        final x = pcm.samples[(base + first + lag + i) * 2 + c] * 32768;
        xy += x * src[c][i];
        xx += x * x;
      }
    }
    corr[lag] = xx == 0 || sumYY == 0 ? 0 : xy / sqrt(xx * sumYY);
  }
  var bestLag = 0;
  var best = -2.0;
  corr.forEach((lag, v) {
    if (v > best) {
      best = v;
      bestLag = lag;
    }
  });
  var other = -2.0;
  corr.forEach((lag, v) {
    if (lag != bestLag && v > other) other = v;
  });
  return LagResult(bestLag, best, other);
}
