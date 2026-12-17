// SPDX-License-Identifier: MPL-2.0

/// How a queue edit moves the current entry, as both engines apply it
/// (`AudioHostApi.insert`, `remove` and `move` in neupod_audio): the current
/// entry plays on wherever it moves; removing it lands on the entry that
/// takes its place, or the new last one. Pure, so the player mirror and the
/// fakes agree with the engines.
library;

/// The list with [items] inserted before [at].
List<T> insertedAt<T>(List<T> list, int at, Iterable<T> items) =>
    List.unmodifiable([...list.take(at), ...items, ...list.skip(at)]);

/// The list without entries [start] up to, not including, [end].
List<T> removedRange<T>(List<T> list, int start, int end) =>
    List.unmodifiable([...list.take(start), ...list.skip(end)]);

/// The current index after removing entries [start] up to [end], leaving
/// [newLength] entries: as [indexAfterRemove], for a range.
int? indexAfterRemoveRange(int? current, int start, int end, int newLength) {
  if (current == null || newLength == 0) return null;
  if (current >= end) return current - (end - start);
  if (current < start) return current;
  return start < newLength ? start : newLength - 1;
}

/// The list without entry [at].
List<T> removedAt<T>(List<T> list, int at) =>
    List.unmodifiable([...list.take(at), ...list.skip(at + 1)]);

/// The list with entry [from] moved to end up at [to].
List<T> moved<T>(List<T> list, int from, int to) {
  final out = [...list];
  out.insert(to, out.removeAt(from));
  return List.unmodifiable(out);
}

/// The current index after inserting [count] entries before [at]. Into an
/// empty queue (no current entry) the first inserted one becomes current.
int? indexAfterInsert(int? current, int at, int count) {
  if (current == null) return count > 0 ? at : null;
  return current >= at ? current + count : current;
}

/// The current index after removing entry [at], leaving [newLength]
/// entries.
int? indexAfterRemove(int? current, int at, int newLength) {
  if (current == null || newLength == 0) return null;
  if (at < current) return current - 1;
  if (at == current) return current < newLength ? current : newLength - 1;
  return current;
}

/// The current index after moving entry [from] to [to].
int? indexAfterMove(int? current, int from, int to) {
  if (current == null) return null;
  if (current == from) return to;
  if (from < current && to >= current) return current - 1;
  if (from > current && to <= current) return current + 1;
  return current;
}
