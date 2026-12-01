# 0018: The MP3 decoder on Android, and the delay and padding it gets

Status: Accepted (2026-12-01) · Owner: Audio engineer · Builds on [0014](0014-playback-contract.md) (gapless) and
[0016](0016-android-alac-flac.md) (the renderers factory)

## Context

- A LAME (or FFmpeg) Info header declares the encoder's delay and padding. An MP3 decoder adds a delay of its own,
  529 samples. Media3 1.11's Mp3Extractor adds those 529 to the delay it puts in the Format and takes them from the
  padding, which is right for a decoder whose output still holds them (FFmpeg's).
- Android's software MP3 decoder removes them itself: `c2.android.mp3.decoder` cuts 529 samples off its first output
  and appends 529 zeros at the end ("This essentially makes this decoder have zero delay, which the rest of the
  pipeline assumes", AOSP `C2SoftMp3Dec.cpp`); `OMX.google.mp3.decoder` is the same decoder through OMX (on Android
  10+ an alias of the Codec 2 one). Measured on the API 29 and 36 emulators (#196): the source's frame 0 at the
  decoder's frame 576, the LAME delay.
- #196 therefore gave the sink the header's own values in the extractor, for every MP3. That is right only for a
  decoder that strips its 529 samples. A vendor or hardware decoder that does not would play 529 frames off: the
  source's start late, and padding played at the end. The extractor runs before the decoder is chosen, so it cannot
  know which.

## Decision

Both of the brief's options, (b) with (a) as the guard:

1. **Prefer the known decoders.** The audio renderer's decoder list for `audio/mpeg` puts `c2.android.mp3.decoder`
   and `OMX.google.mp3.decoder` first, the rest after in Media3's order (`Mp3Decoders.selector`). They are AOSP's
   software codecs (media.swcodec), present on GMS and AOSP builds of Android 10+; a vendor decoder listed ahead of
   them no longer wins. Every other type's list is Media3's.
2. **Correct only for them.** The extractor (`Mp3GaplessExtractor`) no longer changes the Format's delay and padding:
   they stay Mp3Extractor's, and the LAME header's own values ride along as the Format's custom data. The renderer
   (`Mp3AwareAudioRenderer`, Media3's MediaCodecAudioRenderer in its place in `NeupodRenderersFactory`) gives the
   sink the header's values only when the decoder it actually chose is one of the two; for any other decoder, or none
   (bypass), the sink gets Mp3Extractor's values unchanged. It does this in `onOutputFormatChanged`, where
   MediaCodecAudioRenderer builds the sink's Format, which runs for every stream (a gapless join's too) with the
   decoder already chosen.

Why not (b) alone: Media3 still picks another decoder when the first does not support the format, or with decoder
fallback on, and a reordered list does not stop a future platform change from naming the decoder differently. Why not
(a) alone (restrict MP3 to the allowlist): a phone without the software decoder would play no MP3 at all; with the
guard it plays as Media3 plays it.

**When the software decoder is missing** (not expected on any supported phone): MP3 decodes with whatever Media3
chooses, and the sink gets Mp3Extractor's values, the ones Media3 has always used. They are right for a decoder that
keeps its 529 samples and 529 frames off (the pre-#196 behaviour) for one that strips them without being on the list.
A debug build logs each decoder chosen (`audio decoder: ...`), so a phone's own can be seen.

## Consequences

- MP3 plays gapless at frame offset 0 on the software decoder, as #196 measured, and is no worse than Media3 anywhere
  else. Nothing outside MP3 changes: other types' decoder lists, extractors and sink Formats are Media3's.
- The debug log's `audio input` line now shows Mp3Extractor's values for MP3 (1105 and 875 for `mp3_44k_st.mp3`); the
  sink, and the debug PCM capture's trim, get the header's (576 and 1404).
- `Format.customData` carries the header. Nothing else in the app sets it; if a Format already has custom data the
  extractor leaves it alone, and that MP3 plays with Mp3Extractor's values.
- Adding a decoder to the list needs evidence that it strips its own 529 samples (its source, or a decode measured
  against `lame --decode` as in #196).

## Sources

- Media3 1.11.1: `MediaCodecAudioRenderer.onOutputFormatChanged` (the sink's delay and padding from the Format it is
  given), `MediaCodecRenderer.updateOutputFormatForTime`, `MediaCodecAudioRenderer.getDecoderInfos`,
  `DefaultRenderersFactory.buildAudioRenderers`, `XingFrame` (github.com/androidx/media, tag 1.11.1).
- AOSP `frameworks/av/media/codec2/components/mp3/C2SoftMp3Dec.cpp`.
- #196's measurements and `Mp3GaplessExtractor`'s notes.
