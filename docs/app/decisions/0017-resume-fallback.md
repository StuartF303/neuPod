# 0017: Resume when a folder comes back under a new identity

Status: Accepted (2026-12-01) · Owner: Library engineer · Builds on [0004](0004-folder-access.md) and the Resume part of
[0014](0014-playback-contract.md)

## Context

The resume record (`mobile/lib/domain/playback/resume.dart`, PRs #190 and #193) found each saved song by its file's
URI only. The handoff and PROGRESS.md (2026-12-01 Notes) called this "matching by (folder, relative path)", but no
folder or relative path was kept: only library ids (which a rebuild changes) and URIs.

What identifies a folder and a file today:

| | Folder id (`sources.uri_or_bookmark`) | Track URI | After the same folder is picked again |
| --- | --- | --- | --- |
| Android, picked folder | the tree URI (`content://…/tree/primary%3AMusic`) | `buildDocumentUriUsingTree(tree, docId)` | the same tree URI and the same track URIs: already found |
| Android, shared collection | `mediastore:audio` (fixed) | `content://media/…/audio/media/<id>` | the same, while MediaStore keeps its ids |
| iOS, picked folder | a new `UUID` at every pick (bookmark in the plugin's `UserDefaults`) | `file://` + the resolved path | a new id; the path is usually the same, but is not promised to be (another provider path, a moved container) |
| iOS, Documents | `documents` (fixed) | `file://…/Containers/Data/Application/<container>/Documents/…` | the id is the same, but the container path changes on a reinstall or restore, so every URI changes |

The display name (`sources.display_name`: the folder's name, `neuPod` for Documents) and the relative path
(`tracks.rel_path`, unique per folder) survive a re-pick on both platforms. The library database is not backed up;
the record, in `settings/`, is.

Also on iOS, a restored phone keeps the plugin's old bookmarks; one that no longer resolves stays a folder row that
is never listed and holds no songs, beside the folder the user picks again under the same name.

## Decision

The record also keeps, per entry, where the file was (`ResumeFile`: the folder's id, kind and display name, the
relative path, the size), looked up from the library when the queue is saved (`QueueController.filesOf`,
`DriftTrackSizes.filesOf`, cached per URI). It is an optional `files` list in the version 2 queue record: an older
build ignores it, and a record without it (or with a broken one) still loads and finds songs by URI only.

At launch a saved song not found by URI is looked for by where it was (`DriftTrackSizes.moved`):

1. **The same folder (by id) is still in the library:** the file at the same relative path in it. The path is the
   device's identity for a song; this covers the iOS Documents container that moved. A different size then means the
   file was replaced, and the song starts from its beginning, as today.
2. **That folder is gone** (no row, or a row never listed in full that holds no songs: a bookmark that no longer
   resolves): the file at the same relative path in another folder of the same kind and display name, only when:
   - exactly one such folder has it; two or more is no match, never a guess;
   - the sizes are equal where both are known (not an iCloud file not on the phone); and
   - every other folder of that kind and name has been listed in full. Until then the song is not known yet
     (`ResumeTrack.unknown`), as #193 has it: nothing is restored if it is the saved song, the record is kept, and the
     app looks again at the next folder's first complete scan.
3. Otherwise the song is not found, and #193's rule decides as before: gone when its old URI lies under a folder listed
   in full or every folder has been, otherwise not known yet.

A song found this way carries the URI it was found for (`ResumeTrack.savedAs`), so `resumePlan` knows it is the saved
song and restores the exact place. The restored queue is saved again with the new URIs and the new folder.

No schema change: everything needed is in `sources` and `tracks` (schema 6).

## Alternatives considered

- **Derive the relative path from the saved URI.** Rejected: Android's document URIs encode a provider's document id,
  iOS URIs a path with a container in it; neither is a promised format.
- **Match by tags or the audio fingerprint** (`tracks.audio_fingerprint`). Not needed for a re-picked folder, where
  the path and size agree, and the fingerprint is null for Ogg, Opus and files not downloaded. Left for a file moved
  within the library, which decision 0011 already handles for play counts.
- **Match by name and path whenever the URI is not found,** even with the old folder present. Rejected: with the old
  folder still listed, a file missing from it is a file that was deleted, and a same-named copy elsewhere is a guess.

## Tests

`mobile/test/app/resume_refolder_test.dart` (the real library database, resolver and controller over a fake engine):
a folder removed and picked again restores the queue, song and position; the same folder id with new URIs (iOS
Documents) does too; two folders of the same name and paths restore nothing; another size is not taken; a folder
genuinely gone drops the record as before; a new folder not listed in full keeps the record and restores once it is;
another same-named folder not listed yet keeps the record; an unresolvable old bookmark does not block the new pick.
Plus `resumePlan` with `savedAs`, the record's JSON with and without `files`, and the resolver's single lookup.
