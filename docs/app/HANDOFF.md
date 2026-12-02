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
  - Blocked on owner questions: Play Next, Add to Queue, reorder, clear (the rest of the queue item).
- **Phase 5 (screens) has not started.** Start it once the queue questions are answered, or start screens that do not
  depend on them, at the owner's word.

## Owner questions

1. Play Next, Add to Queue, reorder and clear: what each does and the gesture (asked 2026-11-30).
2. Resume after a call: iOS pauses for good, Android resumes by itself. Which? (Decisions 0001/0002 say "a call
   pauses", true on iOS only; left as is until he answers.)
3. Route icons for wired headphones, car and Android Auto, hearing aid, HDMI (none shown today).
4. The format line: show the achieved output rate as well as the file's format? (passthrough.md finding 1)
5. A "Resume playing" setting.
6. Should Stop clear the queue as on the device? The app keeps it (decision 0014).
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

- The CI emulator gives the app a 16 MiB heap despite `heapsize` 512m; the cause is unverified.
- `tool/android_integration_tests.sh` logs `getprop` heap values; log the app's own `Runtime.maxMemory()` instead.
- No test times a cold first gapless Ogg join on iOS.
- A debug comment in `PlaybackService.kt` about `Mp3GaplessExtractor` is slightly stale since #203.
- `DirectTrim` keeps one transient copy per lossy hi-res buffer (garbage, not retained; #207).
- An Ogg file without an end-of-stream flag and with trailing junk plays untrimmed.
- iOS pauses on every interruption "began", including the stale one iOS sends when a suspended app wakes
  (`wasSuspended` is not checked): it marks the session inactive even if nothing was playing (#210).
- iOS: right after a resume, before the first render, the reported position reads about 22 ms behind the pause point
  (CI: 213 then 191 ms). Harmless today; the remote-commands test waits for the position to move on (#210).
- iOS damaged ALAC: damage after the first 8 packets is not caught at open (decision 0016).

## How the team worked this phase

- **macOS runner capacity.** Jobs cancelled with 0 steps ("not acquired") are infrastructure, not the code: rerun the
  failed jobs only, `gh run rerun <id> --failed`. Never rerun to get past a real failure.
- **iOS CI** is two shards, `ios (1/2)` and `ios (2/2)` (`mobile/tool/ios_integration_tests.sh SHARD COUNT`); the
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
