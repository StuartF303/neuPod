// SPDX-License-Identifier: MPL-2.0

// The resume record's two files beside the settings file: written
// atomically, read as no record when missing or corrupt, cleared place
// first (so a crash between the two deletes leaves a queue with no place,
// which restores nothing).

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:neupod/data/playback/file_resume_store.dart';
import 'package:neupod/domain/playback/play_queue.dart';
import 'package:neupod/domain/playback/resume.dart';

ResumeQueue _queue(int gen) => ResumeQueue(
  generation: gen,
  trackIds: const ['1', '2'],
  uris: const ['file:///a.flac', 'file:///b.flac'],
  state: (PlayQueue()..buildList(2, 1)).export(),
);

ResumePlace _place(int gen) => ResumePlace(
  generation: gen,
  entry: 1,
  trackId: '2',
  uri: 'file:///b.flac',
  size: 1234,
  position: const Duration(seconds: 42),
  playing: true,
);

void main() {
  late Directory dir;
  late FileResumeStore store;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('neupod_resume_store_');
    store = FileResumeStore(() async => dir.path);
  });
  tearDown(() => dir.deleteSync(recursive: true));

  File file(String name) => File('${dir.path}/$name');

  test('both parts come back as saved', () async {
    expect(await store.load(), (null, null));
    await store.saveQueue(_queue(3));
    await store.savePlace(_place(3));
    final (q, p) = await store.load();
    expect(q!.generation, 3);
    expect(q.uris, ['file:///a.flac', 'file:///b.flac']);
    expect(p!.position, const Duration(seconds: 42));
    expect(p.size, 1234);
  });

  test('a corrupt or unreadable part is none; nothing throws', () async {
    await store.saveQueue(_queue(3));
    await store.savePlace(_place(3));
    file(FileResumeStore.queueFile).writeAsStringSync('{"v": 2, "genera');
    file(FileResumeStore.placeFile).writeAsBytesSync([0xff, 0xfe, 0x00]);
    expect(await store.load(), (null, null));
    // The next write replaces them.
    await store.savePlace(_place(4));
    expect((await store.load()).$2!.generation, 4);
  });

  test(
    'a temp file left by a crash mid-write is ignored and replaced',
    () async {
      await store.savePlace(_place(3));
      file('${FileResumeStore.placeFile}.tmp').writeAsStringSync('{"half');
      expect((await store.load()).$2!.generation, 3);
      await store.savePlace(_place(5));
      expect((await store.load()).$2!.generation, 5);
      expect(file('${FileResumeStore.placeFile}.tmp').existsSync(), isFalse);
    },
  );

  test(
    'clear deletes the place first: a crash between the two deletes '
    'leaves a queue without a place, which is no record to restore',
    () async {
      await store.saveQueue(_queue(3));
      await store.savePlace(_place(3));
      // What clear() leaves if it stops after its first delete.
      file(FileResumeStore.placeFile).deleteSync();
      final (q, p) = await store.load();
      expect(q, isNotNull);
      expect(p, isNull);

      await store.clear();
      expect(await store.load(), (null, null));
      expect(file(FileResumeStore.queueFile).existsSync(), isFalse);
      // Clearing again, with nothing there, is fine.
      await store.clear();
    },
  );

  test(
    'a folder that cannot be found drops the write without throwing',
    () async {
      final broken = FileResumeStore(
        () async => throw StateError('no storage'),
      );
      await broken.saveQueue(_queue(1));
      await broken.savePlace(_place(1));
      await broken.clear();
      expect(await broken.load(), (null, null));
    },
  );
}
