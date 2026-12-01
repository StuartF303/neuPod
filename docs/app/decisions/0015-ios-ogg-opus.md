# 0015: Ogg Vorbis and Ogg Opus on iOS

Status: Accepted (2026-11-30) · Owner: Audio engineer · Carries out owner decision 5 (spec, 21 November 2026) and the
iOS side of [0001](0001-audio-engine.md); fills the `TrackSource` seam of [0014](0014-playback-contract.md)

## Context

- The spec's formats include Opus and Ogg Vorbis. Owner decision 5: on iOS they are played through bundled Xiph
  decoders (libogg, libvorbis, libopus, BSD-3), because iOS has no decoder for them that apps can use.
- Playback rules: gapless between consecutive tracks of the same format, no resampling or processing in the app
  (spec, Playback; constitution V). The fixtures' manifest requires the exact length for lossy files: the Vorbis
  granule and the Opus pre-skip and end granule trimmed, with no allowance.
- The app's minimum is iOS 18 (decision 0001). The engine is one `AVAudioPlayerNode`; the current track and the next
  are scheduled back to back, each by its `TrackSource` (0014). A source must schedule its whole range at once,
  because the engine schedules the next track's range straight after it.
- Team rules: packages chosen from current release history, no network fetch at build time beyond what SwiftPM
  already resolves, licences kept current.

### Does AVAudioFile decode Ogg now?

Checked 2026-11-30 with the fixtures `vorbis_44k_st.ogg` (44100 frames) and `opus_48k_st.opus` (48000 frames):

| System | Ogg Vorbis | Ogg Opus |
|---|---|---|
| macOS 27.2 (this Mac) | Opens, `length` 44100, but reading returns **43972** frames: 128 short, so not exact and not gapless | Opens and reads 48000 frames |
| iOS 27.2 simulator (Xcode 27.2 on this Mac, checked 2026-12-01) | **Does not open**: `ExtAudioFileOpenURL` fails with `1685348671` (`dta?`, unsupported data format), for both Vorbis fixtures | Opens (`opus` format), `length` 48000, reads exactly 48000 frames |
| iOS 26.5 simulator (CI) | Not checked here; CI runs the Ogg tests through the bundled decoders, which do not depend on it | Not checked |
| iOS 18 (the minimum) | No Apple document lists Ogg; decision 0001's sources found no Vorbis decoder for apps | Same |
| iOS 27 on a real iPhone | Not checked on a device | Not checked |

So the system cannot be relied on for either format across iOS 18 to 27, and where it opens Vorbis it is not exact.
The bundled decoders are used on every iOS version, and they are chosen by the file's content before AVAudioFile is
tried, so a later iOS that opens Ogg itself does not change what plays.

## Options considered

All checked on 2026-11-30 against GitHub's API and downloads.xiph.org.

