// SPDX-License-Identifier: MPL-2.0

// The resume resolver (app/playback_providers.dart): a saved queue's songs
// found again by file (the library database is not backed up; a rebuild
// gives new ids), in one lookup; a song there but unplayable for now is not
// gone; a library that could not be looked in gives no answer at all, so
// the record is kept.

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neupod/app/library_view_providers.dart';
import 'package:neupod/app/playback_providers.dart';
import 'package:neupod/data/playback/drift_track_sizes.dart';
import 'package:neupod/domain/library_view/library_view.dart';
import 'package:neupod/domain/playback/queue_item.dart';
import 'package:neupod/domain/playback/resume.dart';

class _View implements LibraryView {
  _View(this.all);

  final List<Song> all;
  int songsCalls = 0;

  @override
  Future<List<Song>> songs() async {
    songsCalls++;
    return all;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}

class _Files implements TrackFiles {
  _Files(this.files, {this.complete = true, this.roots = const []});

  /// The roots of the sources listed in full.
  final List<String> roots;

  final Map<String, TrackFile> files;

  /// Every source has had a complete scan.
  final bool complete;
  final calls = <List<String>>[];

  @override
  Future<TrackLookup> byUris(List<String> uris) async {
    calls.add(uris);
    return (
      files: {
        for (final u in uris)
          if (files[u] != null) u: files[u]!,
      },
      everySourceComplete: complete,
      completeRoots: roots,
    );
  }

  @override
  Future<int> sizeOf(String trackId) async => 0;
}

Song _song(String id, String uri, {String? reason}) => Song(
  id: id,
  title: 'Song $id',
  artist: 'A',
  album: 'B',
  albumId: 'b',
  uri: uri,
  unplayableReason: reason,
);

ProviderContainer _container(LibraryView? view, _Files files) {
  final c = ProviderContainer.test(
    overrides: [
      libraryViewProvider.overrideWith(
        (ref) async => view ?? (throw StateError('no library')),
      ),
      trackFilesProvider.overrideWithValue(files),
      queueMapperProvider.overrideWithValue(
        (songs, {int start = 0}) async => [
          for (final s in songs)
            if (s.playable) QueueItem(id: s.id, uri: s.uri, title: s.title),
        ],
      ),
    ],
  );
  return c;
}

const _entries = [
  ResumeEntry('1', 'file:///a.flac'),
  ResumeEntry('2', 'file:///b.flac'),
  ResumeEntry('3', 'file:///c.flac'),
];

void main() {
  test('finds songs by file under their new ids, with sizes, in one lookup; '
      'gone and unplayable told apart', () async {
    final view = _View([
      _song('11', 'file:///a.flac'),
      _song('13', 'file:///c.flac', reason: 'Not downloaded'),
      _song('99', 'file:///other.flac'),
    ]);
    final files = _Files({
      'file:///a.flac': (id: '11', size: 100),
      'file:///c.flac': (id: '13', size: 300),
      'file:///other.flac': (id: '99', size: 1),
    });
    final c = _container(view, files);
    final found = (await c.read(resumeResolverProvider)(_entries))!;
    expect(found, hasLength(3));
    expect(found[0]!.item.id, '11');
    expect(found[0]!.item.uri, 'file:///a.flac');
    expect(found[0]!.size, 100);
    expect(found[0]!.playable, isTrue);
    expect(found[1], isNull, reason: 'its file is not in the library: gone');
    expect(found[2]!.playable, isFalse, reason: 'there, but not playable now');
    expect(found[2]!.size, 300);
    expect(files.calls, hasLength(1));
    expect(view.songsCalls, 1);
  });

  test('a file whose id now belongs to another file is gone', () async {
    // Id 1 is now another file; the saved file is not in the library.
    final view = _View([_song('1', 'file:///z.flac')]);
    final c = _container(view, _Files({'file:///z.flac': (id: '1', size: 5)}));
    final found = (await c.read(resumeResolverProvider)(_entries))!;
    expect(found, [null, null, null]);
  });

  test('a library that cannot be read, or holds no songs yet, gives no '
      'answer (nothing is gone)', () async {
    final broken = _container(null, _Files({}));
    expect(await broken.read(resumeResolverProvider)(_entries), isNull);
    final empty = _container(_View([]), _Files({}));
    expect(await empty.read(resumeResolverProvider)(_entries), isNull);
  });

  test(
    'a song not found while a folder has never been listed in full is '
    'not known yet, not gone; once every folder has been, it is gone',
    () async {
      final view = _View([_song('11', 'file:///a.flac')]);
      final found = {'file:///a.flac': (id: '11', size: 100)};
      final partial = _container(view, _Files(found, complete: false));
      final now = (await partial.read(resumeResolverProvider)(_entries))!;
      expect(now[0]!.known, isTrue);
      expect(now[0]!.playable, isTrue);
      expect(now[1]!.known, isFalse);
      expect(now[1]!.playable, isFalse);
      expect(now[1]!.item.uri, 'file:///b.flac');
      expect(now[2]!.known, isFalse);

      final whole = _container(view, _Files(found));
      final after = (await whole.read(resumeResolverProvider)(_entries))!;
      expect(after[1], isNull);
      expect(after[2], isNull);
    },
  );

  test('with another folder not listed yet, a song missing from a folder '
      'that was listed in full is gone', () async {
    final view = _View([_song('11', 'file:///a.flac')]);
    final c = _container(
      view,
      _Files(
        {'file:///a.flac': (id: '11', size: 100)},
        complete: false,
        roots: ['file:///b'],
      ),
    );
    final now = (await c.read(resumeResolverProvider)(_entries))!;
    expect(now[1], isNull, reason: 'b.flac lies under a listed root');
    expect(now[2]!.known, isFalse, reason: 'c.flac does not');
  });
}
