#!/bin/sh
# SPDX-License-Identifier: MPL-2.0
# Regenerates mobile/test/fixtures/queue/firmware_vectors.json from the firmware's own play queue (app/runtime/play_queue.c,
# included read-only by scripts/app/queue_vectors.c, which also copies the queue decisions of app/runtime/player.c).
# The app's test test/domain/playback/play_queue_vectors_test.dart replays them.
# Usage: sh scripts/app/gen-queue-vectors.sh [output.json]   (needs cc). CI can write to a temporary file and diff it.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cc -std=c11 -O1 -Wall \
    -I"$root/app/include" -I"$root/app/runtime" \
    -o "$tmp/gen" "$here/queue_vectors.c"
out=${1:-"$root/mobile/test/fixtures/queue/firmware_vectors.json"}
mkdir -p "$(dirname "$out")"
"$tmp/gen" > "$out"
echo "wrote $out"
