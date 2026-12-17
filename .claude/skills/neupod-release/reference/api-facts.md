# API facts, checked against the official docs

Checked 2026-12-17 against developer.apple.com, docs.fastlane.tools, rubygems.org, developers.google.com,
support.google.com and developer.android.com. **Confirmed** = read in the current official docs. **Not confirmed** =
not found there; the scripts treat it with care and the owner checks it on first use. Re-check before relying on a
"not confirmed" item, and update this file.

## App Store Connect

| Fact | Status |
| --- | --- |
| `POST /v1/betaTesters` creates a tester assigned to a group, build or app | Confirmed (endpoint); **not confirmed**: required attributes (we send email, firstName, lastName), relationship name `betaGroups`, and that it emails the invitation itself |
| `POST /v1/betaTesterInvitations` sends or resends an invitation | Confirmed; relationship names `app`, `betaTester` **not confirmed** |
| `GET /v1/apps/{id}/betaFeedbackScreenshotSubmissions`: fields comment, email, deviceModel, osVersion, createdDate, screenshots, build, tester…; `filter[build]`; limit 200 | Confirmed |
| `GET /v1/apps/{id}/betaFeedbackCrashSubmissions`; `GET /v1/betaFeedbackCrashSubmissions/{id}/crashLog` → `logText` | Confirmed |
| `GET /v1/builds/{id}/metrics/betaBuildUsages`: installCount, crashCount, sessionCount, inviteCount, feedbackCount | Confirmed (fields from Apple's example response) |
| `GET /v1/apps/{id}/metrics/betaTesterUsages` and `/v1/betaGroups/{id}/metrics/betaTesterUsages`: `period` P7D/P30D/P90D/P365D, `groupBy=betaTesters` (needed on the app one) | Confirmed |
| `GET /v1/betaGroups/{id}/metrics/publicLinkUsages` | Confirmed; its fields **not confirmed** |
| Build attributes `expired`, `expirationDate`, `uploadedDate`, `processingState` (PROCESSING, FAILED, INVALID, VALID), `usesNonExemptEncryption` | Confirmed |
| `buildBetaDetails.internalBuildState`: PROCESSING, PROCESSING_EXCEPTION, MISSING_EXPORT_COMPLIANCE, READY_FOR_BETA_TESTING, IN_BETA_TESTING, EXPIRED, IN_EXPORT_COMPLIANCE_REVIEW; `externalBuildState` adds READY_FOR_BETA_SUBMISSION, WAITING_FOR_BETA_REVIEW, IN_BETA_REVIEW, BETA_REJECTED, BETA_APPROVED, NOT_APPLICABLE | Confirmed |
| betaGroups: isInternalGroup, hasAccessToAllBuilds, publicLinkEnabled, publicLink, publicLinkLimit, feedbackEnabled | Confirmed |
| `GET /v1/betaGroups/{id}/betaTesters` with `fields[betaTesters]=state` | `state` confirmed as a field; the path follows the API's relationship pattern, **not separately confirmed** |
| Webhooks: BETA_FEEDBACK_CRASH_SUBMISSION_CREATED, BETA_FEEDBACK_SCREENSHOT_SUBMISSION_CREATED, BUILD_UPLOAD_STATE_UPDATED, BUILD_BETA_DETAIL_EXTERNAL_BUILD_STATE_UPDATED | Confirmed (not used: need a public server) |
| A team API key can't be limited to one app | Confirmed |
| Lowest role to upload and to manage testers (App Manager?) | **Not confirmed**: the role table didn't render; check https://developer.apple.com/help/account/access/roles |
| No API lists agreements; a missing one gives 403 `FORBIDDEN.REQUIRED_AGREEMENTS_MISSING_OR_EXPIRED` | **Not confirmed officially** (Apple developer forums only) |
| JWT: ES256, `aud: appstoreconnect-v1`, at most 20 minutes; an individual key has no `iss` and uses `sub: user` | ES256/aud/20 min from Apple's key docs as known; individual-key claims **not re-checked** |
| TestFlight: 100 internal (App Store Connect users), 10,000 external, 90 days, first external build needs Beta App Review, later ones "may not need a full review" | Confirmed |
| `ITSAppUsesNonExemptEncryption`: NO when no encryption or only exempt encryption | Confirmed |
| Upload log prints `UPLOAD SUCCEEDED`; a build may take 5+ minutes to list | Forum evidence only; no official processing time |
| "Expire Build" in App Store Connect's TestFlight build page | **Not confirmed** in docs this round |

## fastlane

| Fact | Status |
| --- | --- |
| Latest 2.243.0 (2026-12-11); 2.240.0 fixed "upload_to_testflight and altool: report failure, but upload succeeds" (#30196) | Confirmed |
| `upload_to_testflight` (pilot): ipa, api_key_path, skip_waiting_for_build_processing, distribute_external, groups, changelog, skip_submission, uses_non_exempt_encryption, submit_beta_review | Confirmed. With skip_waiting, distribute_external and changelog can't apply: What to Test is set in App Store Connect |
| `api_key_path` JSON: key_id, issuer_id, key (`\n` line breaks); duration ≤ 1200, in_house optional | Confirmed |
| `upload_to_play_store` (supply): aab, track, release_status (completed, draft, halted, inProgress), json_key, package_name, validate_only, metadata_path, skip_upload_* | Confirmed; `validate_only` checks without publishing |
| `google_play_track_version_codes`, `google_play_track_release_names` | Confirmed (not used; `status` reads the API directly) |
| `fastlane pilot upload` and `fastlane supply` take the actions' options as `--option value` on the command line | Standard fastlane behaviour, **not separately checked** for every option |

## Flutter / Xcode

| Fact | Status |
| --- | --- |
| `flutter build ipa --export-method` values app-store (default), ad-hoc, development, enterprise; `--export-options-plist` | Confirmed (flutter_tools source) |
| ExportOptions `method` = `app-store-connect` on Xcode 15.4+ | From a flutter_tools comment, not Apple's docs |
| Whether `flutter build ipa` passes `-allowProvisioningUpdates` | **Not confirmed**; `build` falls back to `xcodebuild -exportArchive -allowProvisioningUpdates` |
| `#include?` (optional include) in an xcconfig | Used in `Release.xcconfig`; checked by the unsigned CI archive build, which has no `Signing.local.xcconfig` |

## Google Play

| Fact | Status |
| --- | --- |
| Internal track: up to 100 testers, available within minutes, not searchable; opt-in link only once the app is published | Confirmed |
| `edits.testers` (get, patch, update) has only `googleGroups`; "email lists are not supported by this resource" | Confirmed; which tracks it accepts **not confirmed** |
| Opted in to internal ⇒ can't receive open or closed test versions until they opt out | Confirmed (that direction) |
| Personal accounts created after 13 Nov 2023: 12 testers opted in for 14 continuous days | Confirmed |
| versionCode max 2,100,000,000; a used one can't be uploaded again; must be greater than the current | Confirmed |
| "does not allow any existing users to upgrade" = versionCode not above the newest | **Not confirmed officially** (consistent with Play's own warning text) |
| "Only releases with status draft may be created on draft app"; the first bundle by hand | **Not confirmed officially** (third-party reports) |
| Play App Signing on by default; upload key vs app signing key | Confirmed; menu path to the upload certificate's SHA-256 **not confirmed** |
| No Cloud project link needed; service account invited in Users and permissions | Confirmed; app-level-only grants for the Publishing API **not confirmed** |
| Permissions: Release apps to testing tracks; Manage testing tracks and edit tester lists; View app information (read-only) for Reporting | From help snippets; exact set **not confirmed** |
| Reporting API v1beta1: `apps/{app}/crashRateMetricSet:query`, `anrRateMetricSet:query`, metrics crashRate, userPerceivedCrashRate, distinctUsers (and ANR equivalents), DAILY (America/Los_Angeles) or HOURLY | Confirmed |
| `userCohort` APP_TESTERS on crash and ANR queries | Confirmed |
| `errorIssues:search`, `errorReports:search` with `filter`, `interval`, `pageSize` | Confirmed; the filter syntax `versionCode = N` **not confirmed** (an error is saved and shown as a gap) |
| Minimum-data thresholds and freshness latency | **Not documented**; the script reads `freshnessInfo` |
| Reviews API covers production only (last 7 days); testing feedback is in Play Console | Confirmed (production only); where testing feedback appears in Play Console **not confirmed** |
| Release statuses draft, inProgress, halted, completed; tracks internal, alpha (closed), beta (open), production | Statuses confirmed; track names confirmed through fastlane's docs |
| Halting a release on a testing track | **Not confirmed** |
| Play release notes up to 500 characters per language; TestFlight What to Test up to 4,000 | **Not re-checked this round** |
| `keytool -printcert -jarfile` on an `.aab` shows its signer | Not documented for `.aab`; **tested here** on real bundles (debug and upload key) |
