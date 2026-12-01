#!/usr/bin/env bash
# CI only (.github/workflows/app.yml, docs/app/ENVIRONMENT.md "SQLite in CI"). Never run by a local or release build.
#
# The sqlite3 package's build hook downloads a prebuilt SQLite from the package's GitHub release while `flutter build`
# or `flutter test` runs, with one attempt and no retry. In CI that download sometimes fails ("618 jwt:expired" from
# GitHub's release-asset redirect), which fails the whole build. This script takes the download out of the build:
#
#   1. fetches the prebuilt libraries this runner's builds need (with retries) into DIR, unless DIR (restored by
#      actions/cache) already holds them, and checks each one against the sha256 the package itself pins
#      (lib/src/hook/asset_hashes.dart in the pub cache), so the bytes are exactly the ones the hook would download;
#   2. serves DIR on 127.0.0.1 and points the hook at it with the package's documented `url_pattern` user-define,
#      added to the working copy's pubspec.yaml (the committed pubspec is unchanged; the hook checks the hash again).
#
# Usage: tool/ci_sqlite_prebuilt.sh DIR PATTERN    (run in mobile/, after `flutter pub get`)
#   PATTERN: extended regex on the platform part of the asset name, e.g. 'android|linux' or 'ios|ios_sim|macos'.
set -euo pipefail

dir=$1
pattern=$2
port=${SQLITE_PREBUILT_PORT:-8787}

version=$(awk '/^  sqlite3:$/ { found = 1 } found && /^    version:/ { gsub(/"/, "", $2); print $2; exit }' pubspec.lock)
if [ -z "$version" ]; then
  echo "::error::sqlite3 not found in mobile/pubspec.lock"
  exit 1
fi
hashes="${PUB_CACHE:-$HOME/.pub-cache}/hosted/pub.dev/sqlite3-$version/lib/src/hook/asset_hashes.dart"
if [ ! -f "$hashes" ]; then
  echo "::error::$hashes not found (run flutter pub get first)"
  exit 1
fi
tag=$(sed -n "s/^const String? releaseTag = '\(.*\)';$/\1/p" "$hashes")
if [ -z "$tag" ]; then
  echo "::error::no releaseTag in $hashes"
  exit 1
fi

sha256() {
  if command -v sha256sum > /dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi
}

# 'libsqlite3.arm64.android.so': 'e684...',
assets=$(sed -n "s/^  '\(libsqlite3\.[a-z0-9_]*\.\([a-z_]*\)\.[a-z]*\)': '\([0-9a-f]\{64\}\)',$/\2 \1 \3/p" "$hashes" |
  awk -v re="^($pattern)\$" '$1 ~ re { print $2, $3 }')
if [ -z "$assets" ]; then
  echo "::error::no libsqlite3 asset in $hashes matches '$pattern'"
  exit 1
fi

mkdir -p "$dir"
echo "sqlite3 $version, release $tag"
while read -r name want; do
  file="$dir/$name"
  if [ -f "$file" ] && [ "$(sha256 "$file")" = "$want" ]; then
    echo "cached:  $name"
    continue
  fi
  url="https://github.com/simolus3/sqlite3.dart/releases/download/$tag/$name"
  # Each attempt asks github.com again, so it gets a fresh signed redirect. --retry-all-errors also retries GitHub's
  # non-standard 618 answer, which plain --retry does not.
  ok=false
  for attempt in 1 2 3; do
    if curl -fsSL --retry 4 --retry-all-errors --retry-delay 5 --connect-timeout 20 --max-time 120 \
      -o "$file.part" "$url"; then
      ok=true
      break
    fi
    echo "::warning::download of $name failed (attempt $attempt)"
    curl -sSI "$url" | sed -n '1p;/^location:/Ip' | cut -c1-160 || true
    sleep $((attempt * 10))
  done
  if [ "$ok" != true ]; then
    echo "::error::could not download $url"
    exit 1
  fi
  got=$(sha256 "$file.part")
  if [ "$got" != "$want" ]; then
    rm -f "$file.part"
    echo "::error::$name has sha256 $got, the sqlite3 package expects $want"
    exit 1
  fi
  mv "$file.part" "$file"
  echo "fetched: $name"
done <<< "$assets"

# Serve the folder for the rest of the job (the runner stops it when the job ends).
nohup python3 -m http.server "$port" --bind 127.0.0.1 --directory "$dir" > "$dir.server.log" 2>&1 &
first=$(printf '%s\n' "$assets" | head -1 | cut -d' ' -f1)
for _ in $(seq 1 30); do
  if curl -fs --max-time 5 -o /dev/null "http://127.0.0.1:$port/$first" 2> /dev/null; then break; fi
  sleep 1
done
curl -fsS --max-time 10 -o /dev/null "http://127.0.0.1:$port/$first" || { echo "::error::local server did not start"; cat "$dir.server.log"; exit 1; }

if grep -q '^hooks:' pubspec.yaml; then
  echo "::error::mobile/pubspec.yaml already has a hooks: section; merge the url_pattern user-define into it here"
  exit 1
fi
cat >> pubspec.yaml <<EOF

# Added by tool/ci_sqlite_prebuilt.sh in CI only: the hook takes SQLite from the local copy checked above.
hooks:
  user_defines:
    sqlite3:
      url_pattern: "http://127.0.0.1:$port/\$FILENAME"
EOF
echo "sqlite3 hook points at http://127.0.0.1:$port/ ($(printf '%s\n' "$assets" | wc -l | tr -d ' ') files)"
