# Troubleshooting

Problems seen on this Mac (the Mac and TestFlight ones first met releasing another project; not yet on neuPod).

## Ruby: "unable to get local issuer certificate"

Homebrew's OpenSSL 4 ships no certificate file, so Ruby (fastlane, `lib/stores.rb`) can't check TLS certificates.
Use Homebrew's CA bundle:

```sh
export SSL_CERT_FILE=/opt/homebrew/etc/ca-certificates/cert.pem
```

`_lib.sh` sets it when it isn't set. **Never turn certificate checks off** (no `OpenSSL::SSL::VERIFY_NONE`, no
`--insecure`).

## Ruby hangs reaching Apple while curl works

Little Snitch is blocking Ruby (curl has its own rule). `preflight` shows it: "curl reaches ..." ok and "Ruby
cannot reach every host". Add allow rules for the `ruby` binary (Homebrew's, `/opt/homebrew/opt/ruby/bin/ruby`) to
`*.apple.com`, `*.googleapis.com`, `oauth2.googleapis.com` and `rubygems.org`, then run `preflight` again.

## fastlane says the TestFlight upload failed, but it didn't

fastlane 2.236.1 reported a successful upload as failed (fixed in 2.240.0; the Gemfile pins 2.243.0 or later).
Whatever the exit code: if the log has `UPLOAD SUCCEEDED`, **don't upload again**. Wait, then `status`; Apple can
take 5 minutes or more to list the build. `upload` keeps the log in `~/.neupod-signing/logs/` and records the build
number as used either way.

## Play: "does not allow any existing users to upgrade"

The release's versionCode is lower than (or equal to) one already uploaded. Build again: the epoch-seconds number
is always higher. Never edit a number down.

## Play: "Only releases with status draft may be created on draft app"

The app isn't fully set up in Play Console yet (declarations, store listing). Use `upload android --draft`, then
roll the release out in Play Console, or finish the set-up (`setup.md` section 3).

## iOS build fails to sign over SSH

The login keychain is locked in an SSH session, so codesign can't reach the certificate. Run `build ios` in
Terminal on the Mac itself. Agents over SSH use `build ios --no-codesign` for a check build.

## No IPA after `flutter build ipa`

Flutter's export may not pass `-allowProvisioningUpdates`; `build` then exports again with `xcodebuild
-exportArchive -allowProvisioningUpdates`. If that fails too: open Xcode once, sign in to the Apple ID under
Settings > Accounts, and let it create the Apple Distribution certificate.

## TestFlight build stuck in `MISSING_EXPORT_COMPLIANCE`

`Info.plist` sets `ITSAppUsesNonExemptEncryption` to NO, so this should not happen; if it does, check the
key is in the built IPA (`verify ios`) and answer the question in App Store Connect (`setup.md` section 5).

## Blank screen in the simulator

Check disk space (`df -h /`) and swap (`sysctl vm.swapusage`) before blaming the app: this 8 GB Mac runs out of
both when several simulators, emulators or builds run at once. One heavy build at a time; delete `mobile/build`,
`mobile/.dart_tool` and stray `.xcresult` folders.

## `pubspec.yaml.release-backup` exists

A release build was interrupted after it took the test-audio lines out of `mobile/pubspec.yaml`. Check the backup,
then put it back: `mv mobile/pubspec.yaml.release-backup mobile/pubspec.yaml`. `build` refuses to start until then.

## `verify` fails on a permission

A dependency added one to the merged manifest. If it is needed and has nothing to do with the network, add it to
`scripts/app/release/expected/android-permissions.txt` with a comment saying why, in a PR. INTERNET,
ACCESS_NETWORK_STATE and ACCESS_WIFI_STATE are never allowed.
