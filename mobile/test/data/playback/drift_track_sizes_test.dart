// SPDX-License-Identifier: MPL-2.0

// The root a source's tracks share, and whether a file not found is known
// to be gone (resume: only under a folder listed in full, or when every
// folder has been).

import 'package:flutter_test/flutter_test.dart';
import 'package:neupod/data/playback/drift_track_sizes.dart';

void main() {
  test('a source root is the folder its tracks share', () {
    expect(
      sourceRoot('file:///p/Music/A/1.flac', 'file:///p/Music/B/9.flac'),
      'file:///p/Music/',
    );
    // One track: its folder, not the start of its name.
    expect(
      sourceRoot('file:///p/Music/A/1.flac', 'file:///p/Music/A/1.flac'),
      'file:///p/Music/A/',
    );
    // Names sharing a start do not make a root inside a name.
    expect(
      sourceRoot('file:///p/Music/Ab.flac', 'file:///p/Music/Ac.flac'),
      'file:///p/Music/',
    );
    expect(
      sourceRoot(
        'content://media/external/audio/media/12',
        'content://media/external/audio/media/98',
      ),
      'content://media/external/audio/media/',
    );
    // No tracks, or nothing shared but the scheme: no root.
    expect(sourceRoot(null, null), isNull);
    expect(sourceRoot('file:///a.flac', 'file:///b.flac'), isNull);
    expect(sourceRoot('content://x/1', 'file:///y/2'), isNull);
  });

  test('gone if missing: under a complete root, or every source complete', () {
    const partial = (
      files: <String, TrackFile>{},
      everySourceComplete: false,
      completeRoots: ['file:///p/Music/'],
    );
    expect(goneIfMissing(partial, 'file:///p/Music/A/1.flac'), isTrue);
    expect(goneIfMissing(partial, 'file:///q/Other/1.flac'), isFalse);
    const whole = (
      files: <String, TrackFile>{},
      everySourceComplete: true,
      completeRoots: <String>[],
    );
    expect(goneIfMissing(whole, 'file:///q/Other/1.flac'), isTrue);
  });
}
