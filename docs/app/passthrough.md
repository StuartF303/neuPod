# Sample-rate passthrough and no processing: what each platform allows

Status: measured on the simulator and the emulator, 2026-12-01 · Owner: Audio engineer · PROGRESS.md phase 4,
"No resampling or processing in the app; sample-rate passthrough". Builds on [0001](decisions/0001-audio-engine.md)
(its passthrough risks and spike checks 5 and 6), [0014](decisions/0014-playback-contract.md) (`EngineOutput`) and
[0016](decisions/0016-android-alac-flac.md) (float output on Android).

The spec (README, Playback): "No resampling or processing in the app. Where the platform lets the app pass the file's
sample rate through to an external DAC, do so and say what was achieved in the format line; do not claim bit-perfect
output that has not been measured." Owner decision 8: passthrough is "best effort and reported, never claimed".
Constitution V: "Audio is decoded once, and resampled only when the output requires it."

This note makes no new choice. It records what the app does, what each platform does after it, and what the engines
report, and it lists the device checks still to run.

## In one paragraph

The app decodes each file once, at the file's own rate, and hands the platform the decoded samples with no
resampling, no EQ, no volume scaling, no dither and no effects. On **Android** the engine opens its `AudioTrack` at the
file's rate (measured on the emulator for 44.1, 48, 96 and 192 kHz) and as 32-bit float (16-bit FLAC included, which
float holds exactly), so no bit is cut. **16-bit integer PCM (16-bit WAV, 16-bit ALAC) was not measured**; by Media3's
code it goes as 16-bit integer. The system mixer then converts to the output's rate and format (48 kHz and 16-bit on
the emulator; the Pixel 7's speaker outputs are configured for 48 kHz in an idle policy dump, unconfirmed until device
check a1) unless a USB DAC is set up for it on Android 14 and later, which the app does not do yet. On **iOS** the engine asks
for the file's rate as a hint; the hardware decides, and iOS's own output path converts to whatever rate the hardware
runs at. Neither platform lets an app pass a file through untouched over Bluetooth or AirPlay. The Now Playing format
line shows the file's format (`FLAC 24/96`), not what the output achieved; the achieved rate is in `EngineOutput` but
not on screen yet (see Findings).

## 1. No processing in the app: the audit

