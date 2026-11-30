# App audio fixtures

Short generated tones and sweeps (nothing sampled, nothing copyrighted) for the app's format-decode and gapless tests
(docs/app/README.md: "Formats", "Playback", "How it is tested"). About 0.8 MB in all. The files and `manifest.json`
are produced by `scripts/app/gen_app_audio_fixtures.py`; do not edit them by hand.

**Status: the platform decode and gapless join tests that use these files come later, in another package.** Today
only `mobile/test/audio_fixtures` runs, and it checks the manifest against the files' headers (rate, channels, frame
counts from the FLAC STREAMINFO, LAME header, iTunSMPB, Ogg granules, MD5 of the WAV data and FLAC STREAMINFO) and
that the manifest's sample windows follow the signal formula. It does not decode audio.

| File | Notes |
|---|---|
| `flac16_44k_st.flac`, `flac24_96k_st.flac`, `flac24_192k_st.flac` | FLAC, stereo, 440 Hz tone |
| `alac16_44k_st.m4a`, `alac24_48k_st.m4a` | ALAC, stereo |
| `wav16_44k_st.wav`, `wav24_48k_st.wav` | PCM WAV, stereo |
| `mp3_44k_st.mp3` | LAME, 128 kbps CBR, Xing/Info + LAME header (encoder delay and padding) |
| `aac_44k_st.m4a` | AAC-LC, `iTunSMPB` |
| `vorbis_44k_st.ogg` | Ogg Vorbis, q4 |
| `opus_48k_st.opus` | Opus 96 kbps; Opus is always 48 kHz |
| `gapless_{flac,mp3,aac,vorbis}_{a,b}.*` | one 300 to 3000 Hz sweep, 1.5 s, cut in two at a rising zero crossing near the middle (frame 32989) |
| `mismatch_flac_{a,b}.flac` | 441 Hz tone, 44.1 kHz track then 48 kHz track; B starts at `b_start_index` = round(join_frame / rate_a * rate_b) = 24000 |

The lossy single files and the gapless pairs use the sweep, not a steady tone: a tone repeats every period, so a decoder
late by a whole period would still match it; a sweep never repeats.

## manifest.json and how a test uses it

- `pcm_md5` (lossless files): MD5 of the decoded PCM: interleaved little-endian signed samples, bits/8 bytes each
  (24-bit is 3 bytes, no header). The convention of FLAC's STREAMINFO and of `tests/assets/audio/*.md5`. Decode, hash, compare.
- Lossy files: `frames` is the exact source length and the decoder must return exactly that many (`frames_min` ==
  `frames_max` == `frames`): delay and padding must be trimmed (MP3 LAME header, AAC `iTunSMPB`, Vorbis granule, Opus
  pre-skip and end granule; the reference decoders do this, so an engine that cannot is not gapless for that format).
  There is no allowance for Opus: with the pre-skip and end granule its length is exact too.
  `rms_db` is the source's RMS in dB of full scale; the decoded RMS must be within `rms_tolerance_db` (1 dB).
- **Alignment** (`align` on a single lossy file, `join_window` on a gapless pair): `first_frame`, `length` and the
  source samples `ch0`, `ch1` for those frames (frame numbers count from the first frame of the decoded file, or of
  track A for a pair). Perceptual codecs move sample values by several percent, more than a one-frame shift of a slow
  wave moves them, so lossy output is aligned by correlation, not by a sample tolerance:
  1. take the decoded frames `first_frame - lag_search .. first_frame + length + lag_search` (for a pair, decode A and B
     and concatenate the output, so frame `join_frame` is B's first);
  2. for each lag from `-lag_search` to `+lag_search` (16) compute the normalised correlation (both channels,
     sum(x y) / sqrt(sum x^2 sum y^2)) of the window with the decoded frames shifted by that lag;
  3. the best lag must be `expected_lag` (0) and its correlation at least `min_correlation`.
  `measured_correlation` and `best_other_lag_correlation` (the best of the other lags) were measured with the reference
  decoders, and `min_correlation` is 0.01 under the first. A decoder a frame early or late peaks at lag +-1, one a few
  hundred frames late (the swept window is unique) or with a gap at the join falls below `min_correlation` in the whole
  search range. `measured_max_abs_error` is informative only.
- **Lossless pair** (FLAC, `join_window.max_abs_error` 0): the decoded window must equal `ch0`/`ch1` exactly, at lag 0.
- The join is at a rising zero crossing, the steepest part of the wave (`join_step_ch0`, 3813 sample units between A's
  last frame `last_a` and B's first `first_b`), so a dropped or added frame is a big step as well as a lag.
- `mismatch_flac` (`gapless: false`): rates differ, a gap is allowed; both tracks must play in order to their ends.

## Regenerate

Required: macOS (afconvert) and these encoder versions (the ones the checked-in lossy files were made with and the
manifest `tools` records): flac 1.5.0, LAME 4.0, vorbis-tools / oggenc 1.4.3, opus-tools 0.2 (libopus 1.6.1).

```
brew install flac vorbis-tools opus-tools lame      # afconvert is part of macOS
python3 scripts/app/gen_app_audio_fixtures.py       # standard library only
```

The script refuses a directory holding anything but earlier fixtures (known extensions, README.md). It decodes every
file again with a reference decoder (flac, lame, ogg123, opusdec, afconvert) and fails if a lossless file does not
round-trip to the source, if a lossy file's frame count or level leaves the manifest's range, or if its alignment window
does not peak at lag 0. Lossless output (FLAC, WAV, ALAC) is byte-identical on every run; lossy output is deterministic
for those encoder versions (stream serial numbers are pinned and afconvert's timestamps are zeroed) and may differ
byte-for-byte with others, in which case regenerate and commit everything together. Check with
`python3 scripts/app/gen_app_audio_fixtures.py /tmp/x && diff -r /tmp/x mobile/integration_test/assets/audio`
(only README.md differs).

## Encoder licences

flac (BSD-3-Clause, Xiph.Org), libvorbis / vorbis-tools (BSD-3-Clause / GPL-2.0 for the tools), opus-tools and libopus
(BSD-3-Clause), LAME (LGPL-2.0), macOS afconvert (Apple, system tool). The encoders are used only to generate test data;
none is linked into or shipped with the app, and the generated signals are the project's own (MPL-2.0).
