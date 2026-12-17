# One-off set-up (the owner's jobs)

Do these once. Then `scripts/app/release/preflight` reports anything still missing, without printing any value.
Every name below that ends up in a file goes in `~/.neupod-signing`, never in the repo.

## 1. The signing folder

```sh
mkdir -p ~/.neupod-signing/{apple,google,android,logs}
chmod 700 ~/.neupod-signing ~/.neupod-signing/*
```

`~/.neupod-signing/release.env` (mode 600). KEY=VALUE lines; `~/` is expanded; it is parsed, not run:

```sh
APPLE_TEAM_ID=XXXXXXXXXX            # Apple Developer > Membership. Used only to sign; never committed
ASC_INTERNAL_GROUP=neuPod internal  # the TestFlight internal group's exact name
ASC_EXTERNAL_GROUP=                 # later: the external group's name
ASC_PUBLIC_LINK=                    # later: the external group's public link, if you turn it on
PLAY_UPLOAD_CERT_SHA256=AA:BB:...   # Play Console > Test and release > App integrity > App signing > Upload key certificate
FEEDBACK_EMAIL=                     # what testers write to: NOT a personal address (RELEASE.md R-7)
PLAY_INTERNAL_OPTIN_URL=            # from Play Console once the first internal release is published
PLAY_CLOSED_OPTIN_URL=              # likewise for the closed track
PLAY_NOTES_LANGUAGE=en-GB           # the Play listing's default language, for release notes
# Optional overrides of the default paths:
# ASC_API_KEY_JSON=~/.neupod-signing/apple/asc-api-key.json
# PLAY_JSON_KEY=~/.neupod-signing/google/play-service-account.json
# ANDROID_KEY_PROPERTIES=~/.neupod-signing/android/key.properties
# TESTERS_CSV=~/.neupod-signing/testers.csv
```

The feedback address: a dedicated mailbox or alias (for example on your own domain) that can later forward to a
ticketing system. Testers see it in their invitations and on Play's opt-in page.

## 2. Apple

1. **App record.** App Store Connect > Apps > + > New App: iOS, name per decision R-1 (a working name is fine for
   TestFlight), bundle ID `net.stuartfraser.neupod` (register it first under Certificates, Identifiers & Profiles >
   Identifiers if it isn't listed), SKU of your choice. Accept any pending agreements under Business (the free-apps
   agreement is enough for TestFlight; the Account Holder must accept).
2. **API key, for neuPod only.** Users and Access > Integrations > App Store Connect API > Team Keys > +.
   - Name it `neuPod release`. Use a new key, not Sorcha's or any other project's.
   - Role: the lowest that can upload builds and manage TestFlight testers and groups. That is probably **App
     Manager** (Developer may upload but not manage testers), but Apple's role table didn't load when this was
     checked: confirm at https://developer.apple.com/help/account/access/roles ("Upload builds", "Manage external
     TestFlight groups and add builds") before choosing. Never Admin.
   - Apple does not let a team key be limited to one app. Keeping it apart is what keeps Sorcha's credentials out
     of a public project, and lets you revoke it alone.
   - Download the `.p8` (only once possible). Then write
     `~/.neupod-signing/apple/asc-api-key.json` (mode 600), fastlane's format:
     ```json
     { "key_id": "KEYID12345", "issuer_id": "xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx",
       "key": "-----BEGIN PRIVATE KEY-----\n...\n-----END PRIVATE KEY-----" }
     ```
     (`\n` for the line breaks. Then delete the downloaded `.p8` or move it into `~/.neupod-signing/apple/`.)
3. **Internal tester group.** TestFlight > Internal Testing > + : name it as `ASC_INTERNAL_GROUP`, and turn on
   automatic distribution, so each new build reaches it without a click. Add yourself.
4. **Signing.** Automatic signing with your team. The first signed `build ios` (in Terminal, logged in to the Mac,
   Xcode signed in to your Apple ID) lets Xcode create the Apple Distribution certificate and the App Store profile.
   `scripts/app/release/build` writes the team into `mobile/ios/Flutter/Signing.local.xcconfig` (ignored by git;
   `Release.xcconfig` includes it only if present) and deletes it again afterwards.

## 3. Google

1. **Create the app.** Play Console > Create app: name per R-1, app (not game), free, the declarations.
2. **Required declarations** (Policy > App content): privacy policy (R-6), app access (none restricted), ads (no),
   content rating questionnaire, target audience, data safety ("no data collected"), government app (no), financial
   features (none), health (none). Until these and the store listing are complete, the app is a **draft** and the API
   accepts **draft releases only**: use `upload android --draft`, then roll the release out in Play Console.
