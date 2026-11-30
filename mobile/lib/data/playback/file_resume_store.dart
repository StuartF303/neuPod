// SPDX-License-Identifier: MPL-2.0

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:neupod/domain/playback/resume.dart';

/// The resume record in two JSON files beside the app's settings file, in
/// the `settings/` folder that phone backups keep (owner decision 20; on
/// Android `backup_rules.xml` and `data_extraction_rules.xml` include
/// `settings/`, on iOS it is in Application Support, not excluded):
/// `resume_queue.json` (the queue, written when it changes) and
/// `resume_place.json` (the place in it, written on every event). Written
/// as the settings file is, atomically (a temp file renamed over the old
/// one), one write at a time in order. Nothing here throws: a file that is
/// missing, unreadable or corrupt is no record, and a failed write is
/// dropped.
class FileResumeStore implements ResumeStore {
  FileResumeStore(this.directory);

  /// The folder (the settings folder).
  final Future<String> Function() directory;

  static const queueFile = 'resume_queue.json';
  static const placeFile = 'resume_place.json';

  Future<void> _queue = Future<void>.value();

  Future<File> _file(String name) async => File('${await directory()}/$name');

  @override
  Future<(ResumeQueue?, ResumePlace?)> load() async {
    // After any write still under way.
    await _queue;
    return (
      ResumeQueue.fromJson(await _read(queueFile)),
      ResumePlace.fromJson(await _read(placeFile)),
    );
  }

  Future<Object?> _read(String name) async {
    try {
      final file = await _file(name);
      if (!await file.exists()) return null;
      return jsonDecode(utf8.decode(await file.readAsBytes()));
    } on Object catch (e) {
      debugPrint('neupod: resume record unreadable: $e');
      return null;
    }
  }

  @override
  Future<void> saveQueue(ResumeQueue queue) =>
      _write(queueFile, jsonEncode(queue.toJson()));

  @override
  Future<void> savePlace(ResumePlace place) =>
      _write(placeFile, jsonEncode(place.toJson()));

  @override
  Future<void> clear() => _serial(() async {
    for (final name in [placeFile, queueFile]) {
      final file = await _file(name);
      if (await file.exists()) await file.delete();
    }
  });

  Future<void> _write(String name, String text) => _serial(() async {
    final file = await _file(name);
    await file.parent.create(recursive: true);
    final temp = File('${file.path}.tmp');
    await temp.writeAsString(text, flush: true);
    await temp.rename(file.path);
  });

  Future<void> _serial(Future<void> Function() action) {
    final next = _queue.then((_) async {
      try {
        await action();
      } on Object catch (e) {
        debugPrint('neupod: resume record not saved: $e');
      }
    });
    _queue = next;
    return next;
  }
}
