#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# Runs one shard of mobile/integration_test/*_test.dart on a booted iPhone simulator with `xcodebuild test` (ios/
# RunnerTests, the integration_test package's "iOS Device Testing" route): for each file, `flutter build ios
# --config-only <file>` makes that file the app's Dart entry point, xcodebuild builds Runner.app with it plus
# RunnerTests.xctest (debug, simulator, ad-hoc signed by Xcode, no team), then runs it. The Dart tests run inside the
# app and report to XCTest through the integration_test plugin: no Dart VM service, no log scrape. Needs a prior
# `flutter build ios --simulator --debug --no-codesign`. Stops at the first failing file and exits non-zero.
#
# Sharding: the files are sorted (C locale), files with `_android_` in their name are left out (they run only in
# tool/android_integration_tests.sh, docs/app/ENVIRONMENT.md "Platform-only integration tests"), and file i (from 0)
# goes to shard (i mod COUNT) + 1. Measured costs are close enough to even (1.4 to 3.0 min a file, plus about 3 min
# for the first file of a shard, which pays the first native build), so round-robin keeps shards within a few minutes
# of each other without a cost table to keep up to date.
#
# "Ran no tests" is a failure: a shard with no files, and a file in which no Dart test passed (none reported, or all
# skipped). XCTest sees one test per file (RunnerTests.testIntegrationTests); the Dart tests are counted from the
# flutter test reporter's lines in the app's output ("+P ~S -F: <name>"): a name whose next line raises P passed, ~S
# skipped, -F failed. (setUpAll) and (tearDownAll) are not counted.
#
#   UDID=<simulator> bash tool/ios_integration_tests.sh SHARD COUNT   (from mobile/; SHARD is 1..COUNT)
#   bash tool/ios_integration_tests.sh --list SHARD COUNT             (print the shard's files and exit)
set -euo pipefail
cd "$(dirname "$0")/.."

list_only=false
if [ "${1:-}" = --list ]; then
  list_only=true
  shift