Read on 2026-12-01 at `main` 64bb87f; line numbers checked again after merging `main` at ba4c736 (#196, #202). Paths
are under `mobile/packages/neupod_audio/`.

### iOS (`ios/neupod_audio/Sources/neupod_audio/`)

The signal path is one `AVAudioPlayerNode` into `AVAudioEngine`'s main mixer, then the engine's output node.

| Stage | Where | What happens to the samples |
| --- | --- | --- |
| Decode, system formats | `TrackSource.swift:73` (`processingFormat`), `:100-110` (`scheduleSegment`) | `AVAudioFile` decodes FLAC, ALAC, MP3, AAC and WAV to its processing format: 32-bit float, non-interleaved, **at the file's rate and channel count**. Integer to float is exact for 16- and 24-bit samples. No rate change. |
| Decode, Ogg | `OggTrackSource.swift:53-54` | The bundled Xiph decoders produce float at the stream's rate (Vorbis: the file's rate; Opus: 48 kHz, which is Opus's own decode rate, not a resample). |
| Node to mixer | `AudioEngine.swift:1089-1094` (`connect`) | The node is connected to `mainMixerNode` **in the file's processing format**. The node's volume and pan are never set (defaults); nothing else is attached (`engine.attach(node)` only, `:172` and `:1288`): no EQ, time-pitch, varispeed or reverb unit. |
| Mixer to output | implicit (AVAudioEngine) | The mixer's output follows the output node's (hardware) format: Apple: "By default, the mixer's output format (sample rate and channel count) tracks the format of the output node" ([mainMixerNode][apple-mainmixer]). The mixer "accepts input at any sample rate and efficiently combines sample rate conversions" ([AVAudioMixerNode][apple-mixer]). So **when the file's rate differs from the hardware's, the conversion happens here**, in Apple's mixer, because the hardware did not take the rate asked for. The mixer's `outputVolume` is never set by the app. |
| Rate hint | `AudioEngine.swift:1098-1101` | `setPreferredSampleRate(file rate)` on every format change. A hint: "the actual … sample rate may be different once the AVAudioSession has been activated" ([QA1631][apple-qa1631]). |
| Session | `AudioEngine.swift:1144-1152` | Category `.playback`, mode `.default`, policy `.longFormAudio`. No preferred IO format, no `setPreferredOutputNumberOfChannels`. |
| Debug only | `PcmCapture.swift` (whole file `#if DEBUG`), `AudioEngine.swift:368-374` (`ioBuffer:` debug action) | The capture is a tap that copies what the node renders; it does not alter the path. Compiled out of release builds. |
| What is reported | `RouteMonitor.swift:18-29` | `EngineOutput.sampleRate` = `AVAudioSession.sampleRate` while the session is active (the hardware's rate, not the request). `bitDepth` is always null: iOS does not expose the output's depth. |

**Why the conversion is outside the app's control.** On iOS an app cannot open the hardware at a rate of its choosing;
it can only ask. When the answer differs, something must convert, and in AVAudioEngine that is the mixer (or, with no
mixer, the output unit's own converter). Removing the mixer would not avoid the conversion, only move it. The app's
part is to ask for the file's rate every time the rate changes, which it does.

**Not app processing, but worth knowing.** Session mode `.default` leaves the system its usual output processing.
Apple's `.measurement` mode is for apps "that need to minimize the amount of system-supplied signal processing to input
and output signals" and may be used with `.playback` ([measurement][apple-measurement]). What it changes on a phone's
speaker or a DAC is not documented; it is a device-check candidate (below), not a change to make blind. Spatial Audio,
Headphone Accommodations and similar are the user's system settings, applied after the app.

### Android (`android/src/main/kotlin/net/stuartfraser/neupod/neupod_audio/`)

The path is Media3 ExoPlayer: extractor, decoder renderer, `DefaultAudioSink`, one `AudioTrack`, then the system mixer
(AudioFlinger).

| Stage | Where | What happens to the samples |
| --- | --- | --- |
| Extract | `NeupodExtractorsFactory.kt` (#196) | Ogg and MP3 extractors wrapped so lossy tracks start and end where the file declares (the codec's priming and padding are dropped, for gapless). Whole samples are trimmed at the ends; none are changed. |
| Decode | `NeupodRenderersFactory.kt:28-52`, `AlacAudioRenderer.kt`, `AlacDecoder.kt` | ALAC through Apple's decoder (integer PCM at the file's rate and depth); everything else through the platform's MediaCodec decoders. With float output on, Media3 asks MediaCodec for float (`KEY_PCM_ENCODING`) on API 24+ ([MediaCodecAudioRenderer at 1.11.1][m3-mcar]); float holds 16- and 24-bit samples exactly. |
| Audio sink | `NeupodRenderersFactory.kt:61-68` | `DefaultAudioSink` with `setEnableFloatOutput(true)`. For high-resolution input (24/32-bit integer or float, which is everything MediaCodec decodes here, measured below) Media3 then skips its whole processing chain and adds only the to-float conversion: "Audio processing (for example, speed adjustment) will not be available when float output is in use" ([DefaultAudioSink at 1.11.1][m3-sink]). For 16-bit integer input (16-bit WAV, and 16-bit ALAC from Apple's decoder) the chain stays, but at speed 1.0 and pitch 1.0 Sonic is inactive (`SonicAudioProcessor.isActive()` is false when speed, pitch and rates are unchanged) and silence skipping is off (never enabled). |
| Speed and volume | `PlaybackService.kt:45-61`, `PlaybackService.kt:130-147`, `NeupodPlayer.kt:296-302` | No call to `setPlaybackParameters`, `setPlaybackSpeed`, `setVolume` or `setSkipSilenceEnabled` in release code; the engine's overrides of the first three (and `mute`, `unmute`) are no-ops (`NeupodPlayer.kt:310-318`). The Dart API has no such call (`pigeon/messages.dart`). Other apps' controllers cannot ask either: `NeupodPlayer` never offers speed and pitch, the player's volume or the device-volume set and adjust commands, and the session's `onConnectAsync` takes them from every controller (`NO_PROCESSING_COMMANDS`, decision 0014). Offload is never requested; Media3 uses offload only for encoded (non-PCM) output anyway ([AudioTrackAudioOutputProvider at 1.11.1][m3-output]). |
| Audio attributes | `PlaybackService.kt:47-56` | `USAGE_MEDIA`, `CONTENT_TYPE_MUSIC`, focus handled. No `setPreferredDevice`, no `setPreferredMixerAttributes` (deferred, decision 0001 check 5; `RouteMonitor.kt:34-38`). |
| Debug only | `src/debug/.../DebugTools.kt:32-35` | The capture's `TeeAudioProcessor` "passes the PCM through unchanged". The release build's sink is `builder.build()` with nothing added (`src/release/.../DebugTools.kt:23`). |
| Volume | `neupod_device` plugin, `NeupodDevicePlugin.kt:95-116` | The wheel steps `STREAM_MUSIC`, the system volume. The scaling is the mixer's (owner decision 10), as for every app. |
| What is reported | `RouteMonitor.kt:105-114` | `EngineOutput.sampleRate` and `bitDepth` are the `AudioTrack`'s, from Media3's `onAudioTrackInitialized`: what the app hands the platform, **not** what the mixer or the DAC runs at. |

**Why the conversion is outside the app.** Every `AudioTrack` on a mixed output goes through AudioFlinger's mixer,
which resamples each track to the output stream's rate and applies the system volume. AOSP: a file "encoded at 44.1
kHz … needs to be played back on an Android device supporting 48 kHz audio internally. In that case, a resampler would
be used" ([Sample rate conversion][aosp-src]); the AudioMixer is "responsible for combining multiple tracks and applying
attenuation (volume) and effects" ([terminology][aosp-terms]). The only way round it for PCM is the API 34 USB mixer
attributes (section 2).

### Findings from the audit

1. **The format line does not say what was achieved.** The spec asks the format line to "say what was achieved";
   `now_playing_format.dart:46-52` shows the stream's own format on purpose ("not what the output is doing"), and
   `EngineOutput.sampleRate` is shown nowhere. What to show (for example `FLAC 24/96 → 48`) is a UI question for the
   owner, and on Android the reported rate is the `AudioTrack`'s, not the mixer's, so a line built from it today
   would claim passthrough that did not happen (see section 3).
2. **When iOS is asked for the rate.** `connect` asks for the file's rate after connecting the node
   (`AudioEngine.swift:1093` then `:1101`). On the **first track** that is before the session is activated: the load
   connects (`:725`), then `startRendering` activates the session (`:732`, `:1123`). On a **later track with another
   rate** the session is already active, so the request reaches a running session; if the hardware changes rate, the
   engine's configuration-change handling reloads from the current frame, as for any route change. The current Apple
   page allows the request before or after activation ([setPreferredSampleRate][apple-setpref]); the archived QA1631
   prefers it while the session is inactive. The later-track case is the one to watch on the device with a DAC (check
   i3 below); nothing to change blind.

No resampling, EQ, volume scaling, dither or effect is applied by app code on either platform.

One in-app gain is left, on Android: Media3's duck multiplier, 0.2 (`VOLUME_MULTIPLIER_DUCK`,
[AudioFocusManager at 1.11.1][m3-focus] line 129), applied as the track's volume only while Media3's focus listener has
been told `AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK`. Media3 asks for focus with `willPauseWhenDucked` false for music, so on
API 26 and later (minSdk is 29) the system tells it that only when the duck comes from this app's own uid; another
app's duck (a navigation prompt, a notification sound) the system applies in its own mixer, a 0.2 volume shaper on the
track, and does not tell the app (AOSP `FocusRequester.handleFocusLoss` and `PlaybackActivityMonitor.DUCK_VSHAPE`,
android-10.0.0_r47). No other code in the app requests audio focus, so in real use a duck comes from another uid and the system applies it.
`playback_android_engine_test.dart` checks the in-app case (0.2, playing on).

## 2. What each platform allows

### iOS

| Route | What reaches the output | Who converts | Sources |
| --- | --- | --- | --- |
| Built-in speaker and receiver | The hardware's rate. Apple documents only that the iPhone 6S speaker "only support[s] a sample rate of 48kHz"; later models are not documented. Apple's lossless article says the iPhone needs "an external digital-to-analog converter to listen to songs at sample rates higher than 48 kHz". | AVAudioEngine's mixer, to the hardware rate. | [QA1631][apple-qa1631], [Apple Music lossless][apple-lossless] |
| Wired: USB-C (iPhone 15 and later) or Lightning adapter, USB DAC | The session may follow the preferred rate if the DAC supports it; not documented. iOS supports USB Audio Class 2.0 devices (Apple's accessory guidelines require UAC 2.0 or 4.0 for USB-C headsets). The Apple USB-C to 3.5 mm adapter's maximum rate is not documented by Apple. | iOS, only if the DAC refuses the rate. | [AVAudioSession.Port.usbAudio][apple-usb], [Accessory Design Guidelines][apple-adg] |
| AirPlay 2 | Not documented by Apple. | iOS. | — |
| Bluetooth | Always re-encoded: "Bluetooth connections aren't lossless." Codecs: SBC (up to 48 kHz), AAC-LC, AAC-ELD. | iOS and the codec. | [Apple Music lossless][apple-lossless], [Accessory Design Guidelines][apple-adg] §52 |

The only lever an app has is `setPreferredSampleRate`, a request whose result is read back from `sampleRate`
([setPreferredSampleRate][apple-setpref], [preferredSampleRate][apple-prefrate]). The app uses it. There is no iOS API
for bit-perfect output and none for the output's bit depth.

### Android

| Route and version | What reaches the output | Who converts | Sources |
| --- | --- | --- | --- |
| Any mixed output, API 29 to 33 | The mixer's rate, usually 48 kHz, after the system volume. | AudioFlinger's resampler (OEM-customisable). | [Sample rate conversion][aosp-src], [terminology][aosp-terms] |
| Speaker, wired jack, USB, API 34+ without mixer attributes | As above. | AudioFlinger. | as above |
| USB DAC, API 34+, with `setPreferredMixerAttributes` (default behaviour) | The mixer runs at the format the app sets (for example 96 kHz, 24-bit), so a track at that format is not resampled; the system volume and other apps' sounds still mix. Only USB devices ("Only USB devices are allowed to set preferred mixer attributes", AOSP); "mandatory for Android 14" except bit-perfect (AOSP). From the `setPreferredMixerAttributes` javadoc: "only `AudioAttributes.USAGE_MEDIA` is supported"; "The ownership of preferred mixer attributes is recognized by uid"; "Requires `Manifest.permission.MODIFY_AUDIO_SETTINGS`". | Nobody, if the track's format matches. | [AudioManager][and-am] (`setPreferredMixerAttributes`), [preferred mixer attributes][aosp-pma] |
| USB DAC, API 34+, `MIXER_BEHAVIOR_BIT_PERFECT` | "No audio mixing, volume adjustment, or audio processed effect is applied to the playback" ([improve audio playback][and-improve]). "The hardware controls the volume as the framework doesn't provide any software volume control", and the attribute is **optional** for vendors (AIDL HAL with `AUDIO_OUTPUT_FLAG_BIT_PERFECT`) ([preferred mixer attributes][aosp-pma]). | Nobody. | [AudioMixerAttributes][and-ama], [improve audio playback][and-improve], [preferred mixer attributes][aosp-pma] |
| Direct playback (API 33 `getDirectPlaybackSupport`) | "Not altered by the framework … not be resampled, volume scaled, downmixed or mixed". Media3's sink never asks for it for PCM. | — | [AudioManager][and-am], [AudioTrackAudioOutputProvider][m3-output] |
| Bluetooth A2DP | Always re-encoded: "the device routes all audio through the selected encoder" (SBC, AAC, aptX, aptX HD, LDAC; LDAC up to 990 kbps, still lossy). | The codec. | [Bluetooth services][aosp-bt], [Sony LDAC][sony-ldac] |
| Bluetooth LE Audio (API 33+) | LC3, lossy. | The codec. | [LE Audio overview][and-lea] |

**Pixel 7.** Google documents nothing for the Pixel 7 (a press report has Google confirming bit-perfect USB audio for
the Pixel 8 series, not the 7). Read from the owner's Pixel 7 (Android 17, API 37) on 2026-12-01 with `dumpsys
media.audio_policy` and `dumpsys media.audio_flinger`. **This was an idle dump, with nothing playing**: it shows how
the outputs are configured, not what happens to a track. Everything below is **unconfirmed until device check a1**
(and a2 to a4 for USB):

- every speaker and primary output thread is configured at **48 kHz**, float or 16/32-bit at the HAL (all in
  standby);
- the USB module has a `hifi_playback` mix port with **dynamic** formats, channels and rates for `USB Device Out` and
  `USB Headset Out`, flags `AUDIO_OUTPUT_FLAG_NONE` (no `BIT_PERFECT` flag) and `mixerBehaviors: 0`. Our reading,
  not confirmed: preferred mixer attributes at the DAC's own rates may be possible, bit-perfect does not appear to be
  offered. Only a real DAC can confirm it (checks a2 and a4 below);
- A2DP offers SBC, AAC and Opus; LE Audio LC3. There is no LDAC or aptX listed in the policy's encoded formats.

## 3. Measured: what the engines report

`mobile/integration_test/output_rate_test.dart` plays each fixture alone (repeat one, so it keeps playing), waits two
seconds, and reads `EngineEvent.format` and `EngineEvent.output`. It runs in both CI integration jobs. It checks what
holds on any phone:

- the stream is reported at the file's own rate and depth;
- Android: the `AudioTrack` runs at the file's rate (nothing in the app resampled) and 24-bit goes as float (32), never
  16;
- iOS: a sanity check only, a positive output rate and no depth. The rate is printed, not compared with the file's:
  the hardware chooses it, and a 44.1 kHz file on a 48 kHz-only output rightly reports 48000.

It prints one `OUTPUT_RATE` line per fixture. **These are a simulator's and an emulator's numbers, not a phone's.**

### iOS simulator (iPhone 17e, iOS 27.2, Xcode 27.2), 2026-12-01

The Mac's output device ran at 48 kHz before and after the run (`system_profiler SPAudioDataType`). Only the first five
columns were measured. The last is inferred from Apple's documentation and the Mac's rate: no conversion was observed,
neither the Mac's to 48 kHz nor the 192 to 96 kHz step in AVAudioEngine's mixer.

| Source | Stream reported | `EngineOutput` route | Output rate reported | Depth | Likely who converts (inferred, not observed) |
| --- | --- | --- | --- | --- | --- |
| FLAC 44.1/16 | `flac` 44100/16 | `speaker` ("Speaker") | 44100 | null | The simulator took the hint; the Mac converts 44.1 to 48 kHz after it. |
| WAV 48/24 | `pcm` 48000/24 | `speaker` | 48000 | null | Nobody in the simulator. |
| FLAC 96/24 | `flac` 96000/24 | `speaker` | 96000 | null | The simulator took the hint; the Mac converts to 48 kHz. |
| FLAC 192/24 | `flac` 192000/24 | `speaker` | **96000** | null | The simulator's output stops at 96 kHz, so AVAudioEngine's mixer converts 192 to 96 kHz in the app's process; the Mac then converts to 48 kHz. |

So the hint is taken on the simulator up to 96 kHz, and the report follows what the session actually ran at (the 192
kHz file shows 96000, not 192000). That is the behaviour wanted from the report. What a phone's speaker does is
another matter: Apple says the iPhone's built-in output needs an external DAC above 48 kHz, so 48000 for every file
is the likely answer on the iPhone 15 Pro (check i1).

### Android emulator (`neupod_api36`: API 36, arm64), 2026-12-01

| Source | Stream reported | `EngineOutput` route | `AudioTrack` rate | `AudioTrack` depth | Mixer thread (dumpsys) |
| --- | --- | --- | --- | --- | --- |
| FLAC 44.1/16 | `audio/flac` 44100/16 | `speaker` ("sdk_gphone64_arm64") | 44100 | 32 (float) | 48000 Hz, 16-bit |
| WAV 48/24 | `audio/raw` 48000/24 | `speaker` | 48000 | 32 (float) | 48000 Hz, 16-bit |
| FLAC 96/24 | `audio/flac` 96000/24 | `speaker` | 96000 | 32 (float) | 48000 Hz, 16-bit |
| FLAC 192/24 | `audio/flac` 192000/24 | `speaker` | 192000 | 32 (float) | 48000 Hz, 16-bit |

`dumpsys media.audio_flinger`, sampled every second during the run: the app's tracks were format `0x5` (float) at
44100, 48000, 96000 and 192000 Hz, on the speaker's mixer thread `AudioOut_D`, which ran at **48000 Hz with a 16-bit
HAL and processing format**, track gain −33 dB (the emulator's media volume). So on the emulator the app hands over
every file whole, and the system resamples it to 48 kHz, reduces it to 16 bits and scales it by the volume. The
app's report (`AudioTrack` rate and depth) says what the app did, not what the listener gets: that is why it must
not be shown as "achieved" without the mixer's side (Finding 1).

Two things the run corrected: 16-bit FLAC reaches the `AudioTrack` as float, not 16-bit integer, because Media3 asks
the MediaCodec decoder for float whatever the depth once float output is on (exact, nothing lost). 16-bit integer PCM
(16-bit WAV, 16-bit ALAC) is not in this run; by Media3's code it stays 16-bit integer.

CI runs the same file on the API 29 emulator (Android 10) and the iOS 26.5 simulator; their assertions are the ones
above, and the printed numbers are in those jobs' logs only when a test fails.

## 4. Device checks (phase 4 device check)

Owner's hands needed: the phones, a USB-C DAC if there is one, Bluetooth headphones. Each check records the
`OUTPUT_RATE` lines with the date. The test plays short tones: keep the volume low.

How to run the one file, from `mobile/`, with the route in place (`flutter devices` lists the ids):

- **iPhone:** `flutter test integration_test/output_rate_test.dart -d <iPhone id>`. The `OUTPUT_RATE` lines print in
  the terminal; if the run is made from Xcode instead (`ios/RunnerTests`), they are in Xcode's console.
- **Pixel 7:** `flutter test integration_test/output_rate_test.dart -d <Pixel serial>`, or the instrumentation form CI
  uses: `cd android && ANDROID_SERIAL=<serial> ./gradlew app:connectedDebugAndroidTest
  -Ptarget=$PWD/../integration_test/output_rate_test.dart` (run `flutter build apk --debug` once first if
  `android/gradlew` is missing). Read the lines with `adb -s <serial> logcat -d -s flutter | grep OUTPUT_RATE`.
- On a phone, a failed check is not automatically a regression: a phone may refuse a rate the emulator takes (192
  kHz has not been tried on the Pixel 7). Read the printed line first.

**iPhone 15 Pro**

- **i1, speaker.** Run the test with nothing plugged in. Expect route `speaker` and 48000 for every fixture (the
  hardware rate, whatever was asked). Record it.
- **i2, wired USB-C DAC.** Plug the DAC in, run the test. Record the rate per fixture: does the session follow 44.1,
  48, 96 and 192 (passthrough), or stay at one rate? If the DAC shows its incoming rate (many do, on a light or a
  display), record that too: it is the only check that does not trust iOS's own report. Also the Apple USB-C to 3.5 mm
  adapter if available.
- **i3, rate change between tracks.** With the DAC, play a 44.1 kHz album track then a 96 kHz one in one queue; check
  the output follows and the second track starts cleanly (decision 0001's mixed-rate risk).
- **i4, Bluetooth.** Pair headphones, run the test. Expect route `bluetooth` and one fixed rate for all fixtures.
- **i5, AirPlay** (if a receiver is at hand). Expect route `wireless`; record the rate.
- **i6, measurement mode (trial only).** Not in the app; a one-off build with mode `.measurement`, comparing the
  speaker and the DAC by ear and by the reported rate. Only if the owner wants it.

**Pixel 7**

- **a1, speaker.** Run the test. Expect the `AudioTrack` at the file's rate (as on the emulator) while `adb shell
  dumpsys media.audio_flinger` shows the speaker thread at 48000 Hz: the mixer resamples. Save the dump taken while a
  192 kHz fixture plays.
- **a2, wired USB-C DAC, no mixer attributes.** Run the test with the DAC. Expect the `AudioTrack` at the file's rate
  and the USB output thread at the HAL's default rate (dumpsys).
- **a3, Bluetooth.** Expect route `bluetooth`; the A2DP thread's rate in dumpsys; the codec in Settings, Developer
  options, Bluetooth audio codec.
- **a4, USB mixer attributes (decision 0001 check 5). Blocked** until a debug hook that calls
  `getSupportedMixerAttributes` and `setPreferredMixerAttributes` exists in the engine; the app has no way to make
  these calls today. Then, with the DAC: `AudioManager.getSupportedMixerAttributes(dac)`
  — list every entry (format, rate, channels, behaviour). If an entry matches the file (for example float or 24-bit
  at 96 kHz), set it with `setPreferredMixerAttributes`, play, and check in dumpsys that the USB thread runs at that
  rate and the track is not resampled; check what happens to 16-bit files and to other apps' sounds; clear it with
  `clearPreferredMixerAttributes` and check it is gone after the app closes. This is the trial decision 0001 deferred, and its results decide whether the engine sets mixer attributes on USB.

## Sources

All read on 2026-12-01. Apple's pages render with JavaScript; their text was read from the same pages' DocC data.

[apple-setpref]: https://developer.apple.com/documentation/avfaudio/avaudiosession/setpreferredsamplerate(_:)
[apple-prefrate]: https://developer.apple.com/documentation/avfaudio/avaudiosession/preferredsamplerate
[apple-qa1631]: https://developer.apple.com/library/archive/qa/qa1631/_index.html
[apple-mixer]: https://developer.apple.com/documentation/avfaudio/avaudiomixernode
[apple-mainmixer]: https://developer.apple.com/documentation/avfaudio/avaudioengine/mainmixernode
[apple-measurement]: https://developer.apple.com/documentation/avfaudio/avaudiosession/mode-swift.struct/measurement
[apple-usb]: https://developer.apple.com/documentation/avfaudio/avaudiosession/port/usbaudio
[apple-adg]: https://developer.apple.com/accessories/Accessory-Design-Guidelines.pdf
[apple-lossless]: https://support.apple.com/en-us/118295
[aosp-src]: https://source.android.com/docs/core/audio/src
[aosp-terms]: https://source.android.com/docs/core/audio/terminology
[aosp-pma]: https://source.android.com/docs/core/audio/preferred-mixer-attr
[aosp-bt]: https://source.android.com/docs/core/connect/bluetooth/services
[and-am]: https://developer.android.com/reference/android/media/AudioManager
[and-ama]: https://developer.android.com/reference/android/media/AudioMixerAttributes
[and-improve]: https://developer.android.com/media/platform/improve-audio-playback
[and-lea]: https://developer.android.com/develop/connectivity/bluetooth/ble-audio/overview
[m3-sink]: https://github.com/androidx/media/blob/1.11.1/libraries/exoplayer/src/main/java/androidx/media3/exoplayer/audio/DefaultAudioSink.java
[m3-mcar]: https://github.com/androidx/media/blob/1.11.1/libraries/exoplayer/src/main/java/androidx/media3/exoplayer/audio/MediaCodecAudioRenderer.java
[m3-output]: https://github.com/androidx/media/blob/1.11.1/libraries/exoplayer/src/main/java/androidx/media3/exoplayer/audio/AudioTrackAudioOutputProvider.java
[m3-focus]: https://github.com/androidx/media/blob/1.11.1/libraries/common/src/main/java/androidx/media3/common/audio/AudioFocusManager.java
[sony-ldac]: https://www.sony.co.jp/en/Products/LDAC/

- [Apple Music lossless][apple-lossless], [Accessory Design Guidelines][apple-adg], [QA1631][apple-qa1631] and the
  AVFAudio pages above.
- AOSP: [sample rate conversion][aosp-src], [terminology][aosp-terms], [preferred mixer attributes][aosp-pma],
  [Bluetooth services][aosp-bt]. Android: [AudioManager][and-am], [AudioMixerAttributes][and-ama], [improve audio
  playback][and-improve], [LE Audio][and-lea]. Media3 1.11.1 source: [DefaultAudioSink][m3-sink],
  [MediaCodecAudioRenderer][m3-mcar], [AudioTrackAudioOutputProvider][m3-output].
- Secondary, labelled as such: [Sony LDAC][sony-ldac] (vendor); Android Authority on Pixel 8 bit-perfect USB audio,
  <https://www.androidauthority.com/pixel-8-lossless-audio-update-3376171>.
