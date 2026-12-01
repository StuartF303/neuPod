# Phone app: session handoff

_Last updated 2026-12-01 (evening, before a reboot). The project record is [PROGRESS.md](PROGRESS.md); the brief is [TEAM-BRIEF.md](TEAM-BRIEF.md);
the store plan is [RELEASE.md](RELEASE.md); the paste-in loop prompt is [LOOP-PROMPT.md](LOOP-PROMPT.md).
This file is the "where we stopped" note for the next lead session. Replace it, don't append to it._

## Rules that outrank the plan

- [`docs/constitution.md`](../constitution.md) outranks any plan or spec. Check work against it.
- [ADR-0022](../adr/0022-one-player-ui.md): one player UI on every device and the app. A difference needs a hardware or
  platform reason, as a setting or build option; a UI change lands everywhere or is logged in the backlog.

## State of main

- **Phases 0 to 2 done; gates 1 and 2 closed.** Phase 3 build work all merged (#141 to #168).
- **The phase 3 device check is deferred by the owner** (2026-11-30: carry on with later phases, he checks later). Both
  phones were prepared on 2026-11-30 (profile builds, with the 20,000-track scale library on the Pixel at
  `/sdcard/Music/neuPod-scale-20k` and in the iPhone app's Documents as `neuPod-scale-20k`).
- **Phase 4 is mostly merged (#183 to #197):** fixtures, the firmware queue port, the playback contract, the route
  icon, Android ALAC, both engines, the queue controller and resume, the CI SQLite prefetch, iOS Ogg and Opus (#194)
  and the iOS engine hardening (#197). What is ticked is in PROGRESS.md; the Notes entries of 2026-12-01 have the
  details and the known follow-ups.
- **Open in phase 4:**
  - **PR #196**, Android lossy trimming (gapless MP3, Vorbis, Opus) plus the test engineer's playback-rules, decode and
    gapless tests. Reviewed clean twice; every check green except `ios`, which failed three runs on different cases
    (Vorbis correlation, an ALAC wall-clock bound, a WAV checksum), each with simulator HAL overloads in the log
    (`IOWorkLoop: skipping cycle due to overload`). Rerunning is not the fix: the iOS capture and tests are being made
    robust to overloads with no check loosened. Found so far: the overloads drop stretches of output (runs of exact zeros inside a copy, total length unchanged), the
    decoders and the capture are fine. Work in progress is on `origin/wip/app-ios-capture-overload` (3af44c2: #196 plus
    main, with a temporary CAPDIAG trace in `PcmCapture.swift` that must not merge). Next: find a signal that marks a
    dropout (node-time gaps or offset changes), expose it as a debug capture field, and have the iOS decode, gapless and
    ALAC wall-clock tests set the case up again (at most 3 times) when a measured play was disturbed; fall back to
    offline manual rendering if no signal works. Analysis scripts are kept in `~/neupod-app-wip/oggspike/` (not in the
    repo). Merge #196 only when `ios` is green with no check loosened.
  - Follow-ups: an explicit end-of-queue engine event; iOS reports a damaged ALAC file as playable; resume matching by
    (folder, relative path); iOS main-thread decode at a gapless join; an Android MP3 decoder allowlist.
  - The sample-rate passthrough report.
  - Interruptions and headset buttons: to confirm against the engines.
  - The phase 4 device check, which now includes: on the iPhone with the screen locked, a natural end and a gapless join;
    Settings, Developer, Reset Media Services while playing and while paused.
- **Owner questions outstanding (asked 2026-11-30):**
  - Play Next, Add to Queue, reorder and clear: what each does, and the gesture.
  - Resume after a call.
  - Route icons for wired headphones, car and Android Auto, hearing aid, HDMI and other.
  - The format line for the achieved rate.
  - A "Resume playing" setting.
  - The deferred phase 3 device check.
- **Next:** finish the open phase 4 items, then phase 5 (screens) once the queue questions are answered.

## Open PRs not the app team's

- #156 UI-25 (firmware, AMOLED full art): held for the AMOLED bench.
- #180 mechanical parts: not ours.

## Device builds

The owner's iPhone 15 Pro (iOS 27.2.1) and Pixel 7 (Android 17) are the targets. The iOS signing team is the one in
the local `net.stuartfraser.neupod` provisioning profile; read it from there, never commit it. From `mobile/`, one heavy
build at a time through `~/bin/neupod-buildlock`:

1. `flutter build ios --config-only --profile --no-codesign` (or `--release`)
2. `xcodebuild -workspace ios/Runner.xcworkspace -scheme Runner -configuration Profile -destination generic/platform=iOS
   -derivedDataPath <scratch> DEVELOPMENT_TEAM=<team> -allowProvisioningUpdates build`
3. `xcrun devicectl device install app --device <udid> <scratch>/Build/Products/Profile-iphoneos/Runner.app`

Android: `flutter build apk --profile` (or `--release`) and `adb install -r`. Files to the iPhone app's Documents:
`xcrun devicectl device copy to --domain-type appDataContainer --domain-identifier net.stuartfraser.neupod
--source <dir> --destination Documents/<name>`. Delete `mobile/build` and `.dart_tool` afterwards.

## Known flaky things

- **Network.** DNS to github.com sometimes fails, which breaks the sqlite3 native-assets download during `flutter
  test` or a build (CI now prefetches it with retries, #192). Maven Central sometimes answers 429. Retry; nothing is
  wrong with the code.
- **iOS CI.** The `ios` job is 60 minutes; slow macOS runners take 17 minutes to build. Read step times before raising
  a timeout. macOS runner capacity can cancel the job ("not acquired"): rerun with `gh run rerun <id> --failed`.
- **Local iOS integration tests.** A failing test makes `xcodebuild` copy gigabytes of simulator logs into the
  `.xcresult`. Pass `-collect-test-diagnostics never` locally.
- **Load.** Keep about 3 heavy engineers at once and watch disk.
- Check that "green" means tests ran: confirm counts are real, not all skipped.

## How the lead works

- Merge only after `gh pr checks <n> --watch` shows every check passing on the reviewed head; `gh pr merge N --auto
  --squash` once reviewed (the `ios` check is not required, so check it separately). Never force-push or rebase.
- Every subagent brief says "do not run `gh pr merge`" and "never kill processes you didn't start".
- **Check what agents claim** (files exist, test counts real). Re-review fix commits of native, firmware-port and
  data-safety code.
- Models: Opus for native code, exact firmware ports, data safety, hard CI and their reviews; Sonnet for UI from exact
  specs, tests and docs; Haiku for mechanical chores.
- Goldens are regenerated only in CI: `gh workflow run app.yml --ref <branch> -f update_goldens=true`, then download
  the artifact (docs/app/ENVIRONMENT.md "Goldens"). Never locally.
- The build Mac has 8 GB RAM: `~/bin/neupod-buildlock <command>`, delete `mobile/build` and `.dart_tool` after, remove
  merged worktrees.
- Branch protection on main: PR required (0 approvals), firmware jobs required, enforce admins, no force-push.
