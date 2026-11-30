// SPDX-License-Identifier: MPL-2.0

import 'package:neupod/domain/playback/resume.dart';

/// A [ResumeStore] in memory, for tests.
class MemoryResumeStore implements ResumeStore {
  ResumeQueue? queue;
  ResumePlace? place;
  int clears = 0;
  int placeWrites = 0;

  @override
  Future<(ResumeQueue?, ResumePlace?)> load() async => (queue, place);

  @override
  Future<void> saveQueue(ResumeQueue q) async => queue = q;

  @override
  Future<void> savePlace(ResumePlace p) async {
    placeWrites++;
    place = p;
  }

  @override
  Future<void> clear() async {
    clears++;
    queue = null;
    place = null;
  }
}
