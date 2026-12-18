# SPDX-License-Identifier: MPL-2.0
# shellcheck shell=bash
# Shared by the release commands in scripts/app/release (sourced, not run). Bash 3.2 compatible (macOS).
#
# Secrets and personal files never enter the repository. They live in NEUPOD_SIGNING_DIR (default
# ~/.neupod-signing, mode 700, files 600). Built files and their records live in NEUPOD_RELEASE_OUT (default
# ~/neupod-release), one folder per build: <version>+<build number>/. Nothing here prints a secret's value.

set -euo pipefail

REL_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd "$REL_DIR/../../.." && pwd)
MOBILE="$REPO/mobile"
APP_ID="net.stuartfraser.neupod"
SIGNING_DIR="${NEUPOD_SIGNING_DIR:-$HOME/.neupod-signing}"
RELEASE_OUT="${NEUPOD_RELEASE_OUT:-$HOME/neupod-release}"
BUILDLOCK="${NEUPOD_BUILDLOCK:-$HOME/bin/neupod-buildlock}"
# Play's largest versionCode (developer.android.com/studio/publish/versioning).
PLAY_MAX_VERSION_CODE=2100000000

# Homebrew's OpenSSL has no certificate file of its own; Ruby then fails with "unable to get local issuer
# certificate". Point it at Homebrew's CA bundle. Certificate checks stay on.
if [ -z "${SSL_CERT_FILE:-}" ] && [ -f /opt/homebrew/etc/ca-certificates/cert.pem ]; then
  export SSL_CERT_FILE=/opt/homebrew/etc/ca-certificates/cert.pem
fi
export BUNDLE_GEMFILE="$REL_DIR/Gemfile"
# The store scripts need Ruby 3.1+; macOS's own /usr/bin/ruby is 2.6. Prefer Homebrew's when the first is older.
if ! ruby -e 'exit(Gem::Version.new(RUBY_VERSION) >= Gem::Version.new("3.1") ? 0 : 1)' 2>/dev/null; then
  for d in /opt/homebrew/opt/ruby/bin /usr/local/opt/ruby/bin; do
    [ -x "$d/ruby" ] && { PATH="$d:$PATH"; export PATH; break; }
  done
fi

if [ -t 1 ]; then RED=$'\e[31m'; GRN=$'\e[32m'; YEL=$'\e[33m'; BLD=$'\e[1m'; RST=$'\e[0m'
else RED=; GRN=; YEL=; BLD=; RST=; fi
FAILS=0
WARNS=0
ok()   { printf '%s  ok  %s %s\n' "$GRN" "$RST" "$*"; }
warn() { printf '%s WARN %s %s\n' "$YEL" "$RST" "$*"; WARNS=$((WARNS + 1)); }
bad()  { printf '%s FAIL %s %s\n' "$RED" "$RST" "$*"; FAILS=$((FAILS + 1)); }
info() { printf '      %s\n' "$*"; }
die()  { printf '%serror:%s %s\n' "$RED" "$RST" "$*" >&2; exit 1; }
head1() { printf '\n%s%s%s\n' "$BLD" "$*" "$RST"; }

# Agents prepare and check; the owner uploads and invites (docs/app/RELEASE.md, "Who does what").
# Claude Code sets CLAUDECODE=1 in the shells it runs.
refuse_agent() {
  if [ -n "${CLAUDECODE:-}" ] || [ -n "${NEUPOD_AGENT:-}" ]; then
    die "$1 is the owner's job: run it yourself in Terminal. Agents never upload to a store or invite testers."
  fi
}

# The owner's typed confirmation, read from the terminal itself: a pipe or a script can't answer it.
# confirm <prompt> <expected>
confirm() {
  [ -t 0 ] && [ -t 1 ] || die "needs a person at a terminal to confirm (stdin and stdout must be a terminal)"
  local answer
  { exec 3</dev/tty; } 2>/dev/null || die "no terminal to confirm on"
  printf '%s' "$1" > /dev/tty
  IFS= read -r answer <&3 || true
  exec 3<&-
  [ "$answer" = "$2" ] || die "not confirmed; nothing done"
}

# release.env: KEY=VALUE lines, # comments, ~ expanded. Parsed, never sourced, and never echoed.
RELEASE_ENV="$SIGNING_DIR/release.env"
load_release_env() {
  [ -f "$RELEASE_ENV" ] || return 0
  local line key val
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|\#*) continue ;; esac
    key=${line%%=*}
    val=${line#*=}
    case "$key" in *[!A-Z0-9_]*|'') continue ;; esac
    val=${val%\"}; val=${val#\"}; val=${val%\'}; val=${val#\'}
    # shellcheck disable=SC2088 # a literal ~/ prefix, expanded by hand
    case "$val" in "~/"*) val="$HOME/${val#\~/}" ;; esac
    export "$key=$val"
  done < "$RELEASE_ENV"
}
load_release_env
ASC_API_KEY_JSON="${ASC_API_KEY_JSON:-$SIGNING_DIR/apple/asc-api-key.json}"
PLAY_JSON_KEY="${PLAY_JSON_KEY:-$SIGNING_DIR/google/play-service-account.json}"
ANDROID_KEY_PROPERTIES="${ANDROID_KEY_PROPERTIES:-$SIGNING_DIR/android/key.properties}"
TESTERS_CSV="${TESTERS_CSV:-$SIGNING_DIR/testers.csv}"
export ASC_API_KEY_JSON PLAY_JSON_KEY ANDROID_KEY_PROPERTIES TESTERS_CSV SIGNING_DIR APP_ID

