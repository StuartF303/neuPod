// SPDX-License-Identifier: MPL-2.0

// The join test's verdict on what a queue edit did to the song playing
// (integration_test/support/edit_check.dart), on synthetic captures: A's
// sweep with a stretch skipped, silenced, played twice, or skipped next to
// as much silence (#215's final review: the two must not net out).

import 'package:flutter_test/flutter_test.dart';

import '../../integration_test/support/edit_check.dart';

const _rate = 44100, _total = 40000, _a = 30000, _at = 10000, _k = 1024;

List<List<int>> _source(int from, int to) => [
  for (var i = from; i < to; i++)
    [
      for (var c = 0; c < 2; c++)
        sweepSample(i, c, f0: 300, f1: 3000, total: _total, rate: _rate),
    ],
];

final _silence = [
  for (var i = 0; i < _k; i++) [0, 0],
];

/// The verdict on [capture] (A's frames as played, from its mark at 0),
/// with [silenceAllowed] as the interim limit.
String? _verdict(List<List<int>> capture, {int silenceAllowed = 0}) {
  // A's end, by its last 128 frames, as the join test finds it.
  final tail = _source(_a - 128, _a);
  var end = -1;
  for (var f = 0; f + 128 <= capture.length && end < 0; f++) {
    var same = true;
    for (var i = 0; i < 128 && same; i++) {
      same = capture[f + i][0] == tail[i][0] && capture[f + i][1] == tail[i][1];
    }
    if (same) end = f + 128;
  }
  expect(end, isNonNegative, reason: 'A\'s tail not found');
  final late = end - _a;
  return editVerdict(
    late: late,
    silent: silentFrames((f, c) => capture[f][c], 0, end),
    baselineSilent: sweepSilentFrames(
      f0: 300,
      f1: 3000,
      total: _total,
      rate: _rate,
      frames: _a,
    ),
    slack: 44,
    silenceAllowed: silenceAllowed,
  );
}

void main() {
  test('A played straight through passes', () {
    expect(_verdict(_source(0, _a)), isNull);
  });

  test('a 1024-frame skip next to 1024 frames of silence fails, even with '
      'the interim allowance: they do not net out', () {
    final capture = [..._source(0, _at), ..._silence, ..._source(_at + _k, _a)];
    expect(capture, hasLength(_a), reason: 'A ends where its mark puts it');
    expect(_verdict(capture), contains('skipped'));
    expect(_verdict(capture, silenceAllowed: 2048), contains('skipped'));
  });

  test('a skip alone fails', () {
    final capture = [..._source(0, _at), ..._source(_at + _k, _a)];
    expect(_verdict(capture), contains('early'));
    expect(_verdict(capture, silenceAllowed: 2048), contains('early'));
  });

  test('a stretch played twice fails, even with the interim allowance', () {
    final capture = [..._source(0, _at + _k), ..._source(_at, _a)];
    expect(_verdict(capture), isNotNull);
    expect(_verdict(capture, silenceAllowed: 2048), contains('twice'));
  });

  test('a silence alone fails strictly, passes within the interim allowance '
      'only', () {
    final capture = [..._source(0, _at), ..._silence, ..._source(_at, _a)];
    expect(_verdict(capture), isNotNull);
    expect(_verdict(capture, silenceAllowed: 2048), isNull);
    expect(_verdict(capture, silenceAllowed: 512), contains('more than'));
  });
}
