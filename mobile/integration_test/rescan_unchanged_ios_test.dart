// SPDX-License-Identifier: MPL-2.0

// Update Library with nothing changed reads no file again and keeps within
// the spec's budget (decision 0013: a rescan with nothing changed takes under
// 10 s at 20,000 tracks, 0.5 ms a track), on the platform's real storage
// plugin: the real folder listing, the real readers, the real database.
//
// The test writes real audio files (copies of the bundled fixtures) into a
// picked folder (iOS: added through debugAddRoot) and into the app's Documents
// folder, as copying music in with Finder does. It scans, then scans again
// with nothing changed: the second scan must read none of them, every stored
// row must match what the listing says about its file (the fields the
// scanner's unchanged check compares), and the rescan must take under 0.5 ms
// a track.
//
// The owner measured 100 s for 20,000 tracks and 10 s for 1,890 on an iPhone
// 15 Pro (docs/app/PROGRESS.md, Note of 2026-12-08). No file was read again:
// the iOS listing asked the file provider for every file's iCloud download
// status, a round trip per file under the Documents folder. On that listing
// this rescan took 1,044 ms for 1,000 tracks on the simulator (over 1 ms a
// track); with the status asked only under an iCloud root, 78 ms.
//
// iOS only (`_ios_` in the name, so tool/android_integration_tests.sh leaves
// it out): Android lists a folder with one query a directory, size and time
// included, and an emulator cannot grant a folder without the system picker.

import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:neupod/data/db/library_database.dart';
import 'package:neupod/data/db/open_library_database.dart';
import 'package:neupod/data/platform/storage_folder_access.dart';
import 'package:neupod/data/scan/local_library_scanner.dart';
import 'package:neupod/domain/library/library_ports.dart';
import 'package:neupod_audio/neupod_audio.dart';
import 'package:neupod_storage/neupod_storage.dart';

import 'support/engine_driver.dart' show afterXcTestStarted, watchingStalls;

/// Files per folder: enough that the time per track is not the scan's fixed
/// cost (the database, the folder list).
const perFolder = 500;

/// Decision 0013's budget for a rescan with nothing changed: 10 s for 20,000
/// tracks.
const budgetPerTrack = Duration(microseconds: 500);

/// A rescan during which the main thread stood still longer than this is
/// timed again, once (as the timed playback tests do, engine_driver.dart):
/// the stall is the simulator's, not the listing's.
const maxStall = Duration(milliseconds: 500);

const _fixtures = [
  'flac16_44k_st.flac',
  'mp3_44k_st.mp3',
  'aac_44k_st.m4a',
  'alac16_44k_st.m4a',
];

