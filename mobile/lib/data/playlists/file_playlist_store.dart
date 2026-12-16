// SPDX-License-Identifier: MPL-2.0

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:neupod/domain/playlists/playlist_file.dart';
import 'package:neupod/domain/playlists/playlist_ports.dart';

/// The kept playlists as `.m3u8` files in a `playlists/` folder of the data
/// that phone backups keep (lead call for phase 6: beside `stats.sqlite`, in
/// neupod_storage's `backedUpDataPath`, so iCloud and Google backups keep
/// them; the library database is not backed up, so they never live only
/// there):
///
/// - `otg.m3u8`: On-The-Go (the device's `/.neupod/otg.m3u8`);
/// - `named/<id>.m3u8`: each named playlist, its name inside
///   (`playlist_file.dart`), so a rename never renames a file.
///
/// Every write is atomic, as the device writes On-The-Go (`otg_save`,
/// docs/storage.md): the whole file goes to `<file>.tmp` beside it, flushed
/// to the disk, then renamed over the old file. A crash leaves the old file
/// or the new one, never half of either. As on the device, a reader that
/// finds no file but a whole temp file (one ending in `# end`) takes the
/// temp file, and a temp file cut mid-write is never taken.
///
/// Only this folder is ever written: never a music file or folder.
class FilePlaylistStore implements PlaylistStore {
  /// A store in the folder [directory] returns (created on first write).
  FilePlaylistStore(
    this.directory, {
    @visibleForTesting this.beforeRename,
    @visibleForTesting int Function()? clock,
  }) : _clock = clock ?? _now;

  /// The `playlists/` folder.
  final Future<String> Function() directory;

  /// Tests only: runs after a temp file is written and before it replaces
  /// the file, with the file's path. A test throws here to stand for a
  /// crash.
  final Future<void> Function(String path)? beforeRename;

  final int Function() _clock;

  static int _now() => DateTime.now().microsecondsSinceEpoch;

  /// An id is what this store makes: letters and digits.
  static final _id = RegExp(r'^[a-z0-9]{1,40}$');

  Future<File> _otg() async => File('${await directory()}/otg.m3u8');

  Future<Directory> _namedDir() async =>
      Directory('${await directory()}/named');

  Future<File?> _named(String id) async =>
      _id.hasMatch(id) ? File('${(await _namedDir()).path}/$id.m3u8') : null;

  @override
  Future<Uint8List?> readOnTheGo() async => _read(await _otg());

  @override
  Future<void> writeOnTheGo(Uint8List bytes) async =>
      _write(await _otg(), bytes);

  @override
  Future<List<String>> namedIds() async {
    final dir = await _namedDir();
    if (!await dir.exists()) return [];
    final ids = <String>{};
    await for (final f in dir.list(followLinks: false)) {
      if (f is! File) continue;
      final name = f.uri.pathSegments.last;
      final String id;
      if (name.endsWith('.m3u8')) {
        id = name.substring(0, name.length - 5);
      } else if (name.endsWith('.m3u8.tmp')) {
        // A whole temp file whose rename did not happen is the playlist.
        id = name.substring(0, name.length - 9);
        if (await File('${dir.path}/$id.m3u8').exists() ||
            !isWholeKeptFile(await f.readAsBytes())) {
          continue;
        }
      } else {
        continue;
      }
      if (_id.hasMatch(id)) ids.add(id);
    }
    return ids.toList()..sort();
  }

  @override
  Future<Uint8List?> readNamed(String id) async {
    final f = await _named(id);
    return f == null ? null : _read(f);
  }

  @override
  Future<void> writeNamed(String id, Uint8List bytes) async {
    final f = await _named(id);
    if (f == null) throw ArgumentError.value(id, 'id', 'not a playlist id');
    await _write(f, bytes);
  }

  @override
  Future<bool> deleteNamed(String id) async {
    final f = await _named(id);
    if (f == null) return false;
    final temp = File('${f.path}.tmp');
    var had = false;
    if (await f.exists()) {
      await f.delete();
      had = true;
    }
    if (await temp.exists()) {
      had = had || isWholeKeptFile(await temp.readAsBytes());
      await temp.delete();
    }
    return had;
  }

  @override
  Future<String> newId() async {
    for (var n = _clock(); ; n++) {
      final id = n.toRadixString(36);
      final f = (await _named(id))!;
      if (!await f.exists() && !await File('${f.path}.tmp').exists()) {
        return id;
      }
    }
  }

  /// [file], or its whole temp file when the file is not there
  /// (`otg_read_path`); null when neither is.
  static Future<Uint8List?> _read(File file) async {
    if (await file.exists()) return file.readAsBytes();
    final temp = File('${file.path}.tmp');
    if (!await temp.exists()) return null;
    final bytes = await temp.readAsBytes();
    return isWholeKeptFile(bytes) ? bytes : null;
  }

  Future<void> _write(File file, Uint8List bytes) async {
    await file.parent.create(recursive: true);
    final temp = File('${file.path}.tmp');
    await temp.writeAsBytes(bytes, flush: true);
    await beforeRename?.call(file.path);
    await temp.rename(file.path);
  }
}
