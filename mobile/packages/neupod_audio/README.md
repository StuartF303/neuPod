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

Not yet: Ogg Opus and Vorbis on iOS (bundled Xiph decoders, phase 4), ALAC on Android (Apple's decoder as a Media3
decoder, phase 4), playback resumption from the system UI, interruption resume rules, and what the phase 4 contract
below leaves to the engine packages.

## Phase 4 contract

Decision [0014](../../../docs/app/decisions/0014-playback-contract.md) set the whole contract at once, so the engine
packages fill it in without touching `pigeon/messages.dart` or the generated files. The rules for each call and field
are in the contract's doc comments. Firmware references are `app/runtime/play_queue.c` and `app/runtime/player.c`.

### Done in the contract PR

| | Android | iOS |
| --- | --- | --- |
| `insert`, `remove`, `move`, `clear` | Media3 (as before); each drops the next round | `AudioEngine` (as before); each drops the next round |
| `getQueue` | from the controller's items; `trackId` rides in the metadata extras | from the engine |
| `EngineItem.trackId` | kept in the item's metadata extras | kept with the item |
| `setRepeatMode` | stored in the plugin and reported in events, **not applied** | stored and reported, **not applied** |
| `setNextRound` | checked (the queue's ids, each once, else `bad-round`) and stored, **not applied** | the same |
| `setGapless` | stored, **not applied** (always gapless where Media3 can be) | stored, **not applied** (the next track is always pre-scheduled when it can be) |
| `startCount` | counted in the plugin: every media item transition the controller sees, plus the plugin's own restarts (Previous restart, `skipTo` the current entry, play after the end or after an error) | counted in the engine on every start (new queue, skip, Next, Previous move or restart, gapless or loaded advance, insert into an empty queue, removing the current entry, play after the end or an error); not on seeks or reschedules |
| `round` | always 0 (no wrap yet) | always 0 (no wrap yet) |
| `output` | `route: unknown`, nothing else | `route: unknown`, nothing else |
| `startPcmCapture`, `stopPcmCapture` | `unimplemented` in a debuggable app, `unavailable` otherwise; stop returns null | `unimplemented` under `#if DEBUG`, `unavailable` otherwise; stop returns null |
| Seam | `NeupodRenderersFactory.kt` builds the service's renderers (Media3's defaults today) | `TrackSource` protocol, `AVAudioFileSource`, `TrackSources.open` |

### iOS engine package: fill in

1. **Repeat one.** When an entry ends by itself, start it again from the top: count a start, and pre-schedule the same
   source from frame 0 (in `scheduleNext`) so the repeat is gapless. Next, Previous and `skipTo` still move.
2. **Repeat all.** At the end of the last entry, wrap. If there is a `nextRound`, reorder `items` to it. Then use the
   next round, add one to `round`, play index 0 and count a start. Pre-schedule the wrap's first entry so the wrap is
   gapless. Next on the last entry wraps too. `NowPlaying` enables `nextTrackCommand` on the last entry under repeat
   all.
3. **Next on the last entry with repeat off** stops, as the firmware's `player_next` does: status `idle`, the queue and
   the index kept, no error, the play intent dropped. Today it does nothing.
4. **Gapless off.** Do not pre-schedule. Load the next entry when the current one finishes (an ordinary stop and
   start).
5. **Output route.** Map `AVAudioSession.currentRoute.outputs` to `EngineRoute`:
   - `builtInSpeaker` and `builtInReceiver` → `speaker`
   - `headphones` → `wiredHeadphones`
   - `lineOut` → `lineOut`
   - `usbAudio` → `usb`
   - `HDMI` and `displayPort` → `hdmi`
   - `bluetoothA2DP`, `bluetoothLE` and `bluetoothHFP` → `bluetooth`
   - `airPlay` → `wireless`
   - `carAudio` → `car`
   - anything else → `other`

   The name is the port's `portName`. Refresh on `routeChangeNotification` and send an event.
6. **Achieved rate.** `AVAudioSession.sampleRate` after activation, as `output.sampleRate`. Leave `bitDepth` null unless
   the platform reports it. The preferred-rate hint stays as it is.
7. **PCM capture**, in its own `#if DEBUG` file:
   - Install a tap on the player node, write float32 WAV to the path, and stop after `maxDurationMs`.
   - Record a mark (entry id, frame) at the capture's start and at each segment's `timelineStart`.
   - `stopPcmCapture` removes the tap and returns the `PcmCapture`.
8. **Ogg** (owner decision 5): an `OggTrackSource` in its own file, which decodes to buffers and schedules them with
   `scheduleBuffer`. Choose it in `TrackSources.open`.

### Android engine package: fill in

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
   - Report the mode the session actually has, including changes from a Bluetooth or system control.
3. **Next on the last entry with repeat off** stops: `idle`, the queue kept, no error.
4. **Gapless off.** Move on with an ordinary stop and start: for example, `setPauseAtEndOfMediaItems(true)`, then seek
   to the next entry and play.
5. **Start count.**
   - Count in the service: every media item transition, including `REPEAT`.
   - Also count a restart of the same item from any controller: Previous after three seconds and `seekTo` the current
     item at 0, from the lock screen as well. A `ForwardingPlayer` can do both.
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
9. **ALAC.** Add the renderer in `NeupodRenderersFactory.buildAudioRenderers`, ahead of the MediaCodec renderer, from
   its own file.

### Dart side: fill in (not in this package)

- **Queue controller** (the `play_queue.c` port):
  - set the repeat mode;
  - under shuffle and repeat all, give `Player.setNextRound` the next round: a new shuffle that never opens with the
    entry that just ended. Give it again after every queue edit and every time `PlayerState.round` moves;
  - set gapless from Settings.
- **Play counts** (decision 0011's known gap): `PlayCounter` should treat a change of `PlayerState.startCount` as a new
  track start.
- **Resume:** on Android, `Player.adoptQueue` when the service still holds a queue.
- **Now Playing:** the route icon and the achieved rate come from `PlayerState.output`.
