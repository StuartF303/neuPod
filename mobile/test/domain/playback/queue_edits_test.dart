// SPDX-License-Identifier: MPL-2.0

import 'package:flutter_test/flutter_test.dart';
import 'package:neupod/domain/playback/queue_edits.dart';

void main() {
  test('list edits', () {
    expect(insertedAt([1, 2, 3], 1, [9, 8]), [1, 9, 8, 2, 3]);
    expect(insertedAt([1, 2], 2, [9]), [1, 2, 9]);
    expect(removedAt([1, 2, 3], 1), [1, 3]);
    expect(moved([1, 2, 3, 4], 0, 2), [2, 3, 1, 4]);
    expect(moved([1, 2, 3, 4], 3, 1), [1, 4, 2, 3]);
  });

  test('an insert before the current entry moves it along', () {
    expect(indexAfterInsert(2, 0, 3), 5);
    expect(indexAfterInsert(2, 2, 1), 3);
    expect(indexAfterInsert(2, 3, 1), 2);
    // Into an empty queue the first inserted entry is current.
    expect(indexAfterInsert(null, 0, 2), 0);
    expect(indexAfterInsert(null, 0, 0), isNull);
  });

  test('removing the current entry lands on the one taking its place', () {
    expect(indexAfterRemove(2, 0, 3), 1);
    expect(indexAfterRemove(2, 3, 3), 2);
    expect(indexAfterRemove(1, 1, 3), 1);
    // The last entry was current: the new last one.
    expect(indexAfterRemove(2, 2, 2), 1);
    expect(indexAfterRemove(0, 0, 0), isNull);
    expect(indexAfterRemove(null, 0, 1), isNull);
  });

  test('the current entry follows a move', () {
    expect(indexAfterMove(1, 1, 3), 3);
    expect(indexAfterMove(2, 0, 3), 1);
    expect(indexAfterMove(2, 0, 2), 1);
    expect(indexAfterMove(2, 3, 0), 3);
    expect(indexAfterMove(2, 3, 2), 3);
    expect(indexAfterMove(2, 3, 4), 2);
    expect(indexAfterMove(null, 0, 1), isNull);
  });

  test('index rules agree with the list edits', () {
    for (var n = 1; n <= 5; n++) {
      final list = List.generate(n, (i) => i);
      for (var cur = 0; cur < n; cur++) {
        for (var from = 0; from < n; from++) {
          for (var to = 0; to < n; to++) {
            final after = moved(list, from, to);
            expect(after[indexAfterMove(cur, from, to)!], cur);
          }
          final rest = removedAt(list, from);
          if (from != cur) {
            expect(rest[indexAfterRemove(cur, from, rest.length)!], cur);
          }
        }
        for (var at = 0; at <= n; at++) {
          final more = insertedAt(list, at, [-1, -2]);
          expect(more[indexAfterInsert(cur, at, 2)!], cur);
        }
      }
    }
  });
}
