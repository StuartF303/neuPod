# Release plan: neuPod phone app, R1 to the stores

Status: plan, 30 November 2026. This is phase 8 of [TEAM-BRIEF.md](TEAM-BRIEF.md). Its items are tracked in
[PROGRESS.md](PROGRESS.md) under "Phase 8: release". It starts only when phase 7 and gate 3 are closed.

The order is: **build, test, then release**. Builds go to the owner's phones and to testers first, via TestFlight
on iOS and a closed track on Google Play. Nothing goes to production until the owner closes gate 4.

## Who does what

The team prepares everything that lives in the repository. **The owner** does everything that needs his identity, money,
a signature or a store console:

| Owner only | Team |
| --- | --- |
| Apple Developer Program membership (about £79 a year) and the Paid Apps agreement, banking and tax forms in App Store Connect | Release build configuration, versioning, signing set-up that reads uncommitted local files |
| Google Play Console account ($25 once), identity verification, payments profile | The Android App Bundle (`.aab`) and iOS archive, built and checked locally |
| Choosing a personal or organisation account (decision R-2) and, for an organisation, the D-U-N-S number | Store listing text, screenshots, privacy answers and the privacy policy page, as files under `docs/app/store/` |
| EU trader status declaration on both stores (decision R-5) | In-app purchase code, if decision R-3 chooses it, with tests using the stores' sandbox and test cards |
| Uploading builds, inviting testers, answering review, pressing Release | A tester guide and the release checklist |
| Creating the in-app products in the consoles | Release notes per version |

The team never handles store passwords, API keys, signing keys or keystores, and never commits them. The repository is
public.

