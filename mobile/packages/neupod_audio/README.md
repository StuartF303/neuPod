# neupod_audio

The neuPod app's audio engine and media session, as a thin in-repo Flutter plugin (decisions
[0001](../../../docs/app/decisions/0001-audio-engine.md), [0002](../../../docs/app/decisions/0002-media-session.md) and
[0014](../../../docs/app/decisions/0014-playback-contract.md)). Used only by `mobile/lib/audio/`. MPL-2.0.

| | Android | iOS |
| --- | --- | --- |
| Player | Media3 ExoPlayer 1.11.1 in a `MediaSessionService` (`PlaybackService.kt`), renderers from `NeupodRenderersFactory.kt` | `AVAudioEngine` with one `AVAudioPlayerNode`; the current and next tracks scheduled back to back (`AudioEngine.swift`) from track sources (`TrackSource.swift`) |
| URIs | `content://` and `file://` only (`LocalDataSource.kt`; no HTTP, UDP or RTMP data source) | `file://` under a root kept accessible by `neupod_storage` |
| Lock screen, notification, buttons | Media3 session and its MediaStyle notification | `MPNowPlayingInfoCenter` and `MPRemoteCommandCenter` (`NowPlaying.swift`) |
| Background | foreground service of type `mediaPlayback` (this package's manifest) | `UIBackgroundModes: audio` in the app's `Info.plist`, session category `.playback` |

The Dart API (`lib/neupod_audio.dart`) is a queue (set, insert, remove, move, clear, read back), modes (repeat, the
next shuffled round, gapless), transport (play, pause, seek, skip), a stream of `EngineEvent` snapshots (the position
is extrapolated on the Dart side), and a debug-only PCM capture. The contract is `pigeon/messages.dart`; regenerate
with `dart run pigeon --input pigeon/messages.dart` then `dart format lib`.

ALAC on Android plays through Apple's decoder as a Media3 decoder (`AlacDecoder.kt`, `AlacAudioRenderer.kt`,
`src/main/cpp/`; decision [0016](../../../docs/app/decisions/0016-android-alac-flac.md)).

Ogg Vorbis and Opus on iOS play through the bundled Xiph decoders (`OggTrackSource.swift`; decision
[0015](../../../docs/app/decisions/0015-ios-ogg-opus.md)).

Not yet: playback resumption from the system UI, interruption resume rules, and what the phase 4 contract
below leaves to the engine packages.

## Phase 4 contract

Decision [0014](../../../docs/app/decisions/0014-playback-contract.md) set the whole contract at once, so the engine
packages fill it in without touching `pigeon/messages.dart` or the generated files. One field has been added since:
`EngineEvent.stopReason` (2026-12-01, below). The rules for each call and field
are in the contract's doc comments. Firmware references are `app/runtime/play_queue.c` and `app/runtime/player.c`.

### Done

The contract PR, and on iOS the engine package (items 1 to 7, 9 and 10 below).

