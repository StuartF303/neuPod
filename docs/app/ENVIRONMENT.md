# Build environment: neuPod phone app

The machine the app is built and tested on, as checked at the start of phase 0. Update it when the toolchain changes.

Checked 2026-11-21 on the owner's Mac, over ssh in `tmux`.

| Part | Version | Notes |
| --- | --- | --- |
| Mac | Apple M1, 8 GB RAM, macOS 26.5.1 (25F80) | 8 GB is tight: run one emulator or simulator and one build at a time |
| Flutter | 3.50.1 stable (framework `ae9b586f34`, 2026-11-18), Dart 3.14.0 | Homebrew cask `flutter` |
| Xcode | 26.5 (17F42), command-line tools at `/Applications/Xcode.app/Contents/Developer` | First launch done |
| CocoaPods | 1.17.0 | Homebrew |
| iOS simulator | iOS 26.5 runtime (23F77): iPhone 17, 17 Pro, 17 Pro Max, 17e, Air | iOS 18.6 runtime (22G86) added on 2026-11-21 for testing the minimum, with the owner's approval |
| JDK | Temurin 17.0.21.1, set with `flutter config --jdk-dir` | A Homebrew OpenJDK 21 is also on `PATH`; Flutter is pinned to 17 to match CI |
| Android SDK | `~/Library/Android/sdk`: platforms 35 and 36, build-tools 35.0.0 and 36.0.0, platform-tools 37.0.3, emulator 37.3.10, cmdline-tools 21.0 | Licences accepted |
| Android emulator | AVD `neupod_api36`: Pixel 8, API 36, Google APIs, arm64-v8a | |
| GitHub CLI | 2.105.0, signed in, scopes include `repo` and `workflow` | |
| tmux | 3.8 | |

`flutter doctor -v`: every check passes. Its only warning is that it can't browse the network for the owner's iPhone, which
is expected while the phone is not attached.

## Set-up notes

- `scripts/app/bootstrap-mac.sh --no-agent` finishes cleanly. On the first run, `brew install` failed with "Cannot link
  ca-certificates" and then "Cannot link ruby", because Homebrew had left an old version of each package (and of
  libevent, libunistring, pcre2 and utf8proc) beside the new one. `brew cleanup <formula>` on each fixed it.
- The `temurin@17` cask runs a `.pkg` installer that needs the owner's password, which can't be typed at an ssh prompt
  without a terminal. It was run in a separate `tmux` window and the owner typed the password there.
- iOS CI runs on GitHub-hosted macOS runners.

## SQLite in CI

The `sqlite3` package bundles SQLite through a build hook: during `flutter build` or `flutter test` it downloads a
prebuilt library per target (for example `libsqlite3.arm64.android.so`) from the package's GitHub release, in one
attempt, and checks it against a sha256 pinned in the package. On 2026-11-30 that download failed in every
`android-integration` run from 20:42 UTC (runs 46508657382 and 46509737865, two attempts each, and 46518195702) with
"Unexpected response code: 618 jwt:expired" from GitHub's release-asset redirect, one ABI per run (arm64 or arm), while
the `android` job, building the same APK at the same minute, passed. The NDK download (needed since #188) was not the
cause: the hook ran after the NDK was installed, under a minute after its request, and the redirect's signed URL is
valid for 5 minutes; the runner clocks matched GitHub's job timestamps. The 618 came from GitHub's side.

So no CI job lets the hook download. In `check`, `android`, `android-integration`, `ios` and `goldens`, after
`flutter pub get`, `mobile/tool/ci_sqlite_prebuilt.sh`:

1. fetches the `libsqlite3` files for the runner's targets (Linux: `android` and `linux`; macOS: `ios`, `ios_sim`,
   `macos`) with `curl --retry-all-errors` and three outer attempts, each asking github.com for a fresh redirect, and
   checks each file against the sha256 in the package's `lib/src/hook/asset_hashes.dart` in the pub cache (the same
   check the hook makes). `actions/cache` keeps the folder (`~/.cache/neupod-sqlite3`) per OS and `sqlite3` version, so
   most runs download nothing;
2. serves the folder on `127.0.0.1:8787` and adds the package's documented `url_pattern` user-define to the job's working
   copy of `mobile/pubspec.yaml` (`hooks: user_defines: sqlite3: url_pattern: http://127.0.0.1:8787/$FILENAME`). The hook
   then "downloads" the same bytes locally and checks the hash again.

The committed `pubspec.yaml` has no `hooks:` section, so local and release builds are unchanged and the bundled SQLite is
byte for byte the same. This is build time only; the app makes no network connection (R1). When `sqlite3` is upgraded
the cache key changes and the script fetches the new release's files. If `pubspec.yaml` ever gets a `hooks:` section,
the script stops with an error: merge the `url_pattern` into it there.

## iOS integration tests in CI

