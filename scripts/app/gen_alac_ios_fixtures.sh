#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
#
# Makes mobile/integration_test/assets/alac_ios/: ALAC files the iOS engine's open-time check (AlacCheck.swift) must
# accept, played by mobile/integration_test/engine_prepare_ios_test.dart. Tones only (channel c at 440 * 1.25^c Hz,
# 0.4 of full scale), 12,000 frames at 48 kHz (three packets, fewer than the check's eight):
#   alac32_48k_st.m4a   32-bit stereo
#   alac24_48k_51.m4a   24-bit 5.1 (MPEG 5.1 A layout)
# Needs macOS (afconvert) and python3. Android's ALAC decoder takes 1 or 2 channels at 16, 20 or 24 bits only, so
# these are not in the shared fixture set (integration_test/assets/audio).
set -euo pipefail
out="$(cd "$(dirname "$0")/../.." && pwd)/mobile/integration_test/assets/alac_ios"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
wav() { # wav OUT BITS CHANNELS
  python3 -I - "$1" 48000 "$2" "$3" 12000 <<'PY'
import math, sys
out, rate, bits, ch, n = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4]), int(sys.argv[5])
full, w = 2 ** (bits - 1) - 1, bits // 8
data = bytearray()
for i in range(n):
    for c in range(ch):
        data += round(0.4 * full * math.sin(2 * math.pi * 440 * (1.25 ** c) * i / rate)).to_bytes(w, "little", signed=True)
hdr = (b"RIFF" + (36 + len(data)).to_bytes(4, "little") + b"WAVEfmt " + (16).to_bytes(4, "little")
       + (1).to_bytes(2, "little") + ch.to_bytes(2, "little") + rate.to_bytes(4, "little")
       + (rate * ch * w).to_bytes(4, "little") + (ch * w).to_bytes(2, "little")
       + bits.to_bytes(2, "little") + b"data" + len(data).to_bytes(4, "little"))
open(out, "wb").write(hdr + data)
PY
}
mkdir -p "$out"
wav "$tmp/s32.wav" 32 2
wav "$tmp/s51.wav" 24 6
afconvert "$tmp/s32.wav" "$out/alac32_48k_st.m4a" -f m4af -d alac
afconvert "$tmp/s51.wav" "$out/alac24_48k_51.m4a" -f m4af -d alac -l MPEG_5_1_A
