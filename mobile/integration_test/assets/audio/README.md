# App audio fixtures

Short generated sine tones (nothing sampled, nothing copyrighted) for the app's format-decode and gapless tests
(docs/app/README.md: "Formats", "Playback", "How it is tested"). About 0.7 MB in all. The files and `manifest.json`
are produced by `scripts/app/gen_app_audio_fixtures.py`; do not edit them by hand.

`manifest.json` describes every file: format, rate, bits, channels, exact frame count; for lossless files the MD5 of the
decoded PCM (`pcm_md5`: interleaved little-endian signed samples, bits/8 bytes each, 24-bit as 3 bytes, no header,
the convention of FLAC's STREAMINFO and of `tests/assets/audio/*.md5`); for lossy files the allowed decoded frame range
(`frames_min`..`frames_max`) and the source RMS in dBFS with a tolerance. `gapless_pairs` give, for each pair, the join
frame, the last frame of track A and first of track B, and the largest legitimate sample step of the sine, so a test
can measure a discontinuity at the join. The mismatched pair (44.1 kHz then 48 kHz) is allowed a gap.

| File | Notes |
|---|---|
| `flac16_44k_st.flac`, `flac24_96k_st.flac`, `flac24_192k_st.flac` | FLAC, stereo |
| `alac16_44k_st.m4a`, `alac24_48k_st.m4a` | ALAC, stereo |
| `wav16_44k_st.wav`, `wav24_48k_st.wav` | PCM WAV, stereo |
| `mp3_44k_st.mp3` | LAME, 128 kbps CBR, Xing/Info + LAME header (encoder delay and padding) |
| `aac_44k_st.m4a` | AAC-LC, `iTunSMPB` (delay 2112, padding 892) |
| `vorbis_44k_st.ogg` | Ogg Vorbis, q4 |
| `opus_48k_st.opus` | Opus 96 kbps; Opus is always 48 kHz |
| `gapless_{flac,mp3,aac,vorbis}_{a,b}.*` | one 441 Hz sine, 0.75 s per track, split at frame 33075 |
| `mismatch_flac_{a,b}.flac` | 44.1 kHz track then 48 kHz track |

## Regenerate

```
brew install flac vorbis-tools opus-tools lame      # afconvert is part of macOS
python3 scripts/app/gen_app_audio_fixtures.py       # standard library only
```

The script decodes every file again with a reference decoder (flac, lame, ogg123, opusdec, afconvert) and fails if a
lossless file does not round-trip to the source, or a lossy file's frame count or level leaves the manifest's range.
Lossless output (FLAC, WAV, ALAC) is byte-identical on every run; lossy output is deterministic for the encoder
versions recorded under `tools` in the manifest (stream serial numbers are pinned and afconvert's timestamps are zeroed),
and may differ byte-for-byte with other encoder versions, in which case regenerate and commit all of it together.
Check with `python3 scripts/app/gen_app_audio_fixtures.py /tmp/x && diff -r /tmp/x mobile/integration_test/assets/audio`
(only README.md differs).

`flutter test test/audio_fixtures` (in `mobile/`) checks the manifest against the files' headers.

## Encoder licences

flac (BSD-3-Clause, Xiph.Org), libvorbis / vorbis-tools (BSD-3-Clause / GPL-2.0 for the tools), opus-tools and libopus
(BSD-3-Clause), LAME (LGPL-2.0), macOS afconvert (Apple, system tool). The encoders are used only to generate test data;
none is linked into or shipped with the app, and the generated tones are the project's own (MPL-2.0).
