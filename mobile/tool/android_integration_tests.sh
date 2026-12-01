#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# Runs each mobile/integration_test/*_test.dart on the one connected Android device or emulator as an instrumentation
# test (android/app/src/androidTest, the integration_test package's "Android Device Testing" route): the app is built
# with that file as its Dart entry point and the Dart tests report through instrumentation, not through the Dart VM
# service that `flutter test` finds by reading logcat. Needs android/local.properties (any `flutter build apk` writes
# it). Stops at the first failing or hanging file and exits non-zero.
#
# folder_access_test.dart is the exception. Every test in it is skipped unless the app is built with
# --dart-define=NEUPOD_FOLDER_IT=true (on Android its one undriven test is iOS-only), because it needs the system folder
# picker driven from outside and a second launch of the same install to show the grant survived a restart. An
# instrumentation run cannot do either (and reports no test at all for it), so it runs through its driver,
# scripts/app/verify-folder-access-android.sh, on the same device: shared-storage fixtures pushed with adb, the picker
# driven with uiautomator, two launches. Set FOLDER_IT_APK to an APK built for it to skip that build.
#
# media_store_test.dart runs with the instrumentation argument neupodSeedMediaStore=true: the instrumentation rule
# (android/app/src/androidTest, MainActivityTest.java) then grants the app the shared collection's read permission and
# puts a WAV in MediaStore before the app starts.
#
# Platform-only files: a file with `_ios_` in its name (playback_ios_engine_test.dart) holds checks of one engine and
# runs only in the ios job's loop (.github/workflows/app.yml); it is left out here. One with `_android_` runs only here.
# Every file that does run must report at least one test (the "ran no tests" check below).
#
#   bash tool/android_integration_tests.sh    (from mobile/; PER_FILE_TIMEOUT=8m by default)
set -euo pipefail
cd "$(dirname "$0")/.."

shopt -s nullglob
files=()
for f in integration_test/*_test.dart; do
  case "$(basename "$f")" in
    *_ios_*) echo "skipping $f: iOS only (runs in the ios job)" ;;
    *) files+=("$f") ;;
  esac
done
if [ ${#files[@]} -eq 0 ]; then
  echo "::error::no integration tests in mobile/integration_test"
  exit 1
fi

# adb for diagnostics and housekeeping, bounded: with the device gone (emulator offline), adb waits for it forever.
dadb() { timeout 30 adb "$@"; }

# For a failed file: what the system did (warnings and errors from every buffer, including native crashes and
# ActivityManager/WindowManager events), the activity stack and the screen state.
system_log() {
  echo "::group::system log (warnings and errors, activity events)"
  dadb logcat -d -v time -b main -b system -b crash '*:W' | tail -300 || true
  dadb logcat -d -v time -b events | grep -E 'am_|wm_|screen_toggled|power_' | tail -150 || true
  dadb shell dumpsys window | grep -E 'mCurrentFocus|mFocusedApp|mShowingLockscreen|mScreenOnFully|mAwake' || true
  dadb shell dumpsys power | grep -E 'mWakefulness=|Display Power' || true
  dadb shell dumpsys activity activities | grep -E 'Hist #|mResumedActivity|state=' | head -40 || true
  echo "::endgroup::"
}

# The per-app Java heap the device gives (run 46734082322's OutOfMemoryError reported a 16 MiB growth limit), for the
# record: Media3's read-ahead lives there (PlaybackService.TARGET_BUFFER_BYTES).
echo "java heap: growth limit $(dadb shell getprop dalvik.vm.heapgrowthlimit | tr -d '\r'), max $(dadb shell getprop dalvik.vm.heapsize | tr -d '\r')" || true

per_file_timeout="${PER_FILE_TIMEOUT:-8m}"
for file in "${files[@]}"; do
  if [ "$file" = integration_test/folder_access_test.dart ]; then
    echo "::group::$file (driven: scripts/app/verify-folder-access-android.sh)"
    serial=$(dadb get-serialno | tr -d '\r')
    status=0
    NEUPOD_ANDROID_SERIAL="$serial" NEUPOD_FOLDER_IT_APK="${FOLDER_IT_APK:-}" \
      timeout --kill-after=30s "$per_file_timeout" bash ../scripts/app/verify-folder-access-android.sh || status=$?
    echo "::endgroup::"
    if [ "$status" -ne 0 ]; then
      if [ "$status" -eq 124 ]; then
        echo "::error::$file did not finish within $per_file_timeout"
      else
        echo "::error::$file failed (exit $status)"
      fi
      echo "::group::logcat (flutter, crashes)"
      dadb logcat -d -s flutter:V AndroidRuntime:E | tail -300 || true
      echo "::endgroup::"
      system_log
      exit 1
    fi
    echo "$file: picked, then persisted and removed after a restart"
    continue
  fi
  echo "::group::$file"
  dadb logcat -c || true
  rm -rf build/app/outputs/androidTest-results
  extra=()
  if [ "$file" = integration_test/media_store_test.dart ]; then
    extra=(-Pandroid.testInstrumentationRunnerArguments.neupodSeedMediaStore=true)
  fi
  status=0
  (cd android && timeout --kill-after=30s "$per_file_timeout" \
    ./gradlew app:connectedDebugAndroidTest -Ptarget="$PWD/../$file" ${extra[@]+"${extra[@]}"}) || status=$?
  echo "::endgroup::"
  if [ "$status" -ne 0 ]; then
    if [ "$status" -eq 124 ]; then
      echo "::error::$file did not finish within $per_file_timeout"
    else
      echo "::error::$file failed (exit $status)"
    fi
    echo "::group::instrumentation results"
    find build/app/outputs/androidTest-results -name '*.xml' -exec cat {} + 2>/dev/null || true
    echo "::endgroup::"
    echo "::group::logcat (flutter, test runner, crashes)"
    dadb logcat -d -s flutter:V TestRunner:V FlutterTestRunner:V AndroidRuntime:E | tail -300 || true
    echo "::endgroup::"
    system_log
    exit 1
  fi
  # Each Dart test is one JUnit test case. A run in which none ran (the Dart side never sent its results, or every
  # test was skipped) is a failure, not a pass. Skipped test cases are listed but not counted.
  names=$(find build/app/outputs/androidTest-results -name 'TEST-*.xml' -print0 2>/dev/null \
    | xargs -0 python3 -I -c '
import sys, xml.etree.ElementTree as ET
for path in sys.argv[1:]:
    for case in ET.parse(path).getroot().iter("testcase"):
        if case.find("skipped") is None:
            print(case.get("name"))
        else:
            print("skipped: " + case.get("name"), file=sys.stderr)
' || true)
  if [ -z "$names" ]; then
    echo "::error::$file ran no tests (none reported, or all skipped)"
    exit 1
  fi
  echo "$file: $(printf '%s\n' "$names" | wc -l | tr -d ' ') passed"
  printf '%s\n' "$names" | sed 's/^/  /'
done
echo "OK: ${#files[@]} integration test files passed"
