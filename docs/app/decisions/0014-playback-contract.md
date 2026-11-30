# 0014: The phase 4 playback contract

Status: Accepted (2026-11-30) · Owner: Architect · Builds on [0001](0001-audio-engine.md), [0002](0002-media-session.md)
and [0011](0011-ratings-and-play-counts.md)

## Context

Phase 4 (playback) has several pieces of work that run in parallel: the iOS engine, the Android engine, the Ogg decoders
on iOS, the ALAC decoder on Android, and the Dart queue controller (the port of `app/runtime/play_queue.c`). They all
meet at the engine plugin's Pigeon contract (`mobile/packages/neupod_audio/pigeon/messages.dart`) and the domain's
`Player` port. If each piece added what it needed to the contract, the generated files would be edited in parallel and
the engines would drift. So the whole contract is set once, here, before that work starts. This note covers the shape
of the contract only. Each engine package does the behaviour, from the list in the package README ("Phase 4 contract").

What the contract had to settle:

- **Queue editing** with entry ids that survive edits. The ids were `<queueId>:<index>`, which stop being unique after
  an insert.
- **Repeat and gapless decided by the engine.** The lock screen's and Bluetooth's Next, the end of a track, and
  repeat-one gapless all reach the engine with no Dart involved. On Android the Flutter engine may not even be running.
  Decision 0001 had kept repeat in Dart, and noted that repeat-one gapless would need the engine to know the mode.
- **Shuffle under repeat all.** The firmware starts a new shuffled round at each wrap, and the round never opens with
  the song that just ended when there is a choice (`pick_wrap_first`, `wrap` and `pq_peek_auto` in
  `app/runtime/play_queue.c`). Repeat one applies only to automatic advances, so Next still moves on (`pq_auto_next`).
  Gapless can be turned off, and the queue still advances (`player_gapless_enabled`, default On).
- **A start counter for play counts.** Previous after three seconds and repeat one restart the same entry. The firmware
  counts each restart as a new start (`track_id`, `begin_track` in `app/runtime/player.c`). The app could not see
  restarts (gap logged in decision 0011).
- The output route, the achieved output rate and depth, whether the queue ended or was stopped, a way to adopt a queue
  the Android service kept alive, a debug-only PCM capture for the audio tests, and file seams so that decoders can be
  added without editing the engine classes.

## Decision

**Queue.** `insert`, `remove`, `move`, `clear` (already native) are on the `Player` port as `insert`, `removeAt`,
`move` and `clear`. An entry id is `<queueId>:<n>`, where n counts every entry ever added to that queue, so an id
never repeats within a queue. `EngineItem.trackId` carries the library's track id. `getQueue()` returns an
`EngineQueue` (queue id, items, index, round, repeat, gapless), and `Player.adoptQueue()` uses it to take over a queue
the Android service kept playing. `NeupodPlayer` finds the current entry in its mirror by entry id, not by index, so an
event sent just before an edit still lands on the right entry. If an event names an entry the mirror does not have,
`NeupodPlayer` reads the queue back with `getQueue`. The index arithmetic is in `domain/playback/queue_edits.dart`,
shared with the fakes.

**Repeat** is `setRepeatMode(off | one | all)`, applied by the engine with the firmware's rules, and reported back in
every event (`EngineEvent.repeatMode`). Android's session can change it from a Bluetooth or system control.

**The next shuffled round is handed over in advance.** The shuffle order stays a Dart rule. Dart computes the order of
the *next* round ahead of time and gives it to the engine with `setNextRound(itemIds)`: every entry id once, the first
opening the round. At the wrap, the engine reorders its queue to that order, plays from index 0 (gaplessly where it
can, since it knows the next entry in advance), adds one to `EngineEvent.round`, and the order is used up. A null order,
or none given, wraps in the same order, which is shuffle off. Any queue edit drops the order on both sides, and Dart
then gives a new one. When `NeupodPlayer` sees `round` change, it applies the order it gave, then checks that the
event's entry is at the event's index. If it is not (for example, the wrap happened before the order arrived), it reads
the queue back. So a wrap never waits on Dart, even from the lock screen with no Flutter engine, and the firmware's
rules stay in one Dart port. After a wrap, the queue controller gives the order for the round after.

**Gapless** is `setGapless(on)`, default On. Off still moves to the next entry by itself, with an ordinary stop and
start.

**Events.**
- `startCount` goes up by one each time an entry starts from its top or is loaded to play. That includes a new entry, a
  wrap, a resume at a saved position, Previous after three seconds, repeat one, and Play after the end. It does not go
  up on a seek, on pause or play, or when the engine reschedules after a route change. Only changes matter: a new engine
  may start counting from any number. `PlayerState.startCount` carries it.
