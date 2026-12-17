# Release flow in detail

## Versions

- **Version name** from `mobile/pubspec.yaml` (`version: 1.0.0+1` gives `1.0.0`; the `+1` is not used).
- **Build number**: epoch seconds at build time (`date +%s`), the same for both platforms of one `build all`. It
  always rises and stays under Play's 2,100,000,000 until 2036. Both go to Flutter as `--build-name` and
  `--build-number`; no project file is edited.
- To build iOS later with the number Android got: `build ios --build-number <n>`. `build` checks the number only against the platform it
  builds, so this works even after Android's upload.
- `~/.neupod-signing/uploads.csv` records every upload attempt (success or not). `build` and `upload` refuse a number
  at or below the highest recorded for that platform: once uploaded, a number can't be reused or lowered, and Play
  then refuses the release ("does not allow any existing users to upgrade").

## Steps

1. **Merge to main, CI green.** `gh pr checks <n> --watch`; `app-gate` is not a required check yet (HANDOFF.md owner
   question 9), so read every app job. Jobs cancelled with no steps were never given a runner: `gh run rerun <id> --failed`.
2. **Release check.** `gh workflow run app.yml --ref main -f release_check=true`. The `release-check-android` and
   `release-check-ios` jobs build release files of both platforms with no signing, run `verify --unsigned` on them,
   the board-picture check (a warning for test builds) and draft the tester notes (the run's summary and the
   `tester-notes` artifact). Agree the notes' wording with the owner. TestFlight's What to Test takes 4,000
   characters; a Play release note 500.
3. **Agent: preflight, build, verify, report.**
   ```sh
   scripts/app/release/preflight
   scripts/app/release/build android            # signs with the upload key from key.properties
   scripts/app/release/build ios --no-codesign  # a check build only, if the agent is over SSH
   scripts/app/release/verify android
   ```
   The agent reports: version and build number, commit, the verify output, warnings (placeholder boards, test audio
   bundled, encryption key), and the exact commands for the owner. The owner then runs, in Terminal on the Mac:
   ```sh
   scripts/app/release/build ios --build-number <n>   # the number Android got
   scripts/app/release/verify ios --build <n>
   ```
4. **Owner: upload.**
   ```sh
   scripts/app/release/upload ios --build <n>
   scripts/app/release/upload android --build <n> --track internal [--draft]
   ```
   Each shows the file, its hash, the version, the destination and the command, then asks for `<version>+<n>`
   typed back. `--dry-run` shows it without sending; `--validate` (Android) has Play check the bundle without
   publishing. The closed track comes once internal looks good: either promote the same release in Play Console
   (the internal release > Promote release > Closed testing), or send the next, higher build there with
   `upload android --build <m> --track closed`. `upload` never sends the same number twice.
5. **status.** `scripts/app/release/status`. iOS: the build appears after processing (5 minutes or more), then
   `internal IN_BETA_TESTING`. If it says `MISSING_EXPORT_COMPLIANCE`, answer the encryption question in App Store
   Connect (`setup.md` section 5). Android: the track shows the versionCode `completed` (or `draft`).
6. **Owner smoke test, over the previous build.** Install from TestFlight and the Play Store (not a local build) on
   the iPhone and Pixel *over* the build already installed, so upgrade problems show. Open, choose a folder, play,
   lock-screen controls, resume after closing. Note the result with the date in PROGRESS.md (Phase 8 Notes).
7. **Invite** (`reference/invite.md`), or tell existing testers.
8. **Feedback** after 1, 3 and 7 days: `scripts/app/release/feedback --build <n>`. The agent reads
   `~/.neupod-signing/feedback/<version>+<n>/report.md`, sums it up for the owner (without names or addresses), and
   shows the issue drafts before anything is posted.
9. **Record.** `git tag app-v<version>+<n> <commit> && git push origin app-v<version>+<n>` (the tag also runs the
   release-check jobs), and add a row to [RELEASE.md, Test builds](../../../../docs/app/RELEASE.md#test-builds):
   version, build, date, platforms and tracks, TestFlight expiry.

## Bad build

There is no rollback to a lower number on either store.

1. **Stop testing it.**
   - TestFlight: App Store Connect > TestFlight > iOS builds > the build > **Expire Build**. Testers can no longer
     install or open it. (Removing it from a group also stops new installs.)
   - Play: Test and release > Testing > the track > replace the release with a fixed, higher build. Halting a
     testing release is not confirmed to be possible on every track (`api-facts.md`); if Play offers "Halt", use it.
2. **Fix and ship a higher build number** through the whole flow above.
3. **Tell testers**: what was wrong, whether to stop using it, and to update (not delete) when the new build arrives.
4. Record it in RELEASE.md's table (the bad build's row: "expired, replaced by <n>").

## Before a store release (not a test)

`build --production` fails on a placeholder board picture (and sets `NEUPOD_STORE_BUILD=1` for Gradle's own
check). Production submission and App Store review are done by the owner in the consoles; the scripts refuse them.