3. **Play App Signing** is on by default for a new app: Google holds the app signing key; you keep the **upload
   key**.
4. **Upload key** (a keystore only you hold, never in the repo):
   ```sh
   keytool -genkeypair -v -keystore ~/.neupod-signing/android/upload-keystore.jks -alias upload \
     -keyalg RSA -keysize 2048 -validity 10000
   ```
   `~/.neupod-signing/android/key.properties` (mode 600; Gradle reads it through `NEUPOD_KEY_PROPERTIES`):
   ```properties
   storeFile=/Users/<you>/.neupod-signing/android/upload-keystore.jks
   storePassword=...
   keyAlias=upload
   keyPassword=...
   ```
   Back the keystore and its passwords up somewhere safe (a password manager). If the upload key is lost, Play can
   reset it, but it takes a support request and days.
   Put its certificate's SHA-256 in `release.env` now (verify checks every bundle against it):
   ```sh
   keytool -list -v -keystore ~/.neupod-signing/android/upload-keystore.jks -alias upload | grep SHA256:
   ```
5. **The first bundle by hand.** The first `.aab` may have to be uploaded in Play Console (Test and release >
   Testing > Internal testing > Create new release) before the API will take one: build and verify it with the
   scripts, then drag `~/neupod-release/<version>+<build>/neuPod-<version>-<build>.aab` into the page. Copy the
   upload certificate's SHA-256 shown under App integrity > App signing: it must equal `PLAY_UPLOAD_CERT_SHA256`.
6. **Service account, this app only.** Google Cloud console > a project for neuPod > IAM > Service accounts > create
   `neupod-release`, no Cloud roles; Keys > Add key > JSON, saved as
   `~/.neupod-signing/google/play-service-account.json` (mode 600). Enable the **Google Play Android Developer API**
   and the **Google Play Developer Reporting API** in that project. Then Play Console > Users and permissions >
   Invite new users > the service account's email > **App permissions** > neuPod only, with: View app information
   (read-only), Release apps to testing tracks, Manage testing tracks and edit tester lists. Nothing account-wide.
   Linking a Cloud project to the developer account is no longer needed.
7. **Testers and feedback.** Testing > Internal testing > Testers: an email list for you and close collaborators;
   Closed testing > create the closed track's list (`reference/invite.md`). Set the feedback URL or email on each to
   `FEEDBACK_EMAIL`.

## 4. Tools

```sh
brew install bundletool                    # verify reads the bundle's manifest with it
cd scripts/app/release && bundle install   # fastlane at the Gemfile.lock version (2.243.0 or later)
```

Ruby 3.1 or later (Homebrew's; macOS's own `/usr/bin/ruby` 2.6 is too old) needs `SSL_CERT_FILE=/opt/homebrew/etc/ca-certificates/cert.pem` (the scripts set it) and, with Little Snitch,
allow rules for `ruby` to `*.apple.com`, `*.googleapis.com` and `rubygems.org` (`reference/troubleshooting.md`).

## 5. Encryption export compliance (your decision)

`ITSAppUsesNonExemptEncryption` is **not set** in `mobile/ios/Runner/Info.plist`, so App Store Connect asks the
encryption question for every build, and a build waits in `MISSING_EXPORT_COMPLIANCE` until it is answered.

Apple: "Set the value to NO if your app, including any third-party libraries it links against, doesn't use
encryption, or if it only uses forms of encryption that are exempt" ([Complying with encryption export
regulations](https://developer.apple.com/documentation/security/complying-with-encryption-export-regulations)).

Evidence from the code (2026-12-17):
- No network connection at all (constitution VI): no `URLSession`, HTTP client or networking package.
- The only cryptography is hashing, which is not encryption: SHA-1 to name art-cache files
  (`mobile/lib/data/art/art_cache.dart`) and SHA-256 for the audio fingerprint
  (`mobile/lib/data/scan/audio_fingerprint.dart`), both from `package:crypto`. MD5 appears only in test code.
- No ciphers, no CryptoKit, CommonCrypto encryption, `javax.crypto` or SQLCipher; the databases are plain SQLite.

That supports **NO**. If you agree, add to `Info.plist`:
`<key>ITSAppUsesNonExemptEncryption</key><false/>` (an app change, in a PR; `verify` then reports it). Until then,
answer "None of the algorithms mentioned above" in App Store Connect for each build.

## 6. Check

```sh
scripts/app/release/preflight
```
