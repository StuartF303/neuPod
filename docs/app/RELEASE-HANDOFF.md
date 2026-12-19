# Test release tooling: handoff to the app lead

_Written 2026-12-19 by the session that built it (PR #220, merged as `4940b9f8`). Read this once, fold the open items
into [HANDOFF.md](HANDOFF.md) and [PROGRESS.md](PROGRESS.md) as you see fit, then delete this file._

## What is done (on main)

- **Skill** `.claude/skills/neupod-release/` (SKILL.md plus `reference/`: setup, flow, invite, feedback,
  troubleshooting, api-facts). It is in the repo on purpose (owner: skills are shared across machines) and holds no
  keys, IDs or emails. The `neupod` skill links to it.
- **Scripts** `scripts/app/release/`: `preflight`, `build`, `verify`, `upload`, `status`, `invite`, `feedback`, `notes`,
  each with `--help`. Offline self-test: `scripts/app/release/test/run.sh` (44 pass). fastlane 2.243.0 is pinned in
  its own Gemfile and is used for uploads only.
- **Guards**, each tested against a case that should fail:
  - `upload` and `invite` refuse agents (`CLAUDECODE` or `NEUPOD_AGENT` set) and need a typed yes on a real TTY.
  - Only internal or closed tracks; never production or beta.
  - An upload must have passed `verify` with the same sha256, be built from a clean tree, and use a build number
    above every one already uploaded (ledger `~/.neupod-signing/uploads.csv`).
  - `verify` checks signing, permissions (`expected/android-permissions.txt`), entitlements
    (`expected/ios-entitlements.txt`), no INTERNET permission, and that the app privacy manifest is present.
  - Gradle fails rather than debug-signing when `NEUPOD_RELEASE_SIGNING=required` and there is no `key.properties`.
- **App changes**:
  - `ITSAppUsesNonExemptEncryption` = NO in `Info.plist`.
  - New `mobile/ios/Runner/PrivacyInfo.xcprivacy`: no tracking, no data collected; required-reason APIs FileTimestamp
    C617.1 and 3B52.1, SystemBootTime 35F9.1, DiskSpace E174.1 (sqlite3 calls statfs). `neupod_audio`'s manifest
    gained UserDefaults CA92.1.
  - Release builds strip the integration-test audio from `pubspec.yaml` while they build, then put it back. A
    leftover `pubspec.yaml.release-backup` means a build was killed; see `reference/troubleshooting.md`.
  - Android release signing from an uncommitted `key.properties`; iOS team from an ignored
    `ios/Flutter/Signing.local.xcconfig`.
- **CI** (`app.yml`): `check` runs the scripts' self-test and shellcheck. New jobs `release-check-android` and
  `release-check-ios` build unsigned and run `verify --unsigned`; they run on `app-v*` tags and on manual dispatch with
  `release_check`, are not in `app-gate`, and use no secrets. Both passed on the PR's final head.
- **Docs**: RELEASE.md has a "Test builds" section (owner answers, a record table, checklist items ticked);
  PROGRESS.md phase 8 items and a 2026-12-17 Note; CHANGELOG entry.

## Owner answers already recorded (2026-12-17, in RELEASE.md)

1. Placeholder board pictures are fine in **test** builds; a production build must pass
   `tool/check_release_boards.dart`.
2. Play account is personal, created after 13 Nov 2023, so a closed test is required before production. Use both the
   internal and closed tracks.
3. TestFlight: internal now, external later.
4. Feedback goes to an email that is not the owner's personal address; it lives only in
   `~/.neupod-signing/release.env` (`FEEDBACK_EMAIL`). A ticketing system later.

## Open questions for the owner

1. **May agents run `upload` and `invite` after the owner says yes?** Today they refuse agents outright. The prompt
   said not to change this without asking, so it is unchanged until the owner answers.
2. **Lowest App Store Connect role for the API key** (probably App Manager): not confirmed; Apple's role table did not
   render. The owner checks it when making the key.
3. Other "not confirmed" API facts are listed in `.claude/skills/neupod-release/reference/api-facts.md`; the
   `betaTesters` and `betaTesterInvitations` request shapes matter most, since `invite` uses them on first run.

## Owner setup still to do (nothing can be uploaded until it is)

Full steps: `.claude/skills/neupod-release/reference/setup.md`. In short:

1. Apple: app record, API key into `~/.neupod-signing`, internal TestFlight group, team ID in
   `Signing.local.xcconfig`.
2. Google: Play declarations, upload keystore and `key.properties`, its SHA-256 as `PLAY_UPLOAD_CERT_SHA256`, service
   account with Play access, internal and closed tracks.
3. `~/.neupod-signing/release.env` filled in.
4. Run `scripts/app/release/preflight`; it names anything missing.

## Not tested yet (needs the owner's keys)

- A real upload or invite to either store.
- A signed iOS export with the real team (the `-allowProvisioningUpdates` fallback is untested too).
- `status` and `feedback` against real accounts (error paths were tested with fake keys: 401 and invalid_grant are
  reported cleanly).

## Suggested next steps for the lead

- Add the open questions above to HANDOFF.md's owner list.
- When the owner has done setup: owner runs `preflight`, then `build`, `verify`, `upload` (the owner, not an agent),
  then `status`. Record the first build in RELEASE.md's table and fix anything the first real run shows in
  `api-facts.md`.
- Keep the two release-check jobs passing; any new permission, entitlement or privacy API must update
  `scripts/app/release/expected/` or the privacy manifests, or `verify` will fail.
