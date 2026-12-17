# Phone app: session handoff

_Last updated 2026-12-02, closing phase 4. The project record is [PROGRESS.md](PROGRESS.md); the brief is
[TEAM-BRIEF.md](TEAM-BRIEF.md); the store plan is [RELEASE.md](RELEASE.md); the loop prompt is
[LOOP-PROMPT.md](LOOP-PROMPT.md). This file is the "where we stopped" note for the next lead. Replace it, don't append._

## Rules that outrank the plan

- [`docs/constitution.md`](../constitution.md) outranks any plan or spec. [ADR-0022](../adr/0022-one-player-ui.md):
  one player UI on every device and the app; a difference needs a hardware or platform reason.

## State of main

- **Phases 0 to 3 built; gates 1 and 2 closed.** The phase 3 device check is deferred by the owner (2026-11-30).
- **Phase 4 (playback): build work done, #183 to #211.** Ticked: gapless, shuffle and repeat, seek and skip-back, the
  route icon, resume, every format decodes, no processing and passthrough (simulator and emulator, `passthrough.md`),
  interruptions and transport buttons (Android #209, iOS #210, pinned as they behave today).
  PROGRESS.md has the PR numbers; its 2026-12-02 Note has what the last round fixed and found.
- **Open in phase 4:**
  - Waiting for the owner's device check (list below).
  - The rest of the queue item: Play Next, Add to Queue, reorder and clear. Answered 2026-12-16 (spec owner
    decision 22); to build, with Up Next, in phase 5.
- **Phase 5 (screens) has not started.** It waits for the owner's word.

## Owner questions

1. ~~Play Next, Add to Queue, reorder and clear~~: answered 2026-12-16, spec owner decision 22.
2. Resume after a call: iOS pauses for good, Android resumes by itself. Which? (Decisions 0001/0002 say "a call
   pauses", true on iOS only; left as is until he answers.)
3. Route icons for wired headphones, car and Android Auto, hearing aid, HDMI (none shown today).
4. The format line: show the achieved output rate as well as the file's format? (passthrough.md finding 1)
5. ~~A "Resume playing" setting~~: answered 2026-12-16, yes, default On (owner decision 23).
6. ~~Should Stop clear the queue as on the device?~~ Answered 2026-12-16: the app keeps it (owner decision 22).
7. Android headset triple press: nothing special today (three presses give Next, then a pause).
8. Android playback resumption from the system media controls after the service is gone.
9. Make `app-gate` a required check in branch protection (today only the firmware jobs are required).
10. The deferred phase 3 device check (its steps are in PROGRESS.md, phase 3).

## Device check (iPhone 15 Pro, Pixel 7, ideally a USB-C DAC)

Record each result with the date in PROGRESS.md. Fold failures into phase 4.

- Passthrough, [passthrough.md](passthrough.md) section 4: i1 speaker, i2 wired USB-C DAC, i3 rate change between
  tracks, i4 Bluetooth, i5 AirPlay (if at hand), i6 measurement mode (trial, only if the owner wants it) on the iPhone;
  a1 speaker, a2 USB-C DAC, a3 Bluetooth on the Pixel. a4 (USB mixer attributes) is blocked until the engine has a debug
  hook for `getSupportedMixerAttributes` / `setPreferredMixerAttributes`.
- A natural end and a gapless join with the screen locked (iPhone: large IO buffer; Pixel too).
- iPhone: Settings > Developer > Reset Media Services, while playing and while paused.
- Lock screen controls on both phones: play, pause, Next (including Next on the last song), Previous, seek.
- Wired headset: single, double and triple press.
- Bluetooth connect and disconnect mid-song.
- A phone call, Siri or the assistant, an alarm, and navigation prompts ducking the music.
- Pixel: hi-res FLAC and 24-bit WAV gapless (the 4 MiB read-ahead, #207).

## Open follow-ups

- Android, repeat one on a short file: Media3 queues up to 100 copies of it ahead (local playback reads 50 s ahead,
  `MediaPeriodQueue.MAXIMUM_BUFFER_AHEAD_PERIODS`), and each copy holds about 200 KiB of Java heap, of which only its
  64 KiB sample allocation counts against `TARGET_BUFFER_BYTES`. Heap dumps of `output_rate_test.dart` (1 s and 0.5 s
  FLAC fixtures on repeat one, CI run 49851407971, taken after a GC) held 14, 29 and then 41 queued periods at 4.9,
  7.9 and 10.2 MiB of app heap. Each period had one 64 KiB `Allocation`, a 64 KiB `DefaultExtractorInput.peekBuffer`,
  a 32 KiB `FlacExtractor` buffer and about 28 KiB of `SampleQueue` arrays, plus its own `Loader` thread (65 threads in
  the process). At the 4 MiB target that is about 64 copies and about 12 MiB, three times the intended read-ahead.
  This is what filled the CI emulator's 16 MiB heap (below). On a phone a 2 s track on repeat one would, by the same
  rules, queue some 16 to 25 copies: several MiB beyond the target and as many loader threads (estimated, not
  measured). Not fixed: it is engine behaviour (the load control or the period queue) and wants its own change and
  review. Measure it on the Pixel first.
- The CI emulator's 16 MiB Java heap (`output_rate_test.dart` out of memory on main after #213, run 48186409271, and on
  #218, run 49813933509) was a boot race in the API 29 image, now fixed in CI. The image sets `dalvik.vm.heapsize`
  only in `init.ranchu.rc`'s `on boot` rules, about 0.3 s after init starts the zygote, and sets no growth limit. A
  zygote that reads before then gives every app the runtime's default `-Xmx16m`. The app's own `Runtime.maxMemory()`
  was 16 MiB in every file of run 49846481312 and 512 MiB in run 49849634676, while `getprop` said 512m both times.
  The android-integration job now sets a phone's values (growth limit 256m, max 512m) and restarts the framework
  before the tests (`NEUPOD_EMULATOR_PHONE_HEAP=1`, `phone_heap` in `tool/android_integration_tests.sh`). The script
  prints each file's limit and peak heap use and fails a file whose app reports under 256 MiB. Peak use is up to 24
  MiB (`playback_rules_test.dart`), so 16 MiB was never enough.
- `alac_flac_test.dart`, "ALAC 16-bit 44.1 kHz plays to its end", the first file of the Android run, sometimes
  measures 0.76 to 0.79 s from playing to ended against at least 0.85 s (runs 46755182681 and 49849634676; the
  heap was 512 MiB in the second, so not the heap). Not investigated.
- `folder_access_test.dart`, "iOS: an iCloud placeholder is listed not downloaded and never read", fails on the local
  simulator (iPhone 18 Pro, iOS 27.2, `flutter test -d`): 6 of 6 on main's storage plugin and 6 of 6 on #213's,
  each a timeout at line 284 waiting for the queue `here, away, again` to end at index 2. The listing and scan checks
  pass. The player goes `loading 0, ready 0, idle null, ready null, ended null`: it leaves the queue after the first
  entry instead of skipping the not-downloaded one. Every local run logs an audio-session attach error (-10879), so the
  simulator's audio output is the suspect. CI's XCTest route passes it. Find why the engine ends the queue when the
  audio session fails to attach, and check on a phone that a not-downloaded song in an album is skipped (2026-12-08).
- iOS rescan: a picked iCloud Drive folder still asks every file for its download status (#213 fixed local folders).
- No test times a cold first gapless Ogg join on iOS.
- A debug comment in `PlaybackService.kt` about `Mp3GaplessExtractor` is slightly stale since #203.
- `DirectTrim` keeps one transient copy per lossy hi-res buffer (garbage, not retained; #207).
- An Ogg file without an end-of-stream flag and with trailing junk plays untrimmed.
- iOS pauses on every interruption "began", including the stale one iOS sends when a suspended app wakes
  (`wasSuspended` is not checked): it marks the session inactive even if nothing was playing (#210).
- iOS: right after a resume, before the first render, the reported position reads about 22 ms behind the pause point
  (CI: 213 then 191 ms). Harmless today; the remote-commands test waits for the position to move on (#210).
- iOS damaged ALAC: damage after the first 8 packets is not caught at open (decision 0016).
- iOS queue edits (#215; owner's interim, 2026-12-17): the engine lines up the next song only in the current song's
  last 10 s (the song is scheduled in two parts, and the first part's playback opens the window), so an edit before
  that changes what gets lined up and never touches the song playing. An edit inside the window must reschedule the
  song playing (`AudioEngine.rescheduleCurrent`: an AVAudioPlayerNode cannot withdraw a scheduled segment or stop at a
  future time). The song goes on from the frame the node has rendered (the player's time at its last render time; the
  cycle starting there is not rendered yet, and counting it skipped a cycle of the song, about 430 frames on CI, hidden
  by as much silence until the join test counted silent frames against the song's own, `support/edit_check.dart`),
  restarted with `play(at:)` the next render cycle: a cycle or so of silence, more when the main thread is late. The
  join test allows that silence only in the window, only on iOS (`_interimSilence`, 2048 frames). Also known there:
  for Ogg (Opus, Vorbis) `makeFeed` decodes 2 x 32768 frames synchronously after the stop; the cycle length comes from
  one observed gap (checked against `ioBufferDuration`); each such edit waits on the main thread for up to 150 ms; no
  Vorbis edit case is measured.
  **Follow-up: design (a), two alternating player nodes.** Each song goes on the idle node, started with `play(at:)` at
  the sample time the current one ends; an edit stops and refills only the idle node, which has not started, so the
  song playing is never touched and there is no window. Probe first, in one CI run: that two player nodes share one
  render timeline and join sample-exactly with `play(at:)` (the output node's render time is on another timeline, 36k
  to 57k frames off on CI). Then move the debug capture's tap to a submixer and recheck every gapless, prepare and
  interruption test. Alternatives: (b) a sample-accurate gate (a small AUAudioUnit after each player node that mutes
  at a render timestamp) with a spare node for the handover; (c) a custom `AVAudioSourceNode` renderer that pulls the
  decoded audio itself (exact by construction, a full rewrite).
- iOS line-up window, Ogg (#215): a long Ogg song is scheduled as two ranges, and each range is a feed of its own, so
  the second feed costs a synchronous seek and a 2 x 32768-frame decode on the main thread at each load and in
  `prepared()`, and doubles the 4 MB of rings. It partly undoes decision 0015's off-main prepare; prepare the second
  range off the main thread too, or let one feed serve both ranges.
- iOS line-up window, coverage (#215): the 10 s seam is tested only with FLAC (`gapless_flac_long`). Add long Vorbis,
  MP3 and AAC pairs to the fixture generator and the join test.

## How the team worked this phase

- **macOS runner capacity.** Jobs cancelled with 0 steps ("not acquired") are infrastructure, not the code: rerun the
  failed jobs only, `gh run rerun <id> --failed`. Never rerun to get past a real failure.
- **iOS CI** is three shards, `ios (1/3)` to `ios (3/3)` (`mobile/tool/ios_integration_tests.sh SHARD COUNT`); the
  integration step limit is 50 min per shard. Add a shard when one passes about 10 files.
- **Simulator overloads** drop audio in a capture; the iOS timed tests set a case up again (at most 3 times) after a
  disturbed play (#196, #204). A failure after three disturbed attempts is "nothing measured", not a pass.
- **One heavy build at a time** through `~/bin/neupod-buildlock`. Disk is tight on the build Mac: late in the phase the
  engineers ran no local simulator or emulator runs and relied on CI. Delete `mobile/build`, `.dart_tool` and any
  `.xcresult` after local work.
- **`app-gate` is not a required check**: confirm every app job with `gh pr checks <n> --watch` before merging.
- Merge only reviewed PRs, squash, once every check on the reviewed head is green. Never force-push or rebase.
- Every brief says "do not run `gh pr merge`" and "never kill processes you didn't start". Check what agents claim
  (files exist, test counts real, `git ls-tree`).
- Goldens are regenerated only in CI (`gh workflow run app.yml --ref <branch> -f update_goldens=true`).

## Device builds

From `mobile/`, one heavy build at a time through `~/bin/neupod-buildlock`. The iOS signing team is the one in the
local provisioning profile; read it from there, never commit it.

1. `flutter build ios --config-only --profile --no-codesign`
2. `xcodebuild -workspace ios/Runner.xcworkspace -scheme Runner -configuration Profile -destination generic/platform=iOS
   -derivedDataPath <scratch> DEVELOPMENT_TEAM=<team> -allowProvisioningUpdates build`
3. `xcrun devicectl device install app --device <udid> <scratch>/Build/Products/Profile-iphoneos/Runner.app`

Android: `flutter build apk --profile` and `adb install -r`. Delete `mobile/build` and `.dart_tool` afterwards.

## Known flaky things

- DNS to github.com sometimes fails (sqlite3 native-assets download; CI prefetches it, #192); Maven Central sometimes
  answers 429. Retry.
- Local iOS integration tests: pass `-collect-test-diagnostics never`, or a failure copies gigabytes into the
  `.xcresult`.
