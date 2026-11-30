# Apple Lossless (ALAC) decoder core (vendored)

Copied unchanged from the firmware's vendored copy, `app/third_party/alac/` at commit
`e959e69a695f6265fcbc9f918a6aa7fd492b77b1` (its last change), which is Apple's decoder from
https://github.com/macosforge/alac at commit `c38887c5c5e64a4b31108733bd79ca9b2496d987` (the repository's last commit;
it has no tagged releases), with neuPod's documented modifications. `app/third_party/alac/README.md` lists them: the C
port of `ALACDecoder.cpp` (`alac_dec.c/.h`), the byte-order fix in `EndianPortable.c`, the unaligned cookie copy, the
rejected oversized partial frame, and the `NEUPOD_RAM_FUNC()` wrappers.

`ram_func.h` is the firmware's `app/include/ram_func.h` (MPL-2.0, ours). `NEUPOD_RP2350` is never defined in the app's
build, so `NEUPOD_RAM_FUNC(name)` is just `name`.

Licence: Apache License 2.0, Copyright (c) 2011 Apple Inc. (`LICENSE`). Upstream has no NOTICE file. Every file keeps
Apple's licence header. Upstream's `APPLE_LICENSE.txt` (APSL 2.0) covers none of these files and is not copied.

Keep this folder identical to the firmware's copy: a fix there is copied here
(`diff -r app/third_party/alac mobile/packages/neupod_audio/android/src/main/cpp/alac` lists only `README.md`,
`APPLE_LICENSE.txt` and `ram_func.h`). The JNI wrapper is `../alac_jni.c`; decision
[0016](../../../../../../../../docs/app/decisions/0016-android-alac-flac.md) records the choice.
