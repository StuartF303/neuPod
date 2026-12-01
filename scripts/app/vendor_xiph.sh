#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
#
# Re-creates the Xiph decoder sources vendored into the iOS audio engine
# (mobile/packages/neupod_audio/ios/neupod_audio/Sources/Xiph*), decision
# docs/app/decisions/0015-ios-ogg-opus.md. Downloads the pinned release
# tarballs from downloads.xiph.org, checks their SHA-256, and copies only the
# library sources the build uses (no tests, docs, build systems, x86/ARM/MIPS
# assembly or intrinsics, Opus's DNN models, opusfile's HTTP code). The files
# are copied unchanged; the only files we write are the module maps and
# libogg's config_types.h (configure's output for Apple platforms).
#
#   bash scripts/app/vendor_xiph.sh            # rewrite the vendored trees
#   bash scripts/app/vendor_xiph.sh --check    # rebuild in a temp dir and diff
set -euo pipefail

repo=$(cd "$(dirname "$0")/../.." && pwd)
dest_root="$repo/mobile/packages/neupod_audio/ios/neupod_audio/Sources"
check=false
[ "${1:-}" = "--check" ] && check=true

# name version url sha256
releases=(
  "libogg 1.3.6 https://downloads.xiph.org/releases/ogg/libogg-1.3.6.tar.xz 5c8253428e181840cd20d41f3ca16557a9cc04bad4a3d04cce84808677fa1061"
  "libvorbis 1.3.7 https://downloads.xiph.org/releases/vorbis/libvorbis-1.3.7.tar.xz b33cc4934322bcbf6efcbacf49e3ca01aadbea4114ec9589d1b1e9d20f72954b"
  "opus 1.6.1 https://downloads.xiph.org/releases/opus/opus-1.6.1.tar.gz 6ffcb593207be92584df15b32466ed64bbec99109f007c82205f0194572411a1"
  "opusfile 0.12 https://downloads.xiph.org/releases/opus/opusfile-0.12.tar.gz 118d8601c12dd6a44f52423e68ca9083cc9f2bfe72da7a8c1acb22a80ae3550b"
)

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/dl" "$work/src"
for r in "${releases[@]}"; do
  read -r name version url sha <<<"$r"
  file="$work/dl/$(basename "$url")"
  curl -sSfL "$url" -o "$file"
  echo "$sha  $file" | shasum -a 256 -c - >/dev/null || { echo "checksum mismatch: $url" >&2; exit 1; }
  tar -xf "$file" -C "$work/src"
done

out="$work/out"
ogg="$work/src/libogg-1.3.6"
vorbis="$work/src/libvorbis-1.3.7"
opus="$work/src/opus-1.6.1"
opusfile="$work/src/opusfile-0.12"

# Copies "$1/<path>" to "$2/<path>" for each further argument.
copy() {
  local from=$1 to=$2
  shift 2
  for p in "$@"; do
    mkdir -p "$(dirname "$to/$p")"
    cp "$from/$p" "$to/$p"
  done
}

# Prints the files listed under variable $2 in automake fragment $1.
mk_list() {
  awk -v var="$2" '
    $1 == var && $2 == "=" { on = 1; next }
    on { gsub(/\\/, ""); if (NF == 0) exit; for (i = 1; i <= NF; i++) print $i }
  ' "$1"
}

# --- libogg
d="$out/XiphOgg"
copy "$ogg" "$d" COPYING src/bitwise.c src/framing.c src/crctable.h include/ogg/ogg.h include/ogg/os_types.h
cat >"$d/include/ogg/config_types.h" <<'EOF'
#ifndef __CONFIG_TYPES_H__
#define __CONFIG_TYPES_H__

/* config_types.h.in as configure fills it in on Apple platforms (vendored by
   scripts/app/vendor_xiph.sh). */
#define INCLUDE_INTTYPES_H 1
#define INCLUDE_STDINT_H 1
#define INCLUDE_SYS_TYPES_H 1

#if INCLUDE_INTTYPES_H
#  include <inttypes.h>
#endif
#if INCLUDE_STDINT_H
#  include <stdint.h>
#endif
#if INCLUDE_SYS_TYPES_H
#  include <sys/types.h>
#endif

typedef int16_t ogg_int16_t;
typedef uint16_t ogg_uint16_t;
typedef int32_t ogg_int32_t;
typedef uint32_t ogg_uint32_t;
typedef int64_t ogg_int64_t;
typedef uint64_t ogg_uint64_t;

#endif
EOF
cat >"$d/include/module.modulemap" <<'EOF'
module XiphOgg {
  header "ogg/ogg.h"
  export *
}
EOF

# --- libvorbis (libvorbis and libvorbisfile; not the encoder, libvorbisenc)
d="$out/XiphVorbis"
copy "$vorbis" "$d" COPYING include/vorbis/codec.h include/vorbis/vorbisfile.h
for f in mdct.c smallft.c block.c envelope.c window.c lsp.c lpc.c analysis.c synthesis.c psy.c info.c floor1.c \
  floor0.c res0.c mapping0.c registry.c codebook.c sharedbook.c lookup.c bitrate.c vorbisfile.c; do
  copy "$vorbis" "$d" "lib/$f"
done
(cd "$vorbis" && find lib -maxdepth 1 -name '*.h') | while read -r h; do copy "$vorbis" "$d" "$h"; done
cat >"$d/include/module.modulemap" <<'EOF'
module XiphVorbis {
  header "vorbis/codec.h"
  header "vorbis/vorbisfile.h"
  export *
}
EOF

# --- libopus (the portable C sources of the float build)
d="$out/XiphOpus"
copy "$opus" "$d" COPYING include/opus.h include/opus_defines.h include/opus_types.h include/opus_multistream.h \
  include/opus_projection.h include/opus_custom.h
{
  mk_list "$opus/celt_sources.mk" CELT_SOURCES
  mk_list "$opus/silk_sources.mk" SILK_SOURCES
  mk_list "$opus/silk_sources.mk" SILK_SOURCES_FLOAT
  mk_list "$opus/opus_sources.mk" OPUS_SOURCES
  mk_list "$opus/opus_sources.mk" OPUS_SOURCES_FLOAT
} | while read -r f; do copy "$opus" "$d" "$f"; done
(cd "$opus" && find celt silk src -maxdepth 2 -name '*.h' -not -path '*/arm/*' -not -path '*/x86/*' \
  -not -path '*/mips/*' -not -path '*/tests/*' -not -path 'silk/fixed/*') | while read -r h; do copy "$opus" "$d" "$h"; done
cat >"$d/include/module.modulemap" <<'EOF'
module XiphOpus {
  header "opus.h"
  header "opus_multistream.h"
  export *
}
EOF

# --- opusfile (local files only: no http.c, no wincerts.c)
d="$out/XiphOpusfile"
copy "$opusfile" "$d" COPYING include/opusfile.h src/info.c src/internal.c src/internal.h src/opusfile.c src/stream.c
cat >"$d/include/module.modulemap" <<'EOF'
module XiphOpusfile {
  header "opusfile.h"
  export *
}
EOF

if $check; then
  status=0
  for t in XiphOgg XiphVorbis XiphOpus XiphOpusfile; do
    diff -r "$out/$t" "$dest_root/$t" || status=1
  done
  [ $status -eq 0 ] && echo "vendored Xiph sources match the pinned releases"
  exit $status
fi
for t in XiphOgg XiphVorbis XiphOpus XiphOpusfile; do
  rm -rf "${dest_root:?}/$t"
  cp -R "$out/$t" "$dest_root/$t"
done
echo "vendored into $dest_root"