fi
shard="${1:-1}"
count="${2:-1}"
case "$shard$count" in *[!0-9]*) echo "::error::usage: $0 [--list] SHARD COUNT" >&2; exit 2 ;; esac
# Base 10: in $(( )) a leading zero makes a number octal, so a count of "08" failed as "value too great for base".
shard=$((10#$shard))
count=$((10#$count))
if [ "$count" -lt 1 ] || [ "$shard" -lt 1 ] || [ "$shard" -gt "$count" ]; then
  echo "::error::shard $shard of $count is out of range" >&2
  exit 2
fi

shopt -s nullglob
all=()
while IFS= read -r f; do [ -n "$f" ] && all+=("$f"); done < <(printf '%s\n' integration_test/*_test.dart | LC_ALL=C sort)
eligible=()
for f in ${all[@]+"${all[@]}"}; do
  case "$(basename "$f")" in
    *_android_*) $list_only || echo "skipping $f: Android only (runs in android-integration)" ;;
    *) eligible+=("$f") ;;
  esac
done
files=()
for i in "${!eligible[@]}"; do
  if [ $((i % count + 1)) -eq "$shard" ]; then files+=("${eligible[$i]}"); fi
done

if $list_only; then
  printf '%s\n' ${files[@]+"${files[@]}"}
  exit 0
fi
if [ ${#files[@]} -eq 0 ]; then
  echo "::error::shard $shard/$count has no integration tests (${#eligible[@]} files in mobile/integration_test for $count shards)"
  exit 1
fi
: "${UDID:?set UDID to the booted simulator}"

echo "shard $shard/$count: ${#files[@]} of ${#eligible[@]} files: ${files[*]}"
summary="${GITHUB_STEP_SUMMARY:-/dev/null}"
{
  echo "### iOS integration tests, shard $shard/$count"
  echo
  echo "| file | result | passed | skipped | minutes |"
  echo "| --- | --- | ---: | ---: | ---: |"
} >> "$summary"

total=0
mkdir -p build/ios_integ
for file in "${files[@]}"; do
  name=$(basename "$file" .dart)
  start=$SECONDS
  echo "::group::$file"
  # A build that fails before any test runs still gets its row in the job summary, then stops the shard.
  build_status=0
  flutter build ios --config-only --simulator --debug --no-codesign "$file" || build_status=$?
  if [ "$build_status" -eq 0 ]; then
    (cd ios && xcodebuild build-for-testing \
      -workspace Runner.xcworkspace -scheme Runner -configuration Debug \
      -destination "id=$UDID" -derivedDataPath ../build/ios_integ \
      -quiet) || build_status=$?
  fi
  if [ "$build_status" -ne 0 ]; then
    echo "::endgroup::"
    minutes=$(awk -v s=$((SECONDS - start)) 'BEGIN { printf "%.1f", s / 60 }')
    echo "| $name | build failed (exit $build_status) | | | $minutes |" >> "$summary"
    echo "::error::$file: the build failed (exit $build_status) before any test ran"
    exit "$build_status"
  fi
  echo "Waiting for the simulator to finish booting"
  xcrun simctl bootstatus "$UDID" -b
  # No retry: a Dart test failure fails XCTest, which fails xcodebuild, which fails this script (after its summary
  # row); a hang is caught by XCTest's time allowance, then by the step timeout.
  test_status=0
  (cd ios && xcodebuild test-without-building \
    -workspace Runner.xcworkspace -scheme Runner -configuration Debug \
    -destination "id=$UDID" -derivedDataPath ../build/ios_integ \
    -parallel-testing-enabled NO \
    -test-timeouts-enabled YES -maximum-test-execution-time-allowance 300 \
    -resultBundlePath "../build/ios_integ/$name.xcresult") 2>&1 | tee "build/ios_integ/$name.log" || test_status=$?
  echo "::endgroup::"
  counts=$(python3 -I -c '
import re, sys
pat = re.compile(r"flutter: \d+:\d\d \+(\d+)(?: ~(\d+))?(?: -(\d+))?: (.*?)\s*$")
prev = None
passed, skipped = [], []
for line in open(sys.argv[1], encoding="utf-8", errors="replace"):
    m = pat.search(line)
    if not m:
        continue
    cur = (int(m.group(1)), int(m.group(2) or 0), int(m.group(3) or 0), m.group(4))
    if prev is not None and not prev[3].startswith("("):
        if cur[0] > prev[0]:
            passed.append(prev[3])
        elif cur[1] > prev[1]:
            skipped.append(prev[3])
    prev = cur
print(len(passed), len(skipped))
for n in passed:
    print("  " + n, file=sys.stderr)
for n in skipped:
    print("  skipped: " + n, file=sys.stderr)
' "build/ios_integ/$name.log")
  read -r passed skipped <<< "$counts"
  minutes=$(awk -v s=$((SECONDS - start)) 'BEGIN { printf "%.1f", s / 60 }')
  if [ "$test_status" -ne 0 ]; then
    echo "| $name | failed (exit $test_status) | $passed | $skipped | $minutes |" >> "$summary"
    echo "::error::$file failed (xcodebuild exit $test_status): $passed passed, $skipped skipped before the failure"
    exit "$test_status"
  fi
  if [ "$passed" -eq 0 ]; then
    echo "| $name | ran no tests | $passed | $skipped | $minutes |" >> "$summary"
    echo "::error::$file ran no tests (none reported, or all skipped)"
    exit 1
  fi
  echo "| $name | ok | $passed | $skipped | $minutes |" >> "$summary"
  echo "$file: $passed passed, $skipped skipped, $minutes min"
  total=$((total + passed))
done
echo "| **total** | | **$total** | | **$(awk -v s=$SECONDS 'BEGIN { printf "%.1f", s / 60 }')** |" >> "$summary"
echo "OK: shard $shard/$count: ${#files[@]} files, $total tests passed"