The commands for both sides are in the [neupod-release skill](https://github.com/StuartF303/neuPod/blob/main/.claude/skills/neupod-release/SKILL.md)
(`scripts/app/release/`): agents run `preflight`, `build`, `verify`, `status` and `feedback`; the owner runs
`upload` and `invite`, which refuse to run under an agent. Store secrets live in `~/.neupod-signing`, outside the
repository ([setup](https://github.com/StuartF303/neuPod/blob/main/.claude/skills/neupod-release/reference/setup.md)).

## Owner decisions (ask; do not guess)

| # | Question | Proposal |
| --- | --- | --- |
| R-1 | **Store name and marks.** A click-wheel player with "Pod" in its name may be refused under App Review guideline 5.2.5 (Rewound was pulled in 2019; spec Open questions 1 and 2) | Ask the owner for the listing name before writing the listing. Submit a TestFlight external build first to see how review reacts |
| R-2 | **Google Play account type.** A personal account created after 13 November 2023 needs a closed test with at least 12 testers, opted in for 14 continuous days, before production access. An organisation account (for example M8 Industries) skips that but needs a D-U-N-S number (allow up to 30 days) | Owner's choice. With a personal account, recruit 15 to 20 testers so drop-outs don't restart the 14 days |
| R-3 | **Price.** Paid up front (lowest price point about £0.29), free, or free with a one-time unlock | Free, with one non-consumable unlock (about £1.99 to £2.99) for Custom mode and saved looks, plus an optional tip purchase. Enrol in Apple's Small Business Program (15 %); Google Play is 15 % on the first $1M |
| R-4 | **Countries** | All, or all except the EU at first if R-5 is a problem |
| R-5 | **EU trader status.** A trader's contact address and phone are shown on the listing | Owner's choice. Leave the EU out until settled if needed |
| R-6 | **Privacy policy host** | A static page on stuartfraser.net or the repo's GitHub Pages: "no data collected, no network connection" |
| R-7 | **Support contact** shown on the listings | An address the owner chooses; never a personal one by default |

## Constraints that still hold

- **No network in R1.** If R-3 brings in purchases, check the billing libraries' merged Android manifest: Play Billing
  talks to the Play Store app over IPC and needs the `BILLING` permission, not `INTERNET`. Confirm this from the current
  documentation and the merged manifest, record it in a decision note, and keep the CI check that fails on `INTERNET`
  in the release manifest. If billing cannot work without `INTERNET`, stop and ask.
- **No analytics, crash reporting or ad SDK.** The privacy label is "Data not collected" on both stores.
- **No "iPod", no Apple marks** in the app, the screenshots, the listing text or the keywords.
- **Licences:** the app is MPL-2.0 and its source is public. The listing's description links the repository.

## Steps

1. **Release build set-up.** Version and build number scheme (`version:` in `pubspec.yaml`, build number from CI or
   date). Android release signing from an uncommitted `key.properties` (already a phase 7 item). iOS distribution
   signing by automatic signing with the owner's team, set locally. Both release builds are reproducible from the README.
2. **Store assets.** Under `docs/app/store/`: listing text (name per R-1, subtitle, short and full description,
   keywords, what's new), screenshots generated from the app (golden-style harness at each required size: iPhone 6.9"
   and 6.5", Android phone; Classic Light and Modern Dark), the feature graphic for Play, the privacy policy page, the
   answers for Apple's privacy label and Play's Data safety and content rating questionnaires.
3. **In-app purchase** (only if R-3 chooses it). A decision note on the package (`in_app_purchase` or an alternative).
   Unlock, restore purchases, a receipt check done on the device (no server), the tip purchase, and the Settings rows.
   Tests using StoreKit configuration files on iOS and license testers on Play.
4. **Gate 4 build.** Build the release `.aab` and the iOS archive. Install the release builds (not debug) on the owner's
   iPhone and Pixel. Run the release checklist below. Write the tester guide (`docs/app/store/TESTERS.md`): how to
   join, what to try, how to report.
5. **Gate 4: stop and show the owner.** The owner uploads to TestFlight and to Play's closed track, invites testers,
   and runs the test period (14 days minimum on a new personal Play account). The team fixes what testers find, in PRs,
   and the owner uploads new builds.
6. **Release.** When the owner says so: production submission notes, release notes, the version tag. The owner submits.

## Test builds

Test builds go to TestFlight and Play's testing tracks by the [release flow](https://github.com/StuartF303/neuPod/blob/main/.claude/skills/neupod-release/SKILL.md#release-flow):
merge green, release check and tester notes, agent preflight-build-verify, owner upload, `status`, owner smoke test
over the previous build, invite, feedback at 1, 3 and 7 days, tag `app-v<version>+<build>` and a row below. A bad
build is expired or replaced by a higher build number; there is no rollback
([bad build](https://github.com/StuartF303/neuPod/blob/main/.claude/skills/neupod-release/reference/flow.md#bad-build)).

Owner answers for test builds (2026-12-17):

- Placeholder Custom mode board pictures are allowed in **test** builds; a store release still needs
  `tool/check_release_boards.dart` to pass (`build --production`).
- Google Play: a **personal** account created after 13 November 2023, so production needs a closed test with 12 or
  more testers opted in for 14 continuous days. Both tracks: **internal** for the owner and close collaborators,
  **closed** for everyone counted towards the 14 days. Recruit 15 to 20.
- TestFlight: **internal** testers now; external later (prepare Beta App Review; see R-1).
- Testers write to a dedicated, non-personal feedback address, kept out of the repository (`release.env`), to move
  to a ticketing system later (R-7).

Phase 8 proper still starts after gate 3; sending a test build before then is the owner's call each time.

| Version | Build | Date | Where | TestFlight expiry | Notes |
| --- | --- | --- | --- | --- | --- |
| | | | | | (none yet) |

## Release checklist (per build)

- [ ] Release build installs and launches cold on the iPhone and the Pixel
- [ ] Pick a folder, scan, play, background, lock screen, resume
- [ ] No `INTERNET` permission in the merged release manifest; iOS makes no network requests (check with the network
      inspector in Instruments)
- [ ] Version and build number increased (`scripts/app/release/verify` checks both, the signing key, the permissions and
      entitlements, and that it is not a debug build)
- [ ] Licences screen and `LICENSE.md` current
- [x] Privacy manifests: the app's own (`ios/Runner/PrivacyInfo.xcprivacy`) and each plugin's, checked by `verify`
      (2026-12-17); revisit them when code starts using another required-reason API
- [ ] No "iPod" or Apple marks in the build, the screenshots or the listing
- [ ] Purchases (if any): buy, restore, reinstall and restore, all in the sandbox
- [x] Test-only assets left out of the release build (2026-12-17: `scripts/app/release/build` leaves them out and
      `verify` fails a build that has them): `integration_test/assets/test_media/` and `integration_test/assets/audio/` are in `pubspec.yaml` assets for the tests (about 0.9 MB); the store build must not bundle them
- [ ] Release notes written
