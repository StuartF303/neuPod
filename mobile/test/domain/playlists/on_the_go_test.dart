// SPDX-License-Identifier: MPL-2.0

// On-The-Go's rules as the device's rewrite has them (`otg_save`, `rw_cb`),
// and the named playlists' rules.

import 'package:flutter_test/flutter_test.dart';
import 'package:neupod/domain/playlists/named_playlists.dart';
import 'package:neupod/domain/playlists/on_the_go.dart';
import 'package:neupod/domain/playlists/playlist.dart';

PlaylistEntry song(int i, {String? folder = 'f'}) =>
    PlaylistEntry(path: '/A/$i.flac', folder: folder, title: 'S$i');

const PlaylistEntry stream = PlaylistEntry(
  path: '',
  resolvable: false,
  title: 'x',
  line: 'http://x/a.mp3',
);

void main() {
  group('On-The-Go', () {
    test('adds at the end', () {
      final c = onTheGoAdd([song(1)], song(2));
      expect(c.status, PlaylistStatus.ok);
      expect(c.entries, [song(1), song(2)]);
    });

    test(
      'holds at most 100 songs: the 101st is "full" and changes nothing',
      () {
        final full = [for (var i = 0; i < onTheGoMax; i++) song(i)];
        final c = onTheGoAdd(full, song(1000));
        expect(c.status, PlaylistStatus.full);
        expect(PlaylistStatus.full.text, 'On-The-Go is full');
        expect(c.entries, same(full));
        expect(
          onTheGoAdd(full.sublist(1), song(1000)).status,
          PlaylistStatus.ok,
        );
      },
    );

    test('a song already there is "Already in On-The-Go", ignoring case', () {
      final list = [song(1), song(2)];
      final c = onTheGoAdd(
        list,
        const PlaylistEntry(path: '/a/1.FLAC', folder: 'f'),
      );
      expect(c.status, PlaylistStatus.duplicate);
      expect(PlaylistStatus.duplicate.text, 'Already in On-The-Go');
      expect(c.entries, same(list));
      // The same path in another library folder is another song.
      expect(onTheGoAdd(list, song(1, folder: 'g')).status, PlaylistStatus.ok);
      // A folder not known matches any.
      expect(
        onTheGoAdd(list, song(1, folder: null)).status,
        PlaylistStatus.duplicate,
      );
    });

    test('a duplicate is found before "full"', () {
      final full = [for (var i = 0; i < onTheGoMax; i++) song(i)];
      expect(onTheGoAdd(full, song(5)).status, PlaylistStatus.duplicate);
    });

    test('a rewrite drops lines that name no place, as the device does', () {
      final c = onTheGoAdd([song(1), stream, song(2)], song(3));
      expect(c.entries, [song(1), song(2), song(3)]);
      // They do not count towards the 100 either.
      final list = [stream, for (var i = 0; i < onTheGoMax - 1; i++) song(i)];
      expect(onTheGoAdd(list, song(500)).status, PlaylistStatus.ok);
    });

    test('remove takes the row at an index among all rows', () {
      final list = [song(1), stream, song(2), song(3)];
      expect(onTheGoRemove(list, 2).entries, [song(1), song(3)]);
      expect(onTheGoRemove(list, 1).entries, [song(1), song(2), song(3)]);
      expect(onTheGoRemove(list, 4).status, PlaylistStatus.bad);
      expect(onTheGoRemove(list, -1).status, PlaylistStatus.bad);
    });

    test('clear empties it', () {
      final c = onTheGoClear([song(1), song(2)]);
      expect(c.status, PlaylistStatus.ok);
      expect(c.entries, isEmpty);
    });

    test('move (the spec\'s reorder)', () {
      final list = [song(1), song(2), song(3)];
      expect(onTheGoMove(list, 0, 2).entries, [song(2), song(3), song(1)]);
      expect(onTheGoMove(list, 2, 0).entries, [song(3), song(1), song(2)]);
      expect(onTheGoMove(list, 0, 3).status, PlaylistStatus.bad);
    });

    test(
      'adding several: duplicates are passed over, the adds stop when full',
      () {
        final list = [for (var i = 0; i < onTheGoMax - 2; i++) song(i)];
        final (r, after) = onTheGoAddAll(list, [
          song(1),
          song(200),
          song(201),
          song(202),
          song(203),
        ]);
        expect(r.status, PlaylistStatus.ok);
        expect(r.added, 2);
        expect(r.duplicates, 1);
        expect(r.leftOut, 2);
        expect(after.length, onTheGoMax);
        expect(after.sublist(onTheGoMax - 2), [song(200), song(201)]);

        final (dup, same0) = onTheGoAddAll([song(1)], [song(1)]);
        expect(dup.status, PlaylistStatus.duplicate);
        expect(same0, [song(1)]);
        final full = [for (var i = 0; i < onTheGoMax; i++) song(i)];
        final (f, _) = onTheGoAddAll(full, [song(300)]);
        expect(f.status, PlaylistStatus.full);
        expect(f.leftOut, 1);
      },
    );
  });

  group('named playlists', () {
    test('names: trimmed, one line, not empty, not taken (any case)', () {
      expect(normaliseName('  Night\ndrive  '), 'Night drive');
      expect(checkName('   ', []), PlaylistStatus.emptyName);
      expect(
        checkName('night DRIVE', ['Night drive']),
        PlaylistStatus.nameTaken,
      );
      expect(checkName('Night drives', ['Night drive']), PlaylistStatus.ok);
      expect(freeName('Mix', ['Mix', 'Mix 2']), 'Mix 3');
      expect(freeName('Mix', []), 'Mix');
      expect(freeName('', []), 'Playlist');
    });

    test('add, remove, move; a song may be there twice; no limit', () {
      final big = [for (var i = 0; i < 300; i++) song(i)];
      final c = namedAdd(big, [song(1)]);
      expect(c.status, PlaylistStatus.ok);
      expect(c.entries.length, 301);
      expect(namedAdd([], [stream]).status, PlaylistStatus.bad);
      expect(namedRemove([song(1), stream], 0).entries, [stream]);
      expect(namedRemove([song(1)], 1).status, PlaylistStatus.bad);
      expect(namedMove([song(1), song(2)], 1, 0).entries, [song(2), song(1)]);
    });
  });

  test(
    'a path a playlist file cannot keep is refused, as pls_otg_add does',
    () {
      final long = PlaylistEntry(path: '/${'n' * 255}'); // 256 bytes
      final ok = PlaylistEntry(path: '/${'n' * 254}'); // 255
      const newline = PlaylistEntry(path: '/A/two\nlines.flac');
      const backslash = PlaylistEntry(path: '/A/b\\c.flac');
      const unnormal = PlaylistEntry(path: '/A/../b.flac');
      for (final bad in [long, newline, backslash, unnormal]) {
        expect(keepablePath(bad), isFalse, reason: bad.path);
        expect(onTheGoAdd([], bad).status, PlaylistStatus.bad);
        expect(namedAdd([], [bad]).status, PlaylistStatus.bad);
      }
      expect(keepablePath(ok), isTrue);
      expect(onTheGoAdd([], ok).status, PlaylistStatus.ok);
    },
  );
}
