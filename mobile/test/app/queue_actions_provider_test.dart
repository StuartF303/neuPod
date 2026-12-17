// SPDX-License-Identifier: MPL-2.0

// The screens' QueueActions over the queue controller
// (app/playback_providers.dart): songs become queue items, songs that
// cannot be played are left out (owner decision 19), and Up Next is the
// controller's.

import 'package:flutter_test/flutter_test.dart';
import 'package:neupod/app/playback_providers.dart';
import 'package:neupod/data/playback/settings_playback_store.dart';
import 'package:neupod/domain/library_view/library_view.dart';
import 'package:neupod/domain/playback/queue_controller.dart';
import 'package:neupod/domain/playback/queue_item.dart';

import '../fakes/engine_fake_player.dart';
import '../fakes/memory_resume_store.dart';
import '../fakes/memory_settings_store.dart';

Song _song(String id, {String? unplayable}) => Song(
  id: id,
  title: id,
  artist: 'Artist',
  album: 'Album',
  albumId: 'al',
  uri: 'file:///$id.flac',
  unplayableReason: unplayable,
);

void main() {
  test('Play Next and Add to Queue map the songs, leave out those that '
      'cannot play, and Up Next shows them', () async {
    final engine = EngineFakePlayer();
    final controller = QueueController(
      player: engine,
      settings: SettingsPlaybackStore(MemorySettingsStore()),
      resume: MemoryResumeStore(),
      entropy: () => 1,
      nowMs: () => 0,
    );
    addTearDown(controller.dispose);
    final mapped = <List<String>>[];
    final actions = ControllerQueueActions(controller, (songs) async {
      mapped.add([for (final s in songs) s.id]);
      return [for (final s in songs) QueueItem(id: s.id, uri: s.uri)];
    });

    await actions.addToQueue([_song('a'), _song('x', unplayable: 'gone')]);
    expect(mapped.last, ['a'], reason: 'the song that cannot play left out');
    expect(engine.calls, contains('play'), reason: 'nothing was playing');
    await actions.playNext([_song('b'), _song('c')]);
    await actions.addToQueue([_song('d')]);
    final up = actions.upNext;
    expect([for (final e in up.entries) e.track.id], ['a', 'b', 'c', 'd']);
    expect([for (final e in up.entries) e.added], [false, true, true, true]);
    expect(up.current, 0);

    await actions.move(up[3].id, afterEntryId: up[0].id);
    await actions.remove(up[2].id);
    expect(
      [for (final e in actions.upNext.entries) e.track.id],
      ['a', 'd', 'b'],
      reason: 'ids from the earlier snapshot still name their entries',
    );
    await actions.clearAfterCurrent();
    expect(actions.upNext.length, 1);
    expect(await actions.upNextChanges.first, same(actions.upNext));
  });
}
