// SPDX-License-Identifier: MPL-2.0

import 'dart:async';

import 'package:neupod/domain/library_view/library_view.dart';
import 'package:neupod/domain/playback/queue_actions.dart';
import 'package:neupod/domain/playback/queue_item.dart';

/// A queue the Up Next screen can edit: entries in play order with one
/// playing, the edits of decision 22 applied to them (Move after an entry,
/// Remove, Clear Queue), each edit recorded and each change sent on
/// [upNextChanges].
class FakeUpNextQueue implements QueueActions {
  /// Songs [titles] in play order (entry ids 1, 2, ...), [current] playing.
  FakeUpNextQueue(List<String> titles, {int? current = 0})
    : _ids = [for (var i = 0; i < titles.length; i++) i + 1],
      _titles = {for (var i = 0; i < titles.length; i++) i + 1: titles[i]},
      _currentId = current == null || titles.isEmpty ? null : current + 1;

  final List<int> _ids;
  final Map<int, String> _titles;
  int? _currentId;
  final _out = StreamController<UpNext>.broadcast();

  /// The edits asked for, in order.
  final List<String> calls = [];

  /// Thrown by the next edit (and the ones after), when set.
  Object? failWith;

  /// The titles in play order, `*` after the song playing.
  List<String> get rows => [
    for (final id in _ids) '${_titles[id]}${id == _currentId ? '*' : ''}',
  ];

  /// The entry id of [title].
  int idOf(String title) =>
      _titles.entries.firstWhere((e) => e.value == title).key;

  /// The song playing becomes the next one (a song ended).
  void advance() {
    final at = _ids.indexOf(_currentId!);
    _currentId = at + 1 < _ids.length ? _ids[at + 1] : null;
    if (_currentId == null) _ids.clear();
    _send();
  }

  void _send() => _out.add(upNext);

  Future<void> _edit(String call, void Function() apply) async {
    calls.add(call);
    final e = failWith;
    if (e != null) throw e;
    apply();
    _send();
  }

  @override
  UpNext get upNext {
    final ids = [..._ids];
    final current = _currentId;
    if (current == null || ids.isEmpty) return UpNext.empty;
    return UpNext(
      (slot) => UpNextEntry(
        id: ids[slot],
        track: QueueItem(
          id: 'song${ids[slot]}',
          uri: 'file:///q/${ids[slot]}',
          title: _titles[ids[slot]],
          artist: 'Aurora Lane',
          album: 'First Light',
        ),
        isCurrent: ids[slot] == current,
        added: false,
      ),
      length: ids.length,
      current: ids.indexOf(current),
    );
  }

  @override
  Stream<UpNext> get upNextChanges async* {
    yield upNext;
    yield* _out.stream;
  }

  @override
  Future<void> move(int entryId, {int? afterEntryId}) =>
      _edit('move($entryId, after: $afterEntryId)', () {
        if (!_ids.contains(entryId)) return;
        _ids.remove(entryId);
        final anchor = afterEntryId == null
            ? _ids.indexOf(_currentId!)
            : _ids.indexOf(afterEntryId);
        final cur = _ids.indexOf(_currentId!);
        _ids.insert((anchor < cur ? cur : anchor) + 1, entryId);
      });

  @override
  Future<void> remove(int entryId) => _edit('remove($entryId)', () {
    final at = _ids.indexOf(entryId);
    if (at < 0) return;
    if (entryId == _currentId) {
      _currentId = at + 1 < _ids.length ? _ids[at + 1] : null;
    }
    _ids.removeAt(at);
    if (_currentId == null) _ids.clear();
  });

  @override
  Future<void> clearAfterCurrent() => _edit('clearAfterCurrent', () {
    final cur = _ids.indexOf(_currentId!);
    _ids.removeRange(cur + 1, _ids.length);
  });

  @override
  Future<void> playNext(List<Song> songs) async =>
      calls.add('playNext(${songs.map((s) => s.id).join(', ')})');

  @override
  Future<void> addToQueue(List<Song> songs) async =>
      calls.add('addToQueue(${songs.map((s) => s.id).join(', ')})');
}
