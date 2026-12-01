# 0017: Resume when a folder comes back under a new identity

Status: Accepted (2026-12-01) · Owner: Library engineer · Builds on [0004](0004-folder-access.md), [0008](0008-database-migrations.md) and the Resume part of
[0014](0014-playback-contract.md)

## Context

The resume record (`mobile/lib/domain/playback/resume.dart`, PRs #190 and #193) found each saved song by its file's
URI only. The handoff and PROGRESS.md (2026-12-01 Notes) called this "matching by (folder, relative path)", but no
folder or relative path was kept: only library ids (which a rebuild changes) and URIs.

What identifies a folder and a file today:

| | Folder id (`sources.uri_or_bookmark`) | `sources.kind` | Track URI | After the same folder is picked again |
| --- | --- | --- | --- | --- |
| Android, picked folder | the tree URI (`content://…/tree/primary%3AMusic`) | `local_folder` | `buildDocumentUriUsingTree(tree, docId)` | the same tree URI and the same track URIs: already found |
| Android, shared collection | `mediastore:audio` (fixed) | `media_store` | `content://media/…/audio/media/<id>` | the same, while MediaStore keeps its ids |
| iOS, picked folder | a new `UUID` at every pick (bookmark in the plugin's `UserDefaults`) | `local_folder` | `file://` + the resolved path | a new id; the path is usually the same, but is not promised to be (another provider path, a moved container) |
| iOS, Documents | `documents` (fixed) | `local_folder` | `file://…/Containers/Data/Application/<container>/Documents/…` | the id is the same, but the container path changes on a reinstall or restore, so every URI changes |

The display name (`sources.display_name`: the folder's name, `neuPod` for Documents) and the relative path
(`tracks.rel_path`, unique per folder) survive a re-pick on both platforms. The library database is not backed up;
the record, in `settings/`, is.

At the start of every scan each folder held gets a row (#193), with no songs and no complete scan until the walk
reaches it. On iOS a restored phone keeps the plugin's old bookmarks; one that no longer resolves stays such a row
for good, beside the folder the user picks again under the same name.

## Decision

**The record keeps where each file was** (`ResumePlaces`, built by `DriftTrackSizes.placesOf`):
- `folders`: every folder of the library when the record was saved, once, as `[id, kind, name]`, with a fourth
  element `true` for one already gone then (away, no songs, never listed in full: a dead bookmark);
- `files`: per entry, `[folder index, relative path, size]` (null for one the library did not hold).

It is optional, in the version 2 queue record: an older build ignores it, and a record without it (or with a broken
one) still loads and finds songs by URI only. On a 20,000-song queue it costs one short array per entry. The queue is
stored at once without it; the controller then looks it up outside its command queue, once per queue (a new queue looks
again, nothing is kept from the last), and stores the queue again with it. So a Next or Pause right after a Play
never waits for the library, and a record from before the lookup answers is found by URI.

**`sources.away_since`** (library schema 7, a `from6To7` step and its test): set when a scan finds the folder away
(folder access reports it unavailable, or a walk of it fails with an access error), kept from the first time, and
cleared as soon as a walk reaches the folder (its first page), so a scan killed mid-walk leaves no stale mark. A page
that took too long (`timeout`) says nothing about the folder and does not mark it.

**At launch, a saved song not found by URI** is looked for by where it was (`DriftTrackSizes.moved`), in one lookup:

1. **Its folder is in the library and not gone** (gone is below): the file at the same relative path in it. The path
   is the device's identity for a song; this covers the iOS Documents container that moved.
   - If the folder has no file there and has been listed in full: the song is **gone**, whatever its old URI says.
     The old URI lies under no folder now, so #193's URI rule alone would leave it "not known yet" for good.
   - If the folder has not been listed in full (including the row a scan makes before reaching it): **pending**,
     unless it is away (an unplugged drive is not waited for; #193's rule decides).
2. **Its folder is gone:** no row, or a row the last scan found away that holds no songs and was never listed in
   full (a bookmark that no longer resolves). The song is then the file at the same relative path in a folder of the
   same kind and display name **that is new since the record was saved** (not in `folders`), and only when:
   - its own folder had **no twin** of that kind and name when saved (a folder flagged gone then is no twin, so a
     dead bookmark does not switch this off for the folder picked in its place). With two `Music` trees (internal storage and an
     SD card), removing one leaves the other, a copy that was there all along, and which one a song came from is not
     told by its name. It never cross-matches; its songs are gone once every folder is listed, as before.
   - **exactly one** new folder has the path. Two or more is no match, never a guess. With every folder listed in
     full the songs are then gone, so a queue whose songs all have two candidates is dropped, as before this change.
   - every new folder of that name without the path, and not away, has been listed in full; otherwise **pending**.
   - the sizes agree where both are known. A size of 0 (unknown, or an iCloud file not on the phone) is not compared.
3. Otherwise (no folder fits) the song is not found this way, and #193's rule decides: gone when its old URI lies
   under a folder listed in full or every folder has been, otherwise not known yet.

**Pending keeps the whole record, until a scan has run to its end.** If any song is pending, nothing is restored and
the record is kept whole. The app looks again whenever a scan ends (not only at a folder's first complete scan; this
also covers the first launch after the upgrade to schema 7). Once a scan has run to its end this session (not
cancelled), pending counts as not found and #193's URI rule decides: a folder that never completes (an unreadable
subfolder, access lost; decision 0004) must not block resume for good, and the songs found are then restored as before
this change. The alternative was to restore the songs found
so far and keep the rest in the record only. That was not taken: the restored queue saves its own record, so keeping
both would need a record that differs from the queue playing. Restoring only the songs found would lose the others
for good. Songs not known yet by #193's URI rule (records without places) are still left out as before.

A song found this way carries the URI it was found for (`ResumeTrack.savedAs`), so `resumePlan` knows it is the saved
song and restores the exact place. The restored queue is saved again with the new URIs and folders.

**Consequences and limits.**
- iOS Documents and picked folders share the kind `local_folder`. A picked folder named `neuPod` and Documents could
  in principle be taken for each other. They are not, because Documents is in every library (it cannot be removed),
  so it is always in a record's `folders` and never "new". Its own songs are found by its fixed id (step 1).
  Comparing the finer `FolderKind` would need another column for no case that can happen.
- `rel_path` is compared byte for byte, with no Unicode or case normalisation. A provider that reports the same name
  in another normal form or case makes the song not found (as gone or not known yet), never another song: it can
  only miss, never mismatch.
- A file moved to another path inside the library is not followed (see Alternatives).

## Alternatives considered

- **Derive the relative path from the saved URI.** Rejected: Android's document URIs encode a provider's document id,
  iOS URIs a path with a container in it; neither is a promised format.
- **Match by tags or the audio fingerprint** (`tracks.audio_fingerprint`). Not needed for a re-picked folder, where
  the path and size agree, and the fingerprint is null for Ogg, Opus and files not downloaded. Left for a file moved
  within the library, which decision 0011 already handles for play counts.
- **Match by name and path whenever the URI is not found,** or against any folder of the name. Rejected: a copy in
  a same-named folder that was there when the record was saved (an SD card beside internal storage) is a guess.
- **Restore what is found while a folder is still being listed.** Rejected: see "Pending keeps the whole record".
- **Wait for pending songs with no bound.** Rejected: a folder that never completes, or an unplugged drive, would
  block resume for good where main restores the rest.

## Tests

`mobile/test/app/resume_refolder_test.dart` runs through the real library database, resolver and controller over a
fake engine. The cases:
- the record holds every folder once and each file's place;
- a folder removed and picked again restores the queue, song and position;
- the same folder id with new URIs (iOS Documents) restores too;
- that folder listed in full without the saved song: it is gone (the song now at its place);
- that folder only partly listed: the record is kept, then restored;
- the old bookmark resolving but not walked yet: the record is kept, not taken from a same-named new folder, then
  restored from its own files;
- the old bookmark away and empty: the new pick is taken;
- two new same-named folders: nothing restored, the record dropped;
- two same-named folders when saved, one removed: the record dropped;
- the same, with a same-named folder picked since: still dropped (the twin rule);
- another size: not taken;
- a size of 0 on either side: compared as unknown;
- another kind with the same name: not taken;
- the folder genuinely gone: the record dropped;
- a new folder with only the saved song listed: the record kept whole, then all of it restored;
- another new same-named folder not listed yet: the record kept;
- a new same-named folder that is away: not waited for;
- its own folder never completing, one song deleted: kept until a scan ends, then the rest restored;
- a dead bookmark and a live folder of the same name when saved, the live one removed and picked again: restored.

Also tested:
- the record's JSON, the twin rule, and the store-then-look-up order (`queue_controller_test.dart`);
- the resolver's single lookup and its pending answer (`resume_resolver_test.dart`);
- the scanner's away mark (`local_library_scanner_test.dart`);
- the 6 to 7 migration (`test/drift/library/migration_test.dart`).