| Option | Versions (date) | Licence | Build | Notes |
|---|---|---|---|---|
| **Vendored Xiph C sources as SwiftPM C targets** | libogg 1.3.6 (2025-06-16), libvorbis 1.3.7 (2020-07-04, still the latest; commits to Aug 2026), libopus 1.6.1 (the release the fixtures' `opusenc` used; commits to 27 Nov 2026), opusfile 0.12 (2020-06-27, still the latest; commits to Mar 2026) | BSD-3-Clause, all four | Compiled from source by Xcode with the plugin. Nothing fetched | We pin and update the sources ourselves (`scripts/app/vendor_xiph.sh`) |
| sbooth `ogg-`, `vorbis-`, `opus-binary-xcframework` (SwiftPM binary targets) | ogg 0.1.3 (2025-11-30), vorbis 0.1.2 (2024-11-15), opus 0.3.0 (2026-02-13); no opusfile | BSD-3-Clause (opus repo: no SPDX id on GitHub) | Prebuilt xcframeworks downloaded by SwiftPM | One maintainer, 2 to 10 stars. Prebuilt binaries we cannot rebuild from the repo, a network fetch at resolution, and no opusfile, so Opus seeking, pre-skip and end trimming would be ours to write |
| SFBAudioEngine 0.15.0 (2026-11-12) | | MIT, pulls the binary xcframeworks above and more | SwiftPM, many binary dependencies | A whole player engine (its own AVAudioEngine graph and decoders for many formats); we need two decoders for the engine we have |
| alta/swift-opus 0.0.2 (2022-02-28) | | BSD-3-Clause | SwiftPM, vendors libopus | Opus packets only (no Ogg, no Vorbis), no release since 2022 |
| AVAudioFile only | | | | See the table above: not on iOS 18, not exact for Vorbis where it opens |
| FFmpeg (as media_kit) | | LGPL | | Rejected in 0001 (LGPL relinking in App Store builds, size) |

## Decision

**Vendor the four Xiph libraries as C targets of the `neupod_audio` Swift package**, and play Ogg through a new
`OggTrackSource`:

- **Sources.** `scripts/app/vendor_xiph.sh` downloads the four release tarballs from downloads.xiph.org, checks their
  SHA-256 (libogg's and libvorbis's against the GitHub release assets, Opus's against Xiph's `SHA256SUMS.txt`), and
  copies only the library C files the build uses into `ios/neupod_audio/Sources/XiphOgg`, `XiphVorbis`, `XiphOpus` and
  `XiphOpusfile`, each with its `COPYING`. Files are unchanged; we write only the module maps and libogg's
  `config_types.h` (configure's output for Apple platforms). `--check` rebuilds the tree and diffs it. Left out:
  tests, docs, build systems, the Vorbis encoder (`vorbisenc.c` and its tables), Opus's x86/ARM/MIPS code and DNN
  models, opusfile's `http.c` (no network code at all, `OP_DISABLE_HTTP`). libopus's own encoder files stay in (its
  library is one unit); the linker drops what is not called.
- **Build.** Portable C, configure's defaults for a float build (`OPUS_BUILD`, `USE_ALLOCA`, `HAVE_LRINT(F)`), no
  assembly or intrinsics: decoding is far faster than real time without them. Xcode builds it with the plugin; no
  CocoaPods path (the app uses Swift Package Manager only).
- **Decoding.** vorbisfile and opusfile. Both give the exact length from the granule positions (`ov_pcm_total`,
  `op_pcm_total`), trim the start (Opus pre-skip) and the end padding, and seek to the sample. PCM is 32-bit float at
  the stream's own rate and channel count, in the same standard format AVAudioFile gives, so an Ogg track joins
  gaplessly with the next whenever the engine's rule allows (same rate, channels and layout), Ogg or not. Opus
  always decodes at 48 kHz, its coding rate; the header's "input rate" is informational and is not resampled to.
  The Opus header's output gain is applied, as the Opus spec requires; no ReplayGain or R128 track gain. Channels
  are mapped from the Vorbis order (Vorbis I 4.3.9, also Opus mapping family 1) to Core Audio layouts for 1 to 8
  channels; Opus mapping family 255 and more than 8 channels are discrete, in file order. A chained file whose links
  change rate or channel count is refused. The format line reads `VORBIS 44.1`, `OPUS 48` (codec `vorbis` or
  `opus`, no bit depth).
- **Scheduling.** The engine wants the whole range scheduled at once, ahead of the next track's. `OggTrackSource`
  schedules every buffer of the range at once, but the buffers share a ring of 16 chunks of 32768 frames (about
  11 s at 48 kHz, 4 MB for stereo). Buffer `k` points at slot `k % 16`. A background queue decodes chunk `k` once
  the node has consumed chunk `k - 16`; the first two chunks are decoded before `schedule` returns, so the start
  never waits. AVAudioPlayerNode reads a buffer's memory when it plays it, not when it is scheduled (checked by
  offline rendering, below). Memory stays a few MB per track however long the track is, and the next track is
  ready many seconds before the join. When the engine lets go of a source (a seek, a skip, a new queue), decoding
  for it stops.
- **Choosing.** `TrackSources.open` reads the file's first page: `OggS`, then a first packet of `\x01vorbis` or
  `OpusHead`. That goes to `OggTrackSource`, whatever the file is called; anything else (Ogg FLAC and Speex
  included) goes to AVAudioFile as before.
- **Failures.** A file that does not open, has no readable length, or whose first audio does not decode throws from
  `TrackSources.open`, so the engine reports the entry as unplayable like any other (`EngineEvent.errorMessage`).
  Damage later in a file (a lost page) is skipped; what cannot be decoded plays as silence for the rest of the
  scheduled range, never as old audio from the ring.

## Verification

- Host build of the vendored sources (every object linked explicitly, so no missing symbol hides in an archive):
  all four fixtures decode to exactly the manifest's frame counts (44100, 48000, 32989, 33161), RMS within 0.02 dB of
  the manifest's -11.07.
- Offline rendering through `AVAudioEngine` (manual rendering mode) with `OggTrackSource` on an `AVAudioPlayerNode`,
  compared with a straight decode: bit-identical for the single fixtures, the gapless Vorbis pair scheduled back to
  back (66150 frames, the join included), a 30 s Vorbis and Opus (past the ring, so the slot reuse is exercised), the
  30 s Vorbis twice in a row, and seeks a third of the way in (Vorbis bit-identical; Opus within 0.002 after 0.1 s,
  as Opus's decoder state after a seek legitimately differs from a straight decode, with no shift). Six-channel Opus
  maps to the same channels as Apple's own Opus decoder on macOS 27.
- `integration_test/ogg_opus_ios_test.dart` on the iOS simulator: the reported format, the exact duration, playback
  ending on time (by the wall clock, after an untimed warm-up play), a seek, the gapless Vorbis pair joining without
  a reload at exactly frame 32989 (the engine's PCM capture, 0014) and on time, a Vorbis file named `.m4a` played by
  content, and a damaged Ogg failing as unplayable. The Vorbis and Opus cases of `audio_decode_test.dart` and
  `gapless_join_test.dart` check the rendered PCM frame by frame.
- **An early end found on the way, in the engine, not the decoder.** One run saw the Vorbis file "end" 0 ms after it
  started. The cause: when the system stops `AVAudioEngine` (a route or hardware-format change, session
  reactivation), the player node calls the current segment's `.dataPlayedBack` completion at once, and that can reach
  the main actor before `AVAudioEngineConfigurationChange` invalidates the schedule, so the engine took the stop for
  the end of the track (or a gapless advance). Traced on the simulator with a debug hook that stops the engine and
  posts the configuration change 100 ms later (`debugEngine("configurationChange")`): the completion arrived 9 ms
  after the stop with the engine stopped and the node's sample time unknown, and the track ended with 691 ms left
  (FLAC through AVAudioFile likewise, 7 ms; the gapless Vorbis pair skipped to B after 24 ms).
- **How the engine tells a stop from an end** (after review). A completion is a stop only when the engine is not
  running or the node has no render time: the position is held and the configuration change reloads from it, or the
  engine reloads by itself 0.5 s later if no configuration change comes. A running node whose sample time is short of
  the end is not a stop: its time moves once per render cycle, and `.dataPlayedBack` can come first, by up to a cycle
  (4096 frames, 93 ms, when iOS is locked in the background). The engine looks again once the rest should have
  rendered, and never invalidates for it. A first version allowed 20 ms and invalidated otherwise, which on a device
  could have stalled a natural end.
  - Bounded (follow-up to #194): the engine looks again at most 0.25 s later each time, and a node time that has not
    moved for 0.2 s (over two 93 ms cycles) while the engine runs is a stop. Without that, a stall the engine was not
    told of would have waited out the rest of the track, and a time stuck for good would have been looked at for
    ever. `freezeNode` pins the engine's reading of the node's time and delivers its completion early. It is a fake:
    a disconnected or paused node reports not playing, and AVAudioEngine has no public way to stop a node's time
    while it says it plays, so it tests the engine's decision, not the system's behaviour.
  - If the fallback reload cannot start the output (too soon after the system stopped it), it keeps the play intent
    and `needsReload`, shows no error, and retries once 1.5 s later; a configuration change or an interruption in
    between still reloads or pauses as usual. `failNextStart` makes the next start throw.
  - On the simulator, the session gives the 93 ms buffer it is asked for (`ioBufferDuration` 0.0929 s), but every
    natural completion there arrived with the node's time already at the end (11 of 11 traced), so the large-buffer
    tests guard the end and the join with that buffer but cannot show the early completion. `earlyCompletion`
    delivers the completion a third of the way in, with the node playing. With the 20 ms rule put back, the single
    track and the gapless pair both stalled (30 s, no end, no join); with the fix both end and join on time. The real
    timing is on the device checklist.
  - A media services reset builds a new engine and node and reloads where it was, playing on or staying paused.
    Every scheduled source is cancelled before the node is stopped (`TrackSource.cancel`), so a stopped Ogg feed stops
    decoding at once.
- `engine_interrupt_ios_test.dart` covers all of these: the configuration change race (an Ogg file, an AVAudioFile, a
  gapless pair), a stop with no notification, a media services reset playing and paused, an early completion (a
  track, a gapless pair), a node whose time stands still, a fallback reload whose start fails, and a natural end and a
  gapless join with a 93 ms IO buffer (the preference found is put back after).
- **Hostile headers and failed seeks** (after review). A Vorbis or Opus header claiming more than 8 channels, or a
  Vorbis rate outside 8 to 384 kHz, is reported unplayable before anything is allocated for it (tested with the
  fixture's rate rewritten to 4 kHz and 400 kHz, CRC recomputed). A failed `ov_pcm_seek` or `op_pcm_seek` leaves the
  decoder exhausted, so the rest is silence rather than audio from the wrong place; a ring slot is cleared once the
  node has consumed it, so a decoder that falls behind gives silence, not audio a ring old.
- Run on the iOS 27.2 simulator (iPhone 17, debug, 2026-12-01) with the engine fix, all passing:
  `ogg_opus_ios_test.dart` (Vorbis played 1000 ms in 1043 ms by the wall clock, Opus in 1056 ms, the last 400 ms
  after a seek in 458 ms, the gapless pair's join at 792 ms and end at 1552 ms);
  `engine_interrupt_ios_test.dart` (interrupted at about 310 ms, the rest took 948 ms for Vorbis and 925 ms for
  FLAC, against 670 and 691 ms of audio; the gapless pair moved to B 625 ms after, with 439 ms of A left);
  `playback_ios_engine_test.dart`, `alac_flac_test.dart`; and the test engineer's `playback_rules_test.dart`,
  `gapless_join_test.dart` (`gapless_vorbis`: B's first frame at A's 32989, offset 0, window correlation 0.9980 at
  lag 0) and `audio_decode_test.dart` (the Vorbis and Opus cases: exactly the manifest's frame count, the RMS in
  tolerance, best lag 0), from branch `test/app-playback-rules`.

## Consequences and risks

- **App size:** about 384 KB. Measured 2026-12-01 with `flutter build ios --release --no-codesign` (Xcode 27.2,
  arm64), this branch against the same tree without the Xiph targets and `OggTrackSource`: the Runner binary grows
  from 990,032 to 1,383,272 bytes (+393,240), `Runner.app` from 22,028 to 22,412 KB, and the zipped app by
  201,512 bytes (about 197 KB). The frameworks (App, Flutter, sqlite3) are unchanged.
- **Updates are ours.** Security fixes in the Xiph libraries must be watched for and vendored with the script. libogg
  and libopus release every year or two; libvorbis and opusfile have had no release since 2020 but are maintained.
- **Only a real iPhone shows:** decoding speed and battery on an older phone (the ring gives 11 s of headroom at
  48 kHz, 2.7 s at 192 kHz Vorbis), whether a real iPhone opens Ogg in AVAudioFile where the simulator does not (it
  does not change what plays), the gapless join measured by ear and by capture on the device, and, locked in the
  background (a 93 ms IO buffer), whether `.dataPlayedBack` comes before the node's time reaches the end and the end
  and the join still land on time (the simulator never shows it; `earlyCompletion` stands in for it). A real media
  services reset (Settings, Developer, Reset Media Services) should leave playback where it was.
- **Decoding at a gapless join: measured, then moved off the main thread** (2026-12-01). At a join the engine opens
  and pre-schedules the entry after the new current one (`AudioEngine.scheduleNext`): the file opened (Ogg: the
  headers, `op_pcm_total`/`ov_pcm_total`, the check's 4096-frame decode), then, for Ogg, a seek, two 32768-frame chunks
  decoded and one buffer made and scheduled per chunk of the whole track. The same code (`TrackSource.swift`,
  `OggTrackSource.swift`, `AlacCheck.swift`, built `-O` against Homebrew's libogg, libvorbis, opus and opusfile) timed
  natively on the M-series Mac the simulator runs on, against an `AVAudioEngine` in offline rendering; warm runs 2 to
  6 of each, the first (codec load) left out. The simulator itself could not be used (the Mac's disk was full); its
  Debug build compiles the Xiph sources without optimisation, so it would be slower still. Main-thread time per join:

  | File (240 s unless said) | Before: all on main | After: off main (open, prepare) | After: on main (schedule) |
  | --- | --- | --- | --- |
  | FLAC 16/44.1 | 0.8 to 1.3 ms | 0.3 to 0.4 ms | 0.3 to 0.4 ms |
  | ALAC 16/44.1 (with the ALAC check, decision 0016) | 2.6 to 2.8 ms | 2.3 to 2.6 ms | 0.3 ms |
  | MP3 256k | 0.3 to 0.4 ms | 0.2 to 0.8 ms | 0.1 ms |
  | AAC 256k | 1.9 to 2.0 ms | 1.7 to 1.9 ms | 0.3 ms |
  | Vorbis q6 | 3.6 to 7.5 ms | 3.2 to 3.6 ms | 0.2 to 0.4 ms |
  | Opus 160k | 3.9 to 4.3 ms | 3.7 to 4.2 ms | 0.3 to 0.5 ms |
  | Opus 64k, one hour | 7.8 to 13.5 ms | 4.0 to 4.3 ms | 3.4 to 5.6 ms |

  An M-series core is two to four times an older iPhone's, so Vorbis and Opus joins (and any hour-long Ogg file) would
  take more than a 60 Hz frame (16.7 ms) there, and the hour of Opus does on the Mac in some runs. So at a join (and
  only there: a command already waits for the current track's own open) `scheduleNext(offMain:)` opens the source and
  runs `TrackSource.prepare` (Ogg: the seek, the first chunks and every buffer) on a serial `neupod_audio.prepare`
  queue, and schedules it on the node back on the main actor only if nothing changed meanwhile (the generation, the
  current segment with nothing after it, the entry wanted, the format); otherwise it is dropped. The node and all
  engine state stay on the main actor; the source is handed over once, one thread using it at a time. What stays on
  the main thread is handing the buffers to the node: about 1 us per buffer, one per 0.7 s of audio (3 to 6 ms for
  an hour). The join itself is unchanged (the node already plays the pre-scheduled segment).

  The rules around it (after review, 2026-12-01):
  - **Short entries stay on the main thread.** When the new current entry is under 1 s (`offMainShortest`), its
    follower is opened and scheduled on the main thread as before, so a short track (CI's 0.3 to 0.75 s fixtures, a
    real short track) never risks its join on the queue's latency. From 1 s up the work goes to the queue.
  - **A late result is dropped.** If the result comes back with the node within 100 ms (`lateMargin`, two render
    cycles of iOS's largest 93 ms IO buffer) of the current segment's end, or past it, it is not scheduled: the node
    may have played out, and a follower scheduled then would start after a gap that would pass for a gapless join.
    The end then finds nothing pre-scheduled and loads the follower with an ordinary stop and start, as for a format
    change; the load's flush drops anything still in flight.
  - **Stale work stops early.** The queue reads the engine's generation (a lock-protected copy) before opening and
    before preparing; a flush meanwhile skips the rest.
  - **No second open.** A queue change that wants the entry a prepare in flight is already opening does not open it
    again on the main thread.

  Tests (`engine_prepare_ios_test.dart`, iOS; debug hooks `delayPrepare:<ms>` to force the off-main path for short
  entries and hold the result back, `prepareStats`, `liveOggFeeds`): a Vorbis A, B, A queue and an Opus track under
  repeat one, both joined off main, start each entry exactly its length after the one before and repeat the first
  play sample for sample; a result held back 800 ms past Next, a seek, repeat one, gapless off, a new queue or a media
  services reset is dropped, with the start count and the capture's marks as the command alone gives (with a WAV and
  with an Opus file as the follower); a result still out when a 0.3 s current entry ends is dropped and the follower
  plays once, by a load; no Ogg feed outlives `clear()`. The pre-existing tests (`gapless_join_test`,
  `playback_contract_test`, `playback_ios_engine_test`, `ogg_opus_ios_test`) keep the main-thread path covered: their
  Ogg and gapless pairs are two-entry queues, or under 1 s, so none of them prepares off main.
- **Very long files** (hours) schedule one buffer per 0.7 s up front, about 5,000 per hour. Cheap, but measured only
  on the simulator.
- Opus's patent licences: libopus's `COPYING` points to the royalty-free licences of Xiph.Org, Microsoft and
  Broadcom; nothing further is required to ship it.

## Sources

- Release history: `gh api repos/xiph/{ogg,vorbis,opus,opusfile}/releases` and `/tags`; downloads.xiph.org/releases;
  `gh api repos/sbooth/{ogg,vorbis,opus}-binary-xcframework`, `sbooth/SFBAudioEngine`, `alta/swift-opus`.
- vorbisfile API (`ov_fopen`, `ov_pcm_total`, `ov_pcm_seek`, `ov_read_float`), opusfile API (`op_open_file`,
  `op_pcm_total`, `op_pcm_seek`, `op_read_float`) in the vendored headers. Vorbis I specification 4.3.9 (channel
  order); RFC 7845 (Ogg Opus: pre-skip, end trimming, output gain, mapping families).
- Apple: `AVAudioPCMBuffer(pcmFormat:bufferListNoCopy:deallocator:)`, `AVAudioPlayerNode.scheduleBuffer(_:completionCallbackType:completionHandler:)`.
