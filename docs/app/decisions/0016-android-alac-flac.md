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
- Gapless: Media3's MP4 extractor turns an edit list or `iTunSMPB` into the format's encoder delay and padding,
  `DecoderAudioRenderer` passes both to the sink, and the sink trims them, as for AAC. That is right for the delay and
  for an edit list's padding (counted from the sample table, which holds the short last packet's real length), but
  **not for `iTunSMPB`'s padding**. Apple's tools count it in whole packets: the fixtures' `iTunSMPB` reads delay 0,
  padding 956 (0x3BC), length 44,100 for `alac16_44k_st.m4a` (11 x 4096 = 45,056 = 44,100 + 956), and padding 576,
  length 24,000 for `alac24_48k_st.m4a`, and `afinfo` reports "24000 valid frames + 0 priming + 576 remainder". The
  decoder already returns the last packet short (the packet header's partial-frame count: 3140 and 3520 frames), so the
  sink would cut 956 and 576 real frames, 21.7 ms and 12 ms, from the end of every such track, and break the join to
  the next. Media3's contract has no hook for this (the renderer's delay and padding are private), so:
  - `AlacGapless` reads `iTunSMPB` from the format's metadata. Media3 uses `iTunSMPB` unless an edit list it can apply
    wins (`BoxParser`), so the padding came from `iTunSMPB` exactly when the format's delay and padding equal
    `iTunSMPB`'s;
  - then the decoder ends its output at `iTunSMPB`'s delay + length (counted by each packet's timestamp, so it holds
    after a seek; less the stream's renderer-time offset, which `onStreamChanged` gives and ExoPlayer starts large), and
    the renderer's own sink wrapper configures the real sink with no padding. The delay is still
    trimmed by the sink;
  - an edit list's padding, or none, is left as Media3 gives it.

  Measured on the emulator (`AlacFlacDecodeTest`): the extractor's format has padding 956 and 576, the decoder hands
  over 44,100 and 24,000 frames, and the sink is now configured with padding 0, so 44,100 and 24,000 frames play.
  Before the change `DecoderAudioRenderer` handed the sink the extractor's 956 and 576, so 43,144 and 23,424 played.