| | Android | iOS |
| --- | --- | --- |
| `insert`, `remove`, `move`, `clear` | Media3 (as before); each drops the next round | `AudioEngine` (as before); each drops the next round |
| `removeRange` (#215, Clear Queue) | `removeMediaItems`: the current entry, outside the range, plays on untouched | `items.removeSubrange`; what follows the current entry is scheduled again (below) |
| edit guard (#215: `expectedItemId`, `expectedRound`) | refused with `stale-queue` unless the current media item and the round are the expected ones | the same, after `settle()` takes in a gapless join that has happened |
| an edit that changes the next entry | Media3 re-seeks the current entry to where it is when the renderer was already reading the next one; otherwise nothing touches it | the pre-scheduled next segment cannot be withdrawn: the current track is scheduled again from the frame the node has rendered (`rescheduleCurrent`: one render cycle's wait to read it exactly), not from a position in ms |
| `getQueue` | from the controller's items; `trackId` rides in the metadata extras | from the engine |
| `EngineItem.trackId` | kept in the item's metadata extras | kept with the item |
| `setRepeatMode` | stored in the plugin and reported in events, **not applied** | applied: repeat one and repeat all (items 1 and 2 below) |
| `setNextRound` | checked (round 0 only, else `stale-round`; the queue's ids, each once, else `bad-round`) and stored, **not applied** | the same, against the engine's round; used at the wrap |
| `skipToPrevious` | Media3's `maxSeekToPreviousPositionMs` = 3999: back before 4.0 s, restart from 4.0 s | `floor(position s) > 3` restarts; the first entry always restarts |
| `skipsUnplayable` | false: the Dart player's interim skip acts | true: the engine applies the rule (item 9) |
| `setGapless` | stored, **not applied** (always gapless where Media3 can be) | applied: off loads the next entry when the current one finishes (item 4) |
| `startCount` | counted in the plugin: every media item transition the controller sees, plus the plugin's own restarts (Previous restart, `skipTo` the current entry, play after the end or after an error). Starts again at 0 with each new Flutter engine: a drop is never a start | counted in the engine on every start (new queue, skip, Next, Previous move or restart, gapless or loaded advance, insert into an empty queue, removing the current entry, play after the end or an error, a repeat-one restart, a wrap, an unplayable skip); not on seeks or reschedules |
| `round` | always 0 (no wrap yet) | counts the wraps (item 2) |
| `output` | `route: unknown`, nothing else | route, name and achieved rate; no bit depth (items 5 and 6) |
| `startPcmCapture`, `stopPcmCapture` | `unimplemented` in a debuggable app, `unavailable` otherwise; stop returns null | the capture under `#if DEBUG` (item 7), `unavailable` otherwise |
| Seam | `NeupodRenderersFactory.kt` builds the service's renderers (Media3's defaults today) | `TrackSource` protocol, `AVAudioFileSource`, `TrackSources.open` |

### The stop reason (2026-12-01)

`EngineEvent.stopReason` says why the engine is `idle` with a queue and no error: `nextAtEnd` (Next on the last entry,
repeat off or one, from any path) or `stop` (a plain Stop, Android only). It is null at every other time, and any
start, play, new queue or `clear` drops it. After a plain Stop, Next behaves exactly as when not stopped: it moves on,
and on the last entry gives `nextAtEnd`. The queue controller ends the queue on `nextAtEnd`, as the firmware's
`player_next` does at `PQ_END`, and keeps it on `stop` (decision 0014, "Ended versus idle").

What is covered:
- The app running, or Android's service alive with the app gone: `stopReason` is a state, so the controller reads it
  on the next event, or at launch in the queue it adopts.
- The process killed in between (a Bluetooth Next with no Flutter engine, then the process gone):
  `EngineQueue.endedQueueId` is kept on disk (SharedPreferences with `commit()` on Android, UserDefaults on iOS). The
  resume record keeps the id the engine knew its queue by; a launch that finds no queue but a matching id clears the
  record, then the engine. A different id is stale: only the engine's copy goes, and the record is restored. The id
  goes with any new queue, an insert into an empty queue, `clear`, the removal of the current entry, or a start of
  that queue again.

Android's session keeps the available commands it is told in `onAvailableCommandsChanged`, so `NeupodPlayer` wraps
each listener in a proxy that gives the engine's own set (Next on the last entry included). The proxy finds that
method by its parameter type, and `consumer-rules.pro` keeps its name in release builds.

No controller is offered speed and pitch, the player's volume, or setting the device volume
(`NeupodPlayer.NO_PROCESSING_COMMANDS`): the engine leaves them out of its set, the session's `onConnectAsync` takes
them from every controller, and the engine's speed, pitch and volume setters do nothing. The volume keys still work:
the session plays locally, so the platform adjusts the system's stream (owner decision 10).

Tested in `playback_contract_test.dart` (both engines: the app's Next, the reason and `endedQueueId`),
`playback_android_engine_test.dart` (a media key's Next and Stop, a controller's Next and stop, Next after Stop mid-queue
and on the last entry, the removal of the current entry after Next at the end, and a controller's and the platform
session's speed and volume refused) and `playback_ios_engine_test.dart` (the remote command's Next). The process dying is covered
by the queue controller's unit tests and `EndedQueueTest` (the marker read back from the same preferences), not by an
integration test that kills the process.

### Android engine: what it does now (#191)

The rules live in `NeupodPlayer.kt`, a `ForwardingPlayer` the session wraps, so the app, the lock screen, the
notification and Bluetooth follow them, and a new Flutter engine's plugin reads them back from the service. The plugin
keeps a MediaController connected (which keeps the service bound, and reconnects if the service is recreated) and
calls the engine directly.

| | Android |
| --- | --- |
| Modes and counters | repeat, gapless, the next round, `round` and `startCount` in the service; the plugin keeps none |
| Repeat one / all | Media3's own repeat modes. A next round: while the last entry plays, the ExoPlayer's shuffle order (`RoundShuffleOrder`) makes the round's first entry follow it, so the wrap is gapless; the queue is reordered and `round` counted at the transition, never before. A round that arrives after the player moved on is dropped (the wrap keeps the queue's order) |
| Next on the last entry | wraps (repeat all) or stops `idle`, queue and index kept, `stopReason: nextAtEnd`; Next is offered whenever there is a queue |
| Stop | the session's `stop` (a Stop key, a car's or a watch's controller) stops `idle`, queue and index kept, `stopReason: stop` |
| Previous | 3999 ms boundary; the first entry restarts, never wraps, from any controller |
| Gapless off | pause at each end, then seek on and play |
| `startCount` | every media item transition (REPEAT too), the app's restarts (`skipTo` the current entry, Previous's restart from any controller, Play after the end or an error); another controller's seek to 0 is a seek |
| Unplayable entries | the firmware's rule, `skipsUnplayable: true`; an entry Media3 failed to load ahead is reached at the current one's end; the lap count resets when sound starts, not on READY |
| `output` | route: `getAudioDevicesForAttributes` on API 33+, inferred on 29-32 (newest external output, hearing aid before A2DP); rate and depth: the AudioTrack's |
| Audio sink | float output on: 24-bit FLAC and ALAC reach the AudioTrack whole |
| Lossy delay and padding | trimmed by the sink as the file declares (`NeupodExtractorsFactory.kt`). Ogg Vorbis and Opus: `OggGaplessExtractor` reads the stream's head and tail before playing (the header pages and the first audio page; the last pages, from up to 1 MB before the end) and sets the Format's end padding (and, for Vorbis, a start trim if the first granule declares one); Media3's OggExtractor sets neither. MP3: `Mp3GaplessExtractor` attaches the LAME header's own delay and padding to the Format, and the renderer (`Mp3AwareAudioRenderer`) gives them to the sink when the decoder is `c2.android.mp3.decoder` or `OMX.google.mp3.decoder`, which remove their 529-sample decoder delay themselves (Media3 assumes a decoder does not); those two are preferred for MP3, and any other decoder gets Mp3Extractor's values (decision 0018). AAC: Media3's iTunSMPB handling as it is |
| PCM capture | debug build only (`src/debug`, `DebugTools`): a TeeAudioProcessor for 16-bit PCM, the sink's input for high-resolution PCM, with the delay and padding the Format declares dropped by Media3's trimming rules (`DirectTrim`), as the sink drops them. `dropouts` is always empty: the capture is taken before the AudioTrack, where an underrun takes nothing out |

Known limits:
- Bit-perfect output: Android 10-13 resample in the system mixer. Asking the mixer for the track's format on a USB DAC
  (Android 14's preferred mixer attributes) is deferred to a trial on a real DAC (decision 0001, check 5).
- 32-bit integer PCM becomes float in the sink and loses its low bits; the capture is taken before that conversion and
  does not show it. 24-bit is exact.
- Measured on the API 29 and 36 emulators before the lossy trim (#191): MP3 dropped the source's first 529 frames and
  played 529 frames of padding at the end (Media3's LAME delay counts the decoder delay the platform decoder has already
  removed; the alignment window peaked at a false lag of -2 with correlation 0.93), Vorbis and Opus kept their end padding (44608 and 48648 frames for
  44100 and 48000), and the Vorbis join landed 355 frames late. With it, all four lossy formats decode to the source's
  exact length at lag 0, and every gapless join is at frame offset 0.
- MP3 is corrected only on `c2.android.mp3.decoder` and `OMX.google.mp3.decoder` (decision 0018; a debug build logs
  the decoder chosen). On a phone without them, MP3 plays with Mp3Extractor's values: right for a decoder that keeps
  its 529-sample delay, 529 frames off for one that strips it. Left as Mp3Extractor gives them, and so still 529
  frames off on the software decoder: MP3s whose gapless
  values come from an iTunSMPB comment, a VBRI header, or a Xing header from another encoder than LAME or FFmpeg; and
  a file with junk before its first frame (the LAME header is looked for right after the ID3 tag).
- Opus seeks (measured on the API 29 emulator, not yet fixed or covered by a test): Media3's Ogg seek turns the
  time into a granule without the pre-skip, so starting `opus_48k_st.opus` at 500 ms gave the source from frame 23688,
  312 frames (the pre-skip) before frame 24000, stamped 500 ms. It also feeds no pre-roll: the platform decoder gets
  the 80 ms seek pre-roll (3840 samples) as initialization data and, per its source (AOSP C2SoftOpusDec), drops that
  many samples after a flush, so an in-place seek can lose them. Lengths and joins are not affected.
- The end of the queue: Media3's sink trims the end padding at a gapless join, but after the last entry its
  TrimmingAudioProcessor lets the held-back padding play (some milliseconds of the codec's padding, near silence), by
  Media3's code. The same for every lossy format.
- A debug build's sink has the capture's TeeAudioProcessor (a pass-through) and a ForwardingAudioSink around it; a
  release build's sink is the plain DefaultAudioSink with float output.

### iOS engine package: fill in

Items 1 to 7, 9 and 10 are built (`AudioEngine.swift`, `RouteMonitor.swift`, `PcmCapture.swift`); item 8 is still to
do.

1. **Repeat one** (built). An entry that ends by itself starts again from the top and counts a start. `scheduleNext`
   pre-schedules a fresh source of the same entry from frame 0, so the repeat is gapless. Next, Previous and `skipTo`
   still move.
2. **Repeat all** (built). At the end of the last entry the queue wraps. If there is a `nextRound`, `items` are
   reordered to it and the round is used up. Then `round` goes up by one, index 0 plays and a start is counted. The
   wrap's first entry is pre-scheduled, so the wrap is gapless. Next on the last entry wraps too.
3. **Next on the last entry with repeat off or one** (built) stops, as the firmware's `player_next` does: status
   `idle`, the queue and the index kept, no error, the play intent dropped, `stopReason: nextAtEnd`. Play then starts
   the last entry again. `NowPlaying` enables `nextTrackCommand` whenever there is a queue, on the last entry too, so
   the lock screen's, a headset's and Bluetooth's Next reach this. iOS registers no stop command, so `stopReason: stop`
   never occurs on iOS.
4. **Gapless off** (built). Nothing is pre-scheduled. The next entry is loaded when the current one finishes (an
   ordinary stop and start).
5. **Output route** (built, `RouteMonitor.swift`). The first of `AVAudioSession.currentRoute.outputs` maps to
   `EngineRoute`:
   - `builtInSpeaker` and `builtInReceiver` → `speaker`
   - `headphones` → `wiredHeadphones`
   - `lineOut` → `lineOut`
   - `usbAudio` → `usb`
   - `HDMI` and `displayPort` → `hdmi`
   - `bluetoothA2DP`, `bluetoothLE` and `bluetoothHFP` → `bluetooth`
   - `airPlay` → `wireless`
   - `carAudio` → `car`
   - anything else → `other`

   The name is the port's `portName`. Every `routeChangeNotification` and engine configuration change sends an event.
6. **Achieved rate** (built). `output.sampleRate` is `AVAudioSession.sampleRate`, reported only while the session is
   active (not after an interruption or the end, which deactivate it). `bitDepth` is always null: iOS does not report
   the output's depth. The preferred-rate hint is unchanged.
7. **PCM capture** (built, `PcmCapture.swift`, `#if DEBUG`).
   - A tap on the player node writes float32 WAV to the path, for at most `maxDurationMs`. A later track in another
     format is converted to the first one's.
   - Marks: the current entry at frame 0, and each scheduled segment's `timelineStart` mapped through the node's
     timeline, so a gapless join's mark is exact.
   - The tap block never calls the engine or the node: `AVAudioEngine.stop()` waits for a running tap block while
     holding the engine's lock, and `playerTime(forNodeTime:)` takes that lock.
   - While a capture runs, the end of the queue leaves the engine running. `stopPcmCapture` waits (at most 1 s) for
     two more tap buffers so the tail is written, stops the engine, removes the tap and returns the `PcmCapture`.
     A capture started with `holdAtEnd: false` (kept only for its dropouts, under a play timed by the clock) does not
     hold the engine: the end of the queue stops it and deactivates the session before `ended`, as without a capture.
     Android ignores the flag.
   - Only into the app's temporary folder; any other path is refused.
   - Dropouts (`PcmCapture.dropouts`): a render notify on the output unit compares each cycle's sample time with the
     end of the one before. A jump forward is an overload that skipped a cycle (the simulator logs `IOWorkLoop:
     skipping cycle due to overload`); the player's timeline moves on through it, so the tap holds silence where that
     stretch should be. Placed in the file by host time, at the end of the cycle before it. The unit's running state
     is watched, so a stop and start (a reconnect for another format) is not a break, and a jump back (the output's
     time starting again) is taken as a restart, not a dropout.
   - A second debug hook, `debugEngine(action)` (iOS only): `configurationChange` stops the engine under the node
     as a route or hardware-format change does, then posts the configuration change once the node's completions
     have reached the main thread; `stopOnly` stops it with no notification; `earlyCompletion` delivers the current
     segment's completion while it plays; `freezeNode` pins the engine's reading of the node's time (a fake: no public
     API stops a node's time while it says it plays), then does the same; `failNextStart` makes the next start of
     the output throw (cleared by `clear`); `mediaServicesReset` posts that notification; `ioBuffer:<seconds>` sets
     the session's IO buffer (0.093 is what iOS uses locked in the background) and says what was preferred before.
     Tested in `engine_interrupt_ios_test.dart` (decision 0015). `remote:<command>` (`next`, `previous`, `play`,
     `pause`, `togglePlayPause`) runs the handler `NowPlaying` registered with `MPRemoteCommandCenter`, only while the
     command is enabled, as the system would.
8. **Ogg** (built, owner decision 5, decision 0015): `OggTrackSource.swift` decodes with vorbisfile and opusfile
   (vendored under `Sources/Xiph*` by `scripts/app/vendor_xiph.sh`) into a ring of buffers scheduled with
   `scheduleBuffer`, refilled as each is played. `TrackSources.open` chooses it by content (`OggS` and the codec
   header), before AVAudioFile. Swift Package Manager only: the CocoaPods podspec does not build the Xiph targets.
9. **Unplayable entries** (built: the firmware's rule, in the doc comment of `EngineEvent.errorMessage`).
   - The engine keeps a flag for how the current entry was reached: by itself (the end of a track, an advance, a wrap,
     a skip) or by a command (`setQueue`, `skipTo`, Next, Previous, play, an edit).
   - An entry reached by itself that fails to open is skipped with Next's move: the next entry, or under repeat all
     the wrap, never repeat one's restart. Skips are counted: without repeat all, only while a later entry follows;
     under repeat all, at most the queue's length in a row. The count is reset when an entry opens. Each skip counts a
     start.
   - An entry reached by a command that fails stays failed, with the error. A seek on it is refused. The engine stops
     and the session is deactivated until a retry or a skip.
   - A mode change or a queue edit checks a failed entry again, as the firmware's poll does: repeat all set on a
     failed last entry wraps past it.
   - `skipsUnplayable: true`.
10. **Previous on the first entry** (built) restarts and never wraps, also under repeat all.
11. **The system stopping the engine** (built). A segment's completion is a stop, not its end, only when the engine
    is not running or the node has no render time: the position is held, `needsReload` set, and the configuration
    change reloads from there, or the engine itself after 0.5 s if none comes. A running node whose sample time is
    short of the end has played the data but not yet counted it (its time moves once per render cycle, up to 93 ms):
    the engine looks again once the rest should have rendered, at most 0.25 s later; a time that has stood still for
    0.2 s is a stop. If the fallback reload cannot start the output, it keeps the play intent and `needsReload`,
    shows no error, and retries once 1.5 s later. A media services reset builds a new engine and node
    and reloads where it was, playing on or staying paused. Scheduled sources are cancelled before the node is
    stopped (`TrackSource.cancel`), so an Ogg feed stops decoding at once.

Also built: every command and queue edit first settles a gapless join the node has already made (the firmware's
`service()` at the top of `player_next`, `player_prev` and `player_seek`). The completion callback reaches the main
actor a little after the next entry is sounding, and a command in that gap must not act on the entry that has ended.

### Android engine package: fill in (done in #191; item 9 in #188)

1. **Move the modes and the counter into the service**, with session custom commands, or a `ForwardingPlayer` in
   `PlaybackService` that reports through the session extras. This is so the lock screen, Bluetooth, and a service
   left running with no Flutter engine all follow them, and a new plugin instance reads them back. The modes are
   `repeatMode`, `gapless`, `nextRound`, `round` and `startCount`. The plugin's stored copies then go.
2. **Repeat one and repeat all.**
   - Repeat one: Media3's `REPEAT_MODE_ONE` already repeats only automatic advances, and Next still moves. Check that
     against the firmware rule.
   - Repeat all without a next round: `REPEAT_MODE_ALL`.
   - Repeat all with a next round: while the last entry plays, move the round's first entry to index 0 so that it is
     pre-buffered and the wrap is gapless. At the wrap, reorder the rest to the round, add one to `round`, and use the
     round up.
   - **That early move must not be visible** before `round` changes. Until the wrap, the service keeps the logical
     order, the one the Dart mirror has:
     - `getQueue`, the event's `index`, `itemId` and `queueLength`, and the session's queue all report the logical
       order;
     - `insert`, `remove`, `move` and `skipTo` indexes are logical, and the service maps them to the player's order;
     - an edit drops the next round, and the moved entry goes back to its logical place.

     The wrap event (with the new `round`) is the first to show the new order. If that mapping proves too fragile,
     skip the early move instead: reorder at the wrap itself, and accept a possible gap at the wrap, measured by the
     join test. Do not report the move early.
   - Report the mode the session actually has, including changes from a Bluetooth or system control.
3. **Next on the last entry with repeat off** stops: `idle`, the queue kept, no error.
4. **Gapless off.** Move on with an ordinary stop and start: for example, `setPauseAtEndOfMediaItems(true)`, then seek
   to the next entry and play.
5. **Start count.**
   - Count in the service: every media item transition, including `REPEAT`.
   - Also count a restart of the same item from any controller: Previous from 4.0 s and `seekTo` the current item at 0,
     from the lock screen as well. A `ForwardingPlayer` can do both.
   - Keep the count in the service, so that it no longer starts again at 0 with each new Flutter engine.
   - A route-change re-prepare is not a start.
6. **Output route.**
   - API 33 and later: `AudioManager.getDevicesForAttributes(USAGE_MEDIA)`.
   - API 29 to 32: `AudioDeviceCallback` plus the wired and A2DP checks, as an approximation (decision 0002).
   - Map the device types to `EngineRoute`. The name is `productName`.
7. **Achieved rate and depth.** `AnalyticsListener.onAudioTrackInitialized` (`AudioSink.AudioTrackConfig`: sample rate,
   encoding → bit depth). On Android 14 and later, with a USB DAC, also report what `setPreferredMixerAttributes`
   achieved.
8. **PCM capture.** Add a `TeeAudioProcessor` with a `WavFileAudioBufferSink`-style sink in
   `NeupodRenderersFactory.buildAudioSink`, only when the app is debuggable. Record the marks from media item
   transitions and the frames written.
9. **ALAC.** Done (decision 0016): `AlacAudioRenderer` in `NeupodRenderersFactory.buildAudioRenderers`, ahead of the
   MediaCodec renderer. 24-bit ALAC and FLAC reach the output intact only with float output in `buildAudioSink`
   (decision 0014's seam; not yet a numbered item above): without it `DefaultAudioSink` cuts them to 16-bit.
10. **Unplayable entries.** Apply the same rule as iOS item 9, in the service, so it also holds with no Flutter
    engine:
    - It replaces the Dart skip and `ErrorRecovery.kt`'s re-prepare for automatic advances.
    - Keep `ErrorRecovery.kt`'s case: an error from a track other than the current one.
    - Report `skipsUnplayable: true`.
11. **Previous on the first entry** restarts and never wraps. Media3's `seekToPrevious` under `REPEAT_MODE_ALL` would
    go to the last item: override it in the `ForwardingPlayer`, for the lock screen and Bluetooth too. Keep
    `maxSeekToPreviousPositionMs` at 3999, the firmware's 4.0 s.

### Dart side: fill in (not in this package)

- **Queue controller** (the `play_queue.c` port):
  - set the repeat mode;
  - under shuffle and repeat all, give `Player.setNextRound` the next round: a new shuffle that never opens with the
    entry that just ended. Give it again after every queue edit and every time `PlayerState.round` moves. It returns
    false when the round has moved on: then give the next one;
  - set gapless from Settings.
- **Play counts** (decision 0011's known gap): `PlayCounter` should treat a change of `PlayerState.startCount` as a new
  track start.
- **Resume:** on Android, `Player.adoptQueue` when the service still holds a queue.
- **Unplayable entries:** `NeupodPlayer`'s interim skip acts only while an engine reports `skipsUnplayable: false`.
  Once both engines report true, remove it.
- **Now Playing:** the route icon and the achieved rate come from `PlayerState.output`.
