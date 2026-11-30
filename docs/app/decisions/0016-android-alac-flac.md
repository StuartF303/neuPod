# 0016: ALAC and 24/192 FLAC on Android

Status: Accepted (2026-11-30) · Owner: Audio engineer · Builds on [0001](0001-audio-engine.md) and
[0014](0014-playback-contract.md)

## Context

- The spec's formats include ALAC and FLAC up to 24/192 on both platforms (README, Formats). Playback is not processed:
  no resampling, no change of depth (constitution V; README, Playback). Gapless between consecutive tracks.
- ALAC is not in Android's supported-formats table. Decision 0001 settled the route (lead decision 2026-11-21): Apple's
  Apache-2.0 decoder wrapped as a Media3 decoder, reusing the firmware's copy; FFmpeg built with only `alac` stays the
  fallback. It also asked whether 24-bit/192 kHz FLAC plays at full rate and depth through Media3's own path, with
  Media3's libflac extension as the fallback.
- Phase 4, Android engine item 9 (`mobile/packages/neupod_audio/README.md`): the ALAC renderer goes in
  `NeupodRenderersFactory.buildAudioRenderers`, ahead of the MediaCodec renderer, in its own files.

## Findings

All checked on 2026-11-30 with Media3 1.11.1 (source read at tag `1.11.1`), on the `neupod_api36` emulator (API 36,
x86_64) and, read only, the codec list of a Pixel 7 (API 37).

**Does Android already decode ALAC?**
- AOSP has no ALAC decoder. The Pixel 7's codec list (`dumpsys media.player`) has none, and neither has the emulator.
  Some OEM phones have one (Media3 carries workarounds for `OMX.lge.alac.decoder` and `OMX.vivo.alac.decoder`, which
  report their depth through vendor keys), but Android documents none and promises none.
- Media3 1.11.1 parses ALAC in MP4 (`BoxParser`: `audio/alac`, the cookie as initialization data, rate, channels and
  depth from the cookie) and hands it to MediaCodec. Without a phone codec the track is unsupported.

