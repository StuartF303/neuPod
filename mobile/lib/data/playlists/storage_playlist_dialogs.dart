// SPDX-License-Identifier: MPL-2.0

import 'dart:typed_data';

import 'package:neupod/domain/playlists/playlist_ports.dart';
import 'package:neupod_storage/neupod_storage.dart';

/// The system's file dialogs through neupod_storage: the picker reads a
/// playlist file read-only, and the export hands the bytes to the system's
/// save dialog, where the owner chooses the place. Neither writes into a
/// library folder by itself.
final class StoragePlaylistDialogs implements PlaylistFileDialogs {
  const StoragePlaylistDialogs(this._storage);

  final NeupodStorage _storage;

  @override
  Future<PickedPlaylistFile?> pickFile({required int maxBytes}) async {
    final f = await _storage.pickFile(maxBytes: maxBytes);
    return f == null ? null : pickedOf(f);
  }

  /// The domain's form of a file the plugin read.
  static PickedPlaylistFile pickedOf(PickedFile f) => PickedPlaylistFile(
    name: f.name,
    bytes: f.bytes,
    cut: f.cut,
    folder: f.rootId,
    relPath: f.relPath,
  );

  @override
  Future<bool> exportFile(String name, Uint8List bytes) =>
      _storage.exportFile(name, bytes);
}