- `round` counts the wraps.
- `output` is an `EngineOutput`: route, name, sample rate and bit depth, where the rate and depth are what the
  platform reports for the output, never a bit-perfect claim. The route is one of `unknown`, `speaker`,
  `wiredHeadphones`, `lineOut`, `usb`, `hdmi`, `bluetooth`, `wireless` (AirPlay and other network outputs), `car`,
  `hearingAid` or `other`. That covers every iOS port type and Android device type with room to spare. The icon rule
  (owner decision 13) maps these to the device's icons: no icon for the speaker, the jack plug for wired outputs, the
  external-speaker icon for wireless outputs.
- **Ended versus idle:** `ended` means the last entry played out by itself, with repeat off. The queue and the index
  are kept, so play counting sees the firmware's `PLAYER_ENDED` and the UI can offer Play again. `idle` with the queue
  kept and no error means a command stopped playback at the end, which is the firmware's Next on the last track. The
  engine never empties a queue on its own. Dart decides when Now Playing goes idle.

**PCM capture** (debug builds only) is `startPcmCapture(path, maxDurationMs)` and `stopPcmCapture() -> PcmCapture?`.
It writes a WAV file of the engine's own rendered PCM (decoded, before the system mixer) to a path the test supplies.
The result has the file's format and a mark (entry id and frame) where each entry's audio starts, so a gapless join
test can find the join without guessing. On iOS it is compiled out of release builds (`#if DEBUG`). On Android it is
inert unless the app is debuggable. In a release Dart build, `NeupodAudio` throws before it reaches the engine.

**Seams.**
- iOS: `TrackSource.swift`, a `TrackSource` protocol (processing format, length, file format, schedule on the node)
  with `AVAudioFileSource` for the system formats, and `TrackSources.open`, the one place that chooses a source. The
  engine now plays sources, not `AVAudioFile`s. An Ogg/Opus source goes in its own file, plus one line in
  `TrackSources.open`.
- Android: `NeupodRenderersFactory.kt` (a `DefaultRenderersFactory`) builds the service's renderers. The ALAC renderer
  is added in `buildAudioRenderers`, and float or 24-bit output and the PCM capture go in `buildAudioSink`.

**This PR's native side** implements queue editing, `getQueue`, storing and reporting the modes, checking the next
round, and the start counter. The rest are stubs that keep today's behaviour: repeat, gapless and the next round are
stored but not applied, the route is `unknown`, and PCM capture answers `unimplemented` in debug builds. The engine
packages fill these in.

## Alternatives considered

- **Keep repeat in Dart, and have the engine ask Dart at each track end.** Rejected: the lock screen, Bluetooth and the
  end of a track reach the engine with no Dart, and on Android the service plays on with no Flutter engine at all.
  Asking Dart at the join also costs the gapless join.
- **Port the shuffle to Kotlin and Swift, so the engine can make its own rounds.** Rejected: that would be three copies
  of the firmware's rule (C, Dart and native), two of them without the vector tests against the compiled C that the
  Dart port gets (constitution II).
- **Have the engine wrap in the same order, and Dart reorder afterwards with `setQueue`.** Rejected: the first track of
  the new round would be the old round's first, which can be the song that just ended, against the firmware's rule.
  The join would also not be gapless.
- **Hand over only the next round's first entry** (`wrap_first`, as `pq_peek_auto` does). Rejected: after the wrap the
  engine needs the whole order, because the lock screen's Next must work at once.
- **Entry ids as indexes, or as track ids.** Indexes change with every edit, and the same track can be queued twice.
  Kept `<queueId>:<n>`, now with n never reused.
- **A separate "stop reason" field for ended versus idle.** Rejected as redundant: the status, the kept queue and the
  error together say it. The rule is now written down on the enum.
- **PCM capture by recording the device's output (a loopback).** Rejected: not possible on iOS, and on Android it would
  record the system mixer's resampled output, not the engine's.

## Sources

- Firmware (read only): `app/runtime/play_queue.c` (`pq_next`, `pq_auto_next`, `pq_prev`, `pq_peek_auto`, `pq_commit`,
  `wrap`, `pick_wrap_first`), `app/include/play_queue.h`, `app/runtime/player.c` (`player_gapless_enabled`,
  `begin_track`, `apply_next`, `track_over`, `player_next`, `go_idle`).
- Media3 1.11.1: `DefaultRenderersFactory.buildAudioRenderers` and `buildAudioSink` (checked against the 1.11.1
  artefact); `Player.EVENT_MEDIA_ITEM_TRANSITION`.
- Apple: `AVAudioPlayerNode.scheduleSegment` and `scheduleBuffer`; `AVAudioSession.Port`.
