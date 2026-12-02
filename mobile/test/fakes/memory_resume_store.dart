// SPDX-License-Identifier: MPL-2.0

import 'package:neupod/domain/playback/resume.dart';

/// A [ResumeStore] in memory, for tests.
class MemoryResumeStore implements ResumeStore {
  ResumeQueue? queue;
  ResumePlace? place;
  int clears = 0;
  int placeWrites = 0;

  /// When set, each queue save and clear is added to it, in order (a test
  /// can share the player's call log to see the two in order).
  List<String>? log;

  @override
  Future<(ResumeQueue?, ResumePlace?)> load() async => (queue, place);

  @override
  Future<void> saveQueue(ResumeQueue q) async {
    log?.add('resume.saveQueue(${q.engineQueueId})');
    queue = q;
  }

  @override
  Future<void> savePlace(ResumePlace p) async {
    placeWrites++;
    place = p;
  }

  @override
  Future<void> clear() async {
    clears++;
    log?.add('resume.clear');
    queue = null;
    place = null;
  }
}