# The version name, from mobile/pubspec.yaml ("version: 1.0.0+1" gives 1.0.0; the +1 is not used).
version_name() {
  local v
  v=$(awk '/^version:/ { print $2; exit }' "$MOBILE/pubspec.yaml")
  v=${v%%+*}
  case "$v" in ''|*[!0-9.]*) die "cannot read a version name from mobile/pubspec.yaml" ;; esac
  printf '%s\n' "$v"
}

# One build number for both platforms: the epoch seconds at build time. It always rises, and stays under Play's
# 2,100,000,000 until 2036.
new_build_number() {
  local n
  n=$(date +%s)
  [ "$n" -lt "$PLAY_MAX_VERSION_CODE" ] || die "epoch seconds passed Play's versionCode limit: change the scheme"
  printf '%s\n' "$n"
}

check_build_number() {
  case "$1" in ''|*[!0-9]*) die "build number must be a whole number: $1" ;; esac
  [ "$1" -gt 0 ] && [ "$1" -lt "$PLAY_MAX_VERSION_CODE" ] || die "build number out of range (1..$PLAY_MAX_VERSION_CODE): $1"
}

# The local record of uploads (outside the repo): platform,version,build,date,result. A build number is never
# reused or lowered once uploaded, so build and upload refuse one at or below the highest recorded.
LEDGER="$SIGNING_DIR/uploads.csv"
highest_uploaded() {
  [ -f "$LEDGER" ] || { echo 0; return; }
  awk -F, -v p="$1" '$1 == p && $3 + 0 > m { m = $3 + 0 } END { print m + 0 }' "$LEDGER"
}

build_dir() { printf '%s/%s+%s\n' "$RELEASE_OUT" "$1" "$2"; }

# The newest build folder, or the one named by --build.
latest_build_dir() {
  local d
  d=$(ls -1d "$RELEASE_OUT"/*+* 2>/dev/null | awk -F+ '{ print $NF "\t" $0 }' | sort -n | tail -1 | cut -f2- || true)
  [ -n "$d" ] || die "no build in $RELEASE_OUT: run scripts/app/release/build first"
  printf '%s\n' "$d"
}
find_build_dir() {
  if [ -n "${1:-}" ]; then
    local d
    d=$(ls -1d "$RELEASE_OUT"/*+"$1" 2>/dev/null | head -1 || true)
    [ -n "$d" ] || die "no build $1 in $RELEASE_OUT"
    printf '%s\n' "$d"
  else
    latest_build_dir
  fi
}

# build-info: KEY=VALUE written by build, read by verify and upload.
info_get() { awk -F= -v k="$2" '$1 == k { sub(/^[^=]*=/, ""); print; exit }' "$1/build-info"; }

sha256() { shasum -a 256 "$1" | awk '{ print $1 }'; }

# a.b@example.com -> a***@e***.com. Full addresses are never logged.
mask_email() {
  printf '%s\n' "$1" | awk -F@ '{
    u = substr($1, 1, 1) "***"; d = $2; n = split(d, p, ".");
    printf "%s@%s***.%s\n", u, substr(d, 1, 1), (n > 1 ? p[n] : "?") }'
}

with_lock() {
  if [ -x "$BUILDLOCK" ]; then "$BUILDLOCK" "$@"; else warn "no $BUILDLOCK: running without the build lock"; "$@"; fi
}

# Test audio (integration_test/assets, about 1 MB) is for debug builds and the integration tests only. A release
# build leaves it out: these take its asset lines out of pubspec.yaml for the build and put the file back.
TEST_ASSET_LINE='^    - integration_test/assets/'
strip_test_assets() { # [pubspec]
  local p=${1:-$MOBILE/pubspec.yaml}
  [ ! -f "$p.release-backup" ] || die "$p.release-backup exists: an earlier build was interrupted. Check it, then: mv $p.release-backup $p"
  grep -q "$TEST_ASSET_LINE" "$p" || die "no integration_test/assets lines in $p to leave out (moved? update TEST_ASSET_LINE)"
  cp -p "$p" "$p.release-backup"
  grep -v "$TEST_ASSET_LINE" "$p.release-backup" > "$p"
}
restore_test_assets() { # [pubspec]
  local p=${1:-$MOBILE/pubspec.yaml}
  [ -f "$p.release-backup" ] && mv -f "$p.release-backup" "$p"
  return 0
}

ruby_stores() { ruby -I"$REL_DIR/lib" "$REL_DIR/lib/stores.rb" "$@"; }