**24-bit/192 kHz FLAC through Media3's own path** (`FlacExtractor`, then the platform's `c2.android.flac.decoder`,
whose sample-rate range is 1 to 655350 Hz on the Pixel 7):
- The rate passes through: the decoder hands 192000 Hz to the sink. Nothing is resampled in the app.
- The depth depends on the sink's float output. `MediaCodecAudioRenderer` asks the codec for float PCM only when the
  sink takes float directly, which `DefaultAudioSink` does only with float output enabled. Then the codec's float
  carries all 24 bits: converted back to 24-bit integers it is the source exactly (MD5 equal to the manifest's). With
  float output off (Media3's default, and the app's until the sink work lands) the codec outputs 16-bit: the low 8
  bits are cut, with no dither. The same holds for any 24-bit stream, including ALAC's: `DefaultAudioSink` without
  float output converts high-resolution PCM to 16-bit (`ToInt16PcmAudioProcessor`); with it, to float
  (`ToFloatPcmAudioProcessor`, exact for 24-bit).
- So 24/192 FLAC needs no libflac extension. It needs float output in the audio sink, which goes in
  `NeupodRenderersFactory.buildAudioSink` (decision 0014's seam for float or 24-bit output), not a decoder.

## Decision

**ALAC: Apple's decoder on every phone, ahead of MediaCodec.**
- Source: the firmware's vendored copy, `app/third_party/alac/` at commit `e959e69a`, copied unchanged into
  `mobile/packages/neupod_audio/android/src/main/cpp/alac/` (with `LICENSE` and a README). That is Apple's
  `macosforge/alac` at commit `c38887c5c5e64a4b31108733bd79ca9b2496d987` (the repository's last commit; it has no
  releases), with neuPod's fixes: the C port of `ALACDecoder.cpp`, the byte-order fix in `EndianPortable.c` (upstream
  did not swap the big-endian cookie on ARM), the unaligned cookie copy, and the rejected oversized partial frame
  (upstream could write past its buffers on a bad file). Upstream unchanged would need all three fixes again, so the
  firmware's copy is the cleaner source, and one copy of the fixes serves both.
- Built with the NDK (r28, `28.2.13676358`, the version Flutter and AGP 9.3 default to) and CMake 3.22.1 into
  `libneupod_alac.so` for arm64-v8a, armeabi-v7a and x86_64. A JNI wrapper (`alac_jni.c`) and `AlacNative` in
  `AlacDecoder.kt`.
- `AlacDecoder` is a Media3 `SimpleDecoder`; `AlacAudioRenderer` a `DecoderAudioRenderer`. The factory adds the
  renderer before Media3's own, so where a phone's codec also claims ALAC, ours is chosen (equal support, the first
  renderer wins). A stream ours declines (more than two channels, 32-bit, a cookie it cannot read) falls through to
  MediaCodec, which plays it if the phone can.
- Why not prefer MediaCodec where present: it is undocumented, untested by us and varies by maker (the vendor depth
  keys above), and a phone's codec may hand over 16-bit. One decoder everywhere is the tested behaviour.
- Output: the file's own rate and depth. 16-bit stays 16-bit; 20-bit and 24-bit are 24-bit PCM (20-bit left-aligned,
  as Apple's decoder writes it, the low 4 bits zero). Never truncated in the decoder.
- Gapless: the decoder only decodes. Media3's MP4 extractor turns an edit list or `iTunSMPB` into the format's encoder
  delay and padding, the renderer passes them to the sink, and the sink trims them, as for AAC.
- A packet that does not decode fails the renderer, so a damaged file fails as other unplayable files do
  (`EngineEvent.errorMessage`), rather than playing on with holes. (Media3's FFmpeg renderer skips bad packets
  instead.)
- R8: `consumer-rules.pro` keeps `AlacNative`'s native method names in the app's release build.

**FLAC 24/192: Media3's own path, no libflac extension.** It decodes the source exactly when the sink has float
output. The sink work (float output in `buildAudioSink`) must land for 24-bit FLAC and ALAC to reach the output intact;
until it does, both are reduced to 16-bit by `DefaultAudioSink`. The instrumented test records both cases.

## Tests

- `mobile/packages/neupod_audio/android/src/androidTest/.../AlacFlacDecodeTest.kt` (instrumented, the fixtures read
  from `mobile/integration_test/assets/audio` as its assets): ALAC 16/44.1 and 24/48 decode to the manifest's PCM MD5
  and frame count, as 16-bit and 24-bit PCM, by `neupod-alac`; the app's factory picks our decoder; a damaged ALAC file
  fails; FLAC 24/192 through MediaCodec with float output is the source exactly, and without it is 16-bit. CI runs it
  after the Dart integration tests on the API 29 emulator.
- `mobile/integration_test/alac_flac_android_test.dart` (Android only): the three files play through the app's engine
  with the reported codec, rate, channels and depth, the duration their frames give, and end on time; two ALAC tracks
  play back to back in 2 s; a damaged ALAC file reports an error.
- Results on `neupod_api36` (2026-11-30): instrumented 6 of 6 passed; Dart 5 of 5 passed. The damaged file fails with
  `ERROR_CODE_DECODING_FAILED` (`AlacDecoderException`, error -3).
- Size: `libneupod_alac.so` is 15,448 bytes (arm64-v8a), 11,496 (armeabi-v7a) and 19,584 (x86_64), stored
  uncompressed in the APK: about 46 KB in the universal release APK, about 15 KB on an arm64 phone from a store
  bundle, plus a few KB of dex.

## Alternatives considered

- **MediaCodec where the phone has an ALAC codec, ours elsewhere.** Rejected above: two behaviours, one of them
  untested and vendor-specific.
- **Apple's upstream C++ release.** Same decoder, but without the firmware's three fixes, which would have to be made
  again (and two copies kept). Rejected.
- **Media3's FFmpeg extension with only `alac`.** LGPL-2.1, built from source, larger; decision 0001's fallback.
  Not needed.
- **Media3's libflac extension for FLAC.** Not on Maven (built from source with the NDK), BSD. It outputs the file's
  own depth as integer PCM, but that PCM meets the same sink rule: without float output it is cut to 16-bit too. It
  adds nothing the platform codec with float output does not already give. Not needed.

## Sources

- Media3 1.11.1 source: `BoxParser.java` (ALAC), `CodecSpecificDataUtil.parseAlacAudioSpecificConfig`,
  `MediaCodecAudioRenderer.java` (float request, vendor ALAC keys), `DefaultAudioSink.java` (`shouldUseFloatOutput`,
  `getFormatSupport`), `DecoderAudioRenderer.java`, `DefaultRenderersFactory.buildAudioRenderers`, and the FFmpeg and
  libflac extensions as templates (github.com/androidx/media, tag 1.11.1).
- Apple ALAC: github.com/macosforge/alac; the firmware's `app/third_party/alac/README.md`.
- Android supported media formats: developer.android.com/media/platform/supported-formats (no ALAC; FLAC "up to
  48 kHz", "no dither applied for 24-bit").
