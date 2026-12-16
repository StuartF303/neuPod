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

# NEUPOD_EMULATOR_PHONE_HEAP=1 (the CI job sets it): give the emulator a phone's Java heap before any test. The API 29
# emulator image sets dalvik.vm.heapsize only in its `on boot` rules (init.ranchu.rc), which init runs about 0.3 s after
# it has started the zygote (CI boot log: zygote started at 6.416 s, `on boot` from 6.457 s, the ranchu rules after
# `class_start hal` at 6.740 s), and the image sets no dalvik.vm.heapgrowthlimit. The zygote reads both as it starts,
# finds neither, and every app it forks gets the runtime's built-in -Xmx16m: Runtime.maxMemory() is 16 MiB although
# getprop says 512m afterwards (run 49846481312). A phone sets both in its build properties, before init starts any
# service: a Pixel's growth limit is 256 MiB (AOSP phone-xhdpi-6144-dalvik-heap.mk: 256m, heapsize 512m). So set a
# phone's values and restart the framework, which starts a zygote that reads them. Needs adb root (emulator images).
phone_heap() {
  echo "::group::emulator heap: a phone's (growth limit 256m, max 512m), then restart the framework"
  adb root
  adb wait-for-device
  local before now deadline
  before=$(dadb shell pidof system_server | tr -d '\r')
  dadb shell setprop dalvik.vm.heapgrowthlimit 256m
  dadb shell setprop dalvik.vm.heapsize 512m
  dadb shell setprop sys.boot_completed 0
  dadb shell stop
  dadb shell start
  deadline=$((SECONDS + 240))
  while true; do
    now=$(dadb shell pidof system_server 2>/dev/null | tr -d '\r' || true)
    if [ -n "$now" ] && [ "$now" != "$before" ] \
      && [ "$(dadb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ]; then
      break
    fi
    if [ "$SECONDS" -ge "$deadline" ]; then
      echo "::error::the framework did not come back within 240 s of the heap restart"
      exit 1
    fi
    sleep 2
  done
  adb unroot || true
  adb wait-for-device
  # As after a boot (android-emulator-runner): the settings it changed persist, the lock screen does not.
  dadb shell input keyevent 82 || true
  echo "system_server $before -> $now; heap properties: growth limit" \
    "$(dadb shell getprop dalvik.vm.heapgrowthlimit | tr -d '\r'), max $(dadb shell getprop dalvik.vm.heapsize | tr -d '\r')"
  echo "::endgroup::"
}
if [ "${NEUPOD_EMULATOR_PHONE_HEAP:-}" = 1 ]; then
  phone_heap
fi

# The app's own Java heap for a file, from its NeupodHeap lines (MainActivityTest.startHeapLog): the limit
# (Runtime.maxMemory(), what an OutOfMemoryError is measured against) and the highest use logged. With
# NEUPOD_EMULATOR_PHONE_HEAP=1 a limit under a phone's 256 MiB fails the run: the heap restart did not take.
heap_check() {
  local lines max peak pid
  # The last process's lines only (logcat -c does not always clear the previous file's).
  lines=$(dadb logcat -d -v process -s NeupodHeap:V | grep 'NeupodHeap' || true)
  pid=$(printf '%s\n' "$lines" | grep 'maxMemory' | tail -1 | sed -n 's/^[A-Z]( *\([0-9]*\)).*/\1/p')
  [ -n "$pid" ] && lines=$(printf '%s\n' "$lines" | grep "^[A-Z]( *$pid)" || true)
  max=$(printf '%s\n' "$lines" | sed -n 's/.*maxMemory .*(\([0-9]*\) bytes).*/\1/p' | tail -1)
  peak=$(printf '%s\n' "$lines" | sed -n 's/.*peak used \([0-9.]* MiB\).*/\1/p' | tail -1)
  if [ -z "$max" ]; then
    echo "  java heap: no NeupodHeap line from the app"
    if [ "${NEUPOD_EMULATOR_PHONE_HEAP:-}" = 1 ]; then
      echo "::error::$1: the app logged no heap limit"
      exit 1
    fi
    return 0
  fi
  echo "  java heap: limit $((max / 1048576)) MiB (Runtime.maxMemory), peak used ${peak:-under 1 MiB}"
  if [ "${NEUPOD_EMULATOR_PHONE_HEAP:-}" = 1 ] && [ "$max" -lt $((256 * 1048576)) ]; then
    echo "::error::$1: the app's Java heap limit is $((max / 1048576)) MiB, under a phone's 256 MiB"
    exit 1
  fi
}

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
  poller=
  if [ "$file" = integration_test/output_rate_test.dart ]; then
    # TEMP DIAGNOSTIC: heap dumps, pulled while the app is installed (Gradle uninstalls it after).
    extra=(-Pandroid.testInstrumentationRunnerArguments.neupodHeapDump=true)
    mkdir -p build/heapdumps
    ( while true; do for f in $(dadb shell ls /sdcard/Android/data/net.stuartfraser.neupod/files/ 2>/dev/null | tr -d '\r'); do dadb pull "/sdcard/Android/data/net.stuartfraser.neupod/files/$f" "build/heapdumps/$f" || true; done; sleep 2; done ) &
    poller=$!
  fi
  status=0
  (cd android && timeout --kill-after=30s "$per_file_timeout" \
    ./gradlew app:connectedDebugAndroidTest -Ptarget="$PWD/../$file" ${extra[@]+"${extra[@]}"}) || status=$?
  if [ -n "$poller" ]; then kill "$poller" 2>/dev/null || true; ls -la build/heapdumps || true; fi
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
  heap_check "$file"
done
echo "OK: ${#files[@]} integration test files passed"