The `ios` job of `.github/workflows/app.yml` is a matrix of three shards, `ios (1/3)` to `ios (3/3)`. Each is its own
`macos-26` runner: it boots its own iPhone 17 simulator, makes the first simulator build (about 7 min; everything before
the tests takes about 11 min), then runs `mobile/tool/ios_integration_tests.sh SHARD COUNT`. The script sorts
`mobile/integration_test/*_test.dart` (C locale), leaves out the `_android_` files, and gives file i (from 0) to shard
(i mod COUNT) + 1. For each file it builds the app with that file as its entry point and runs it with `xcodebuild
test-without-building`, one at a time, with no retry. To see which files a shard runs:
`bash tool/ios_integration_tests.sh --list 1 2` (from `mobile/`).

A shard fails when it has no files, and when a file passes no Dart test. XCTest sees one test per file, so the script
counts the Dart tests from the flutter test reporter's lines in the app's output (`(setUpAll)` and `(tearDownAll)` are
not counted) and writes a table per shard (file, result, passed, skipped, minutes) to the job's summary. A file
whose build or xcodebuild run fails still gets its row (`build failed` or `failed`, with the exit code) before the
shard stops.

Timing, from the runs before the split: a file takes 1.4 to 3.0 min, and a shard's first file 4.9 to 6.0 min because it
pays the first native build. One job running everything took 30.4 min for 13 files (run 46601981618) and 41.2 min for
16 (run 46676084312), against a 42 min limit. Two shards of 8 files take about 24 min each; the step limit is 50 min
and the job limit 75 min. When a shard passes about 10 files, add a shard: one more number in the matrix's `shard`
list. `app-gate` needs the job id `ios`, whose result is success only when every shard succeeded, so it needs no change.
Branch protection on `main` requires only the firmware checks, not app job names.

## Platform-only integration tests

Most files in `mobile/integration_test/` run on both platforms: the `ios` shards run each one on an iPhone simulator, and
`android-integration` runs each one on the emulator (`mobile/tool/android_integration_tests.sh`). A file that checks
one engine's own behaviour carries the platform in its name:

- `*_ios_*_test.dart` (for example `playback_ios_engine_test.dart`) runs only in the `ios` job;
- `*_android_*_test.dart` (for example `playback_android_engine_test.dart`) runs only in `android-integration`.

The other loop leaves the file out by name, so neither loop runs a file whose tests would all be skipped. Each loop's
"ran no tests (none reported, or all skipped)" check still holds for every file it does run. Inside such a file,
keep the platform guard too (`if (!Platform.isIOS) ...`), so a local `flutter test` on the other platform skips it
rather than failing.

## Goldens (screenshot tests)

The golden PNGs under `mobile/test/ui/{components,screens,device}/goldens` are made and compared on one machine only:
the `goldens` job of `.github/workflows/app.yml`, on the GitHub-hosted `macos-26` image (the label the `ios` job uses,
never `-latest`). Text rasterises differently on Linux and on each macOS release: after the build Mac moved from macOS
26.5 to 27.2.1, every component and screen golden made on 26.5 failed there by 0.00 to 0.21 % of its pixels, all on
glyph edges, while the runner (macOS 26.7.2) reproduced 144 of them byte for byte (2026-11-22). So a local Mac is
not the reference.

- In CI the `goldens` job runs `flutter test test/ui/components test/ui/screens test/ui/device/goldens` with
  `NEUPOD_GOLDENS=compare` and fails on any mismatch. On failure it uploads the `golden-failures` artifact (each failed
  golden's master, test and diff images). It is one of the jobs `app-gate` waits for.
- The Linux `check` job runs the same tests without comparing pixels (overflow and exceptions still fail them).
- Locally, `flutter test` doesn't compare golden pixels and prints a note saying so. `NEUPOD_GOLDENS=compare flutter test
  ...` compares them, but a failure of about 0.1 % on glyph edges can be your Mac, not the app. `--update-goldens`
  writes nothing outside GitHub Actions.
- The job summary and the "Runner image" step log the image version (`ImageVersion`), which changes under the `macos-26`
  label when GitHub updates the image. If every golden suddenly fails by about 0.1 % on glyph edges with no app change,
  compare it with the run that made the PNGs and regenerate.

To regenerate (after an intended UI change, or an image update):

1. Push the branch, then run the workflow by hand with the input set:
   `gh workflow run app.yml --ref <branch> -f update_goldens=true` (or Actions > app > Run workflow, tick
   `update_goldens`). Only the `goldens` job runs, about 2 minutes. CI never pushes commits.
2. Download the `goldens` artifact: `gh run download <run-id> -n goldens -D /tmp/goldens`. It keeps the paths below
   `mobile/test` (`ui/components/goldens`, `ui/screens/goldens`, `ui/device/goldens`).
3. Copy it over the tree: `cp -R /tmp/goldens/. mobile/test/`, check `git status` and look at every changed PNG
   (only the screens you meant to change should differ), then commit them (`test(app): regenerate goldens ...`) and push.
   The next PR run's `goldens` job compares against them.

Never commit `failures/` folders.

## Owner answers that set the targets (2026-11-21)

- Bundle and application ID: `net.stuartfraser.neupod` (spec Open question 4).
- Minimum OS: iOS 18, Android 10 (API 29) (Open question 5).
- Android test phone: the owner's Pixel; model and Android version still to be recorded (Open question 6).