Future<void> _fill(Directory dir) async {
  final data = <String, Uint8List>{};
  for (final f in _fixtures) {
    final b = await rootBundle.load('integration_test/assets/audio/$f');
    data[f] = b.buffer.asUint8List(b.offsetInBytes, b.lengthInBytes);
  }
  for (var i = 0; i < perFolder; i++) {
    final f = _fixtures[i % _fixtures.length];
    final ext = f.substring(f.lastIndexOf('.'));
    // Albums of ten, as a music folder is laid out.
    File(
        '${dir.path}/Artist ${i ~/ 40}/Album ${i ~/ 10}/${(i % 10 + 1).toString().padLeft(2, '0')} Track $i$ext',
      )
      ..createSync(recursive: true)
      ..writeAsBytesSync(data[f]!);
  }
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final storage = NeupodStorage();

  // As in folder_access_test.dart: on iOS wait for accessibility before a
  // test. Then, as every timed iOS file does (#212), wait out XCTest's own
  // start inside the app, which stands the main thread still for up to
  // about 2 s, before anything is timed.
  setUpAll(() async {
    if (!Platform.isIOS) return;
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (!binding.platformDispatcher.semanticsEnabled &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    final audio = NeupodAudio();
    try {
      debugPrint(await afterXcTestStarted(audio));
    } finally {
      await audio.dispose();
    }
  });

  testWidgets(
    'iOS: a rescan with nothing changed reads no file, under 0.5 ms a track',
    (_) async {
      // The test writes these folders; the app only reads them.
      final picked = Directory('${Directory.systemTemp.path}/neupod_rescan_it');
      final docs = Directory(
        '${Directory.systemTemp.parent.path}/Documents/neupod_rescan_it',
      );
      final dbDir = Directory('${Directory.systemTemp.path}/neupod_rescan_db');
      final db = openLibraryDatabase(() async => dbDir.path);
      StorageRoot? added;
      // Registered before anything is written, so a failed write leaves
      // nothing in Documents.
      addTearDown(() async {
        await db.close();
        if (added != null) await storage.removeRoot(added.id);
        for (final d in [picked, docs, dbDir]) {
          if (d.existsSync()) d.deleteSync(recursive: true);
        }
      });
      for (final d in [picked, docs, dbDir]) {
        if (d.existsSync()) d.deleteSync(recursive: true);
        d.createSync(recursive: true);
      }
      await _fill(picked);
      await _fill(docs);
      final root = added = await storage.debugAddRoot(picked.path);

      LocalLibraryScanner scanner() => LocalLibraryScanner(
        folders: StorageFolderAccess(storage),
        storage: storage,
        db: db,
      );

      final first = await scanner().scan().last.timeout(
        const Duration(minutes: 5),
      );
      expect(first.done, isTrue);
      // Documents may hold other files left by other tests: at least ours.
      expect(first.filesRead, greaterThanOrEqualTo(2 * perFolder));

      // What the unchanged check compares, file by file, for every file of
      // ours: the stored row against a fresh listing.
      final rows = {
        for (final t in await db.select(db.tracks).get())
          '${t.sourceId}:${t.relPath}': t,
      };
      final sources = {
        for (final s in await db.select(db.sources).get())
          s.uriOrBookmark: s.id,
      };
      final mismatched = <String, int>{};
      final example = <String, String>{};
      var compared = 0;
      for (final id in [root.id, 'documents']) {
        await for (final page in storage.walk(id)) {
          for (final e in page.entries) {
            if (id == 'documents' &&
                !e.relPath.startsWith('neupod_rescan_it/')) {
              continue;
            }
            final TrackRow? t = rows['${sources[id]}:${e.relPath}'];
            if (t == null) {
              mismatched.update('row', (n) => n + 1, ifAbsent: () => 1);
              continue;
            }
            compared++;
            void check(String field, Object? stored, Object? listed) {
              if (stored == listed) return;
              mismatched.update(field, (n) => n + 1, ifAbsent: () => 1);
              example[field] ??= 'stored $stored, listed $listed';
            }

            check('uri', t.uri, e.uri);
            check('size', t.size, e.size);
            check('mtime', t.mtime, e.modifiedMs);
            check('scanVersion', t.scanVersion, scanVersion);
            check('reasonCode', t.reasonCode, null);
          }
        }
      }
      expect(compared, 2 * perFolder);
      expect(mismatched, isEmpty, reason: 'first mismatch per field: $example');

      // The rescan, timed; every attempt must read nothing.
      Future<(ScanProgress, Duration, Duration)> rescan(int attempt) async {
        final clock = Stopwatch()..start();
        final (again, stall) = await watchingStalls(
          () => scanner().scan().last.timeout(const Duration(minutes: 3)),
        );
        clock.stop();
        // ignore: avoid_print
        print(
          'NEUPOD_RESCAN attempt $attempt: found ${again.filesFound} '
          'read ${again.filesRead} in ${clock.elapsedMilliseconds} ms, '
          'longest main-thread stall ${stall.inMilliseconds} ms '
          '(first scan read ${first.filesRead})',
        );
        expect(again.done, isTrue);
        expect(again.filesFound, first.filesFound);
        expect(again.filesRead, 0, reason: 'nothing changed: nothing to read');
        return (again, clock.elapsed, stall);
      }

      var (again, took, stall) = await rescan(1);
      if (stall > maxStall) {
        // ignore: avoid_print
        print('STALL rescan: ${stall.inMilliseconds} ms; timing it again');
        (again, took, stall) = await rescan(2);
      }
      expect(
        took,
        lessThan(budgetPerTrack * again.filesFound),
        reason: 'decision 0013: under 0.5 ms a track',
      );
    },
    skip: !Platform.isIOS,
    semanticsEnabled: false,
  );
}