- Damaged packets: Apple's bit reader does not check its bounds on every read, and a damaged packet can make it read
  far past the packet (the escape path reads frames x channels x depth bits unchecked, the shift-buffer skip can move
  2 x channels x frameLength bytes, and `dyn_decomp` measures its limit from where it starts, not from the packet's
  start). The vendored sources stay as the firmware has them; `alac_jni.c` copies every packet into a zeroed scratch
  buffer of 2 x packet + 4 x channels x frameLength + 1024 bytes, above the furthest read any packet can cause (the
  bound is worked out in the file's comment), and zeroes the output first, so a packet that decodes no channel (one
  that starts with `ID_END`; the decoder's own zero fill has no 20-bit case) is silence, never the last packet's audio.
  `AlacNativeTest` feeds 36,000 truncated, bit-flipped and random packets, each in a buffer exactly its own size. The
  firmware's copy has the same reads; the lead logs that separately.
- A packet that does not decode fails the renderer, so a damaged file fails as other unplayable files do
  (`EngineEvent.errorMessage`), rather than playing on with holes. (Media3's FFmpeg renderer skips bad packets
  instead.)
- R8: `consumer-rules.pro` keeps `AlacNative`'s native method names in the app's release build.

**FLAC 24/192: Media3's own path, no libflac extension.** It decodes the source exactly when the sink has float
output. The sink work (float output in `buildAudioSink`) must land for 24-bit FLAC and ALAC to reach the output intact;
until it does, both are reduced to 16-bit by `DefaultAudioSink`. The instrumented test records both cases. Checked on
API 29 too (CI's emulator, `flac24_192_mediaCodecWithFloatOutput_isLossless` passed on 2026-11-30) and API 36: the
platform codec's float output is the source exactly on both, so no API-level guard is needed.

## Tests

- `mobile/packages/neupod_audio/android/src/androidTest/.../AlacFlacDecodeTest.kt` (instrumented, the fixtures read
  from `mobile/integration_test/assets/audio` as its assets): ALAC 16/44.1 and 24/48 decode to the manifest's PCM MD5
  and frame count, as 16-bit and 24-bit PCM, by `neupod-alac`; the app's factory picks our decoder; a damaged ALAC file
  fails; FLAC 24/192 through MediaCodec with float output is the source exactly, and without it is 16-bit; the frames
  that play after the sink's trim (decoded, less the delay and padding the sink is configured with) equal the
  manifest's.
- `AlacNativeTest.kt` (instrumented): the packets, read from the fixtures' MP4 boxes, decode through `AlacNative` to the
  manifest's PCM; 36,000 damaged, truncated and random packets never crash the process; a packet with no channel
  leaves silence; `iTunSMPB`'s length ends `AlacDecoder`'s output, mid-packet too, and an edit list's padding leaves
  it alone.
- CI runs both after the Dart integration tests on the API 29 emulator, under a 5 minute `timeout`.
- `mobile/integration_test/alac_flac_test.dart` (Android and iOS; on iOS through AVAudioFile): the three files play
  through the app's engine with the reported codec, rate, channels and depth, the duration their frames give, and end
  on time; two ALAC tracks play back to back in 2 s; a damaged ALAC file reports an error (both platforms since the
  iOS check below).
- The test plays both ALAC fixtures (16-bit, then 24-bit) to their end, untimed, before the timed checks (2026-11-30,
  PRs #190 and the scan-complete follow-up). It is the
  first file of a CI run, on an iOS simulator just booted, where the first play stalled: 4.4 s from setQueue to
  playing and 7.3 s from playing to the end of a 1 s file, against the 1.5 s slack (an earlier run missed by 20 ms).
  The same test, code and fixture passed on main and locally from a cold boot. The warm-up makes the on-time checks
  measure the engine rather than the simulator's audio start-up; the slack is unchanged.
- Results on `neupod_api36` (2026-11-30, after the review fixes): instrumented 10 of 10 passed; Dart 5 of 5 passed.
  The damaged file fails with `ERROR_CODE_DECODING_FAILED` (`AlacDecoderException`, error -3); of the 36,000 fuzzed
  packets 6,277 decoded and 29,723 were rejected, with no crash. On CI's API 29 emulator the first version's 6 of 6 and
  5 of 5 passed.
- The Dart test cannot see silence: once the audio renderer ends, ExoPlayer runs its own clock to the period's end, so
  a track that decodes to nothing still "plays" for its duration. Only the instrumented test, which sees the PCM,
  checks the samples and the frames that play.
- Size: `libneupod_alac.so` is 15,448 bytes (arm64-v8a), 11,496 (armeabi-v7a) and 19,584 (x86_64), stored
  uncompressed in the APK: about 46 KB in the universal release APK, about 15 KB on an arm64 phone from a store
  bundle, plus a few KB of dex.

## Not verified

Recorded from the review of 2026-11-30; none of these has a fixture or test yet.
- An edit-list ALAC file whose last packet is a full frameLength (padding encoded as samples). The edit list's padding
  is then counted from the sample table and should be trimmed by the sink as Media3 gives it, but no such file was
  played.
- The cut through a real player when `iTunSMPB`'s length is shorter than the decoded frames. `AlacNativeTest` checks
  the decoder's own cut (44,000 of 44,100 frames, with and without a renderer offset); no fixture plays it through
  ExoPlayer.
- The fuzz test cannot see reads that land inside the scratch buffer but past the packet (they read zeros, by design).
  Only the 16-bit and 24-bit fixtures, with frameLength 4096, were fuzzed: frameLength 16384 (the largest the decoder
  takes) and 20-bit streams were not.
- Rounding when the track's timescale differs from the sample rate: the end frame is found from each packet's
  timestamp in microseconds, rounded to the nearest frame, which could be one frame off if Media3's timestamps were
  rounded from another timescale. The fixtures' timescale is their sample rate.
- When `iTunSMPB` gives the delay and padding but no length (or 0), the sink is still given no padding, and the
  decoder outputs every decoded frame: right when the last packet is short, as Apple's encoder writes it; untested.

**iOS, found while making the integration test run there** (CI's iOS 26.5 simulator, 2026-11-30): the scrambled
`alac24_48k_st.m4a` plays to its end through AVAudioFile with no error (status `ended`, error null), where Android's
decoder fails it. ALAC 16/44.1 and 24/48 and FLAC 24/192 report their own codec, rate, two channels and 16/24 bits
there, and play and end on time.

**iOS: the open-time ALAC check** (2026-12-01). Why AVAudioFile plays the damaged file: the system ALAC decoder
(AudioConverter) gives 0 frames for a packet whose element header fails Apple's checks (the same checks
`alac_dec.c` makes: the 12 unused header bits, `bytesShifted`, the partial frame's size, an unsupported element),
but returns no error; AVAudioFile's reader then goes on to the next packet that decodes, which for scrambled bytes is
full-scale noise, and the node pads the file's length with silence. Decoding each packet of the damaged 24-bit fixture
alone with AudioConverter (macOS 27.2; not yet confirmed on the simulator beyond the test below): packets 0, 1, 2 and 4 give 0 frames, 3 and 5
give 4096 frames of noise; through AVAudioFile, 8,192 of 24,000 frames, all noise. The 16-bit fixture scrambled the
same way: only packet 3 of 11 gives 0 frames.

So `AVAudioFileSource` (TrackSource.swift) runs `AlacCheck.verify` on every ALAC file it opens: the packet table must
cover the file's length, the magic cookie must configure the decoder, and the first 8 packets (0.74 s at 44.1 kHz),
each decoded alone, must give the frames the packet table says the packet holds (`kAudioFilePropertyPacketToFrame`
for it and the next, so a short packet mid-file in a variable-frame table is fine); the file's last packet may give
fewer, down to what the length leaves for it (an encoder's partial last frame), and a packet that gives 0 frames
always fails. A file that fails throws as one AVAudioFile cannot open, so it is unplayable under decision 0014:
reported with an error, or skipped when the queue reached it by itself. A file that passed is remembered by path,
size and modification time (512 at most), so a seek or a reload does not check it again. Cost per open (macOS, warm):
about 2 ms, most of it opening the file and the converter; 0.03 ms when remembered; the first ALAC open of a process
adds the codec's load (about 7 ms), which AVAudioFile would pay at the first render anyway. At a gapless join of an
entry of 1 s or more the open, check included, runs off the main thread (decision 0015). Valid 16-bit and 24-bit
fixtures, a 240 s ALAC encoded by `afconvert`, and two iOS-only fixtures of three packets each
(`mobile/integration_test/assets/alac_ios/`, made by `scripts/app/gen_alac_ios_fixtures.sh`: 32-bit stereo, and
24-bit 5.1) pass natively; `engine_prepare_ios_test.dart` plays the two iOS-only ones to their end on the simulator
(Android's decoder takes neither, so they are not in the shared set).

Limits: damage after the first 8 packets is not seen at open, and plays as AVAudioFile plays it (noise or silence,
no error), where Android fails the renderer at the first bad packet. A packet whose header passes but whose audio is
noise is not seen by either platform's decoder. The test `a damaged ALAC file is reported, not played` now runs on
both platforms unchanged.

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
