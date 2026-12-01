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
`NeupodPlayer` reads the queue back with `getQueue`, and keeps showing the index it had until the read-back answers.
A read-back can cross one of Dart's own edits: `NeupodPlayer` counts its edits, drops a read-back taken before the
latest edit and reads again, and a read-back asked for while one is running runs after it rather than being dropped.
The index arithmetic is in `domain/playback/queue_edits.dart`, shared with the fakes.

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

An order is tied to a round: `setNextRound(afterRound, itemIds)` is taken only while the engine's round is still
`afterRound`, and is otherwise refused with `stale-round`. Without that, an order that reached the engine just after
the wrap it was meant for would be kept for the wrap after, while Dart thought it used up. `Player.setNextRound`
returns false for a stale round, and the controller gives the next round's order when it sees `PlayerState.round`
move. `NeupodPlayer` treats an order as the next round only after the engine has taken it, and drops it when the
engine refuses it (`bad-round`) or when the round or the queue changed while the call was in flight. It reads the queue
back once after every wrap, whatever it applied. `adoptQueue` clears the engine's next round (`setNextRound(round,
null)`), because an order an earlier player gave is unknown to the new one.

**A known difference from the firmware: laps with no Dart.** The firmware reshuffles every round. Here the engine
wraps into the order Dart gave. A later wrap with no new order keeps the queue's order, which is the last round
handed over. While Dart runs, the queue controller gives a new order after every wrap, so each round is shuffled anew.
Only when the Flutter engine is gone for more than one lap (Android's service playing on alone) is the same shuffled
round played again. Accepted: the alternative is a native copy of the shuffle (see Alternatives).

**Previous** follows `pq_prev`: whole seconds played count, so it restarts the track from 4.0 s (floor(position s) >
3, `PLAY_QUEUE_RESTART_S`) and goes to the previous entry before that. This is the Dart port's rule (`QueueSession`).
The spec's "after three seconds" means the same thing. On the first entry Previous always restarts and never wraps to
the last, even under repeat all. iOS compares whole seconds. Android sets Media3's `maxSeekToPreviousPositionMs` to
3999: 3.999 s goes back, 4.000 s restarts.

**Unplayable entries: the engine applies the firmware's rule** (lead decision, 30 November 2026). The rule is
`service()` in `app/runtime/player.c` (lines 412 to 424) and `QueueSession.service` in the Dart port:
- An entry the queue reached by itself fails: the end of a track, a gapless or loaded advance, a wrap, or an earlier
  skip. It is skipped with Next's move (`pq_next`), never repeat one's, so a failed entry is never retried by repeat
  one.
- Without repeat all, the skip happens only while a later entry follows. Under repeat all it wraps, for at most one lap
  of failed entries in a row (the queue's length in skips), so an all-broken queue ends in the error.
- An entry the user chose fails (setQueue, skipTo, Next, Previous, play): it is not skipped, and the error stays.
- An entry that starts playing resets the count.

The engine applies the rule, not Dart, because on Android the session may play on with no Flutter engine. Exactly one
side acts. `EngineEvent.skipsUnplayable` says which: an engine that applies the rule sets it true, and Dart then never
skips. The stubs in this PR set it false, and until they apply the rule `NeupodPlayer` keeps phase 1's interim skip
(any failed entry, once). The engine packages implement the rule and set the flag.

**Gapless** is `setGapless(on)`, default On. Off still moves to the next entry by itself, with an ordinary stop and
start. `PlayerState.gapless` shows it, read back from the engine when a queue is adopted.

**Events.**
- `startCount` goes up by one each time an entry starts from its top or is loaded to play. That includes a new entry, a
  wrap, a resume at a saved position, Previous after three seconds, repeat one, and Play after the end. It does not go
  up on a seek, on pause or play, or when the engine reschedules after a route change. Only changes matter: a new engine
  may start counting from any number. Today Android's count lives in the plugin, so it starts again at 0 with every new
  Flutter engine while the service plays on. A consumer counts a change as a start only while the engine is the same
  one, and never counts a drop as a start. `PlayerState.startCount` carries it.
- `round` counts the wraps.
- `output` is an `EngineOutput`: route, name, sample rate and bit depth, where the rate and depth are what the
  platform reports for the output, never a bit-perfect claim. The route is one of `unknown`, `speaker`,
  `wiredHeadphones`, `lineOut`, `usb`, `hdmi`, `bluetooth`, `wireless` (AirPlay and other network outputs), `car`,
  `hearingAid` or `other`. That covers every iOS port type and Android device type with room to spare. The icon rule
  (owner decision 13) maps these to the device's icons: no icon for the speaker, the jack plug for wired outputs, the
  external-speaker icon for wireless outputs.
- **Ended versus idle:** `ended` means the last entry played out by itself, with repeat off. The queue and the index
  are kept, so play counting sees the firmware's `PLAYER_ENDED` and the UI can offer Play again. `idle` with the queue
  kept and no error means a command stopped playback, and `EngineEvent.stopReason` says which: `nextAtEnd` for Next on
  the last entry with repeat off or one (the firmware's `player_next` at `PQ_END`), `stop` for a plain Stop (Android's
  session `stop`: Bluetooth, a car, a watch). The reason is null at every other time, and any start, play, new queue
  or `clear` drops it. The engine never empties a queue on its own. Dart decides when Now Playing goes idle: on
  `nextAtEnd` it ends the queue as the device does, on `stop` it keeps it.

  *Amended 2026-12-01.* The first version had no `stopReason`: `idle` with the queue kept was taken to mean Next at the
  end. But a plain Stop from a Bluetooth device, a car or a watch reaches Android's session as `stop` and looks the
  same, and the firmware does different things with the two. Next at the end clears the resume record and goes idle
  (`app/runtime/player.c:654-660`, `rs_queue_clear` and `go_idle`); Stop keeps the place for the next boot
  (`player.c:827-840`, which also goes idle but saves the place with `playing` false). The queue controller could not
  tell them apart, so it left the queue alone in both cases (PROGRESS.md, 2026-12-01 Notes). What is covered: (1) the
  app running, or the Android service alive with the app gone: `stopReason` is a state, so the controller sees it on the
  next event or, at launch, in the queue it adopts, and ends the queue; (2) the process killed between the Next and the
  next launch (Android: a Bluetooth Next with no Flutter engine, then the service and process gone): the engine writes
  the ended queue's id to disk (`EngineQueue.endedQueueId`, SharedPreferences on Android, UserDefaults on iOS), and the
  resume record keeps the id the engine knew its queue by, and a launch that finds no queue but that id clears the
  record (first, then the engine) only when the two ids match; another id is stale, and only the engine's copy is
  dropped. The id is dropped by any new queue, an insert into an empty queue, `clear`, the removal of the current entry
  (on both engines: on iOS that loads another entry or clears, and Android was aligned with it), or a start of that
  queue again. Android writes it with `commit()`, so it is on disk before the process can be killed. After a plain Stop,
  Next behaves exactly as when not stopped, on every path (the app, the lock screen, the notification, which Media3
  keeps up after a Stop): it moves on, and on the last entry gives `nextAtEnd`. It keeps the play intent the Stop
  found (on Android a stop leaves Media3's `playWhenReady` alone): after a Stop while playing, a remote Next plays the
  next entry; after a Stop while paused, it loads the next entry and stays paused. Whether Stop should clear the queue
  as the device does is a question for the owner; until then Stop keeps it. iOS now offers the lock screen's Next on
  the last entry too, as Android already did, so a headset's or Bluetooth's Next there reaches the rule. Android's
  session is also told the engine's own available commands, so a Media3 controller's Next on the last entry is not
  refused.

  *Amended 2026-12-01 (later).* No controller may change the speed, the pitch or the player's volume, or set the
  device volume through the session: Android's engine never offers `COMMAND_SET_SPEED_AND_PITCH`, `COMMAND_SET_VOLUME`
  or the device-volume set and adjust commands, the session takes them from every controller, and the engine's setters
  for speed, pitch and volume do nothing. A speed would time-stretch the samples (by Sonic, or, with float output,
  which bypasses Sonic, by the AudioTrack's playback params) and a volume would be a track gain in the mixer, against
  the constitution's no-processing rule. The system volume stays the system's (owner decision 10): the session plays
  locally, so the volume keys and the device's volume bar adjust the stream without the player.

**PCM capture** (debug builds only) is `startPcmCapture(path, maxDurationMs)` and `stopPcmCapture() -> PcmCapture?`.
It writes a WAV file of the engine's own rendered PCM (decoded, before the system mixer) to a path the test supplies.
The result has the file's format and a mark (entry id and frame) where each entry's audio starts, so a gapless join
test can find the join without guessing. It also lists the dropouts (`dropouts`, capture frames): where the output
skipped a render cycle (an audio overload, frequent on a loaded CI simulator), so that a stretch of the entry was never
rendered and the capture holds silence there. A test does not measure such a capture; it sets the case up again (at
most three attempts, `untilUndisturbed` in `integration_test/support/engine_driver.dart`; most plays timed by the
clock run under a capture for their dropouts too, one started with `holdAtEnd: false` so the engine's end path is the
one it takes without a capture; the interruption cases in `engine_interrupt_ios_test` do not), and a capture with no
dropout must pass. iOS reads a jump forward in the
output unit's sample time; Android captures before the AudioTrack, where an underrun takes nothing out, and reports
none. On iOS it is compiled out of release builds (`#if DEBUG`). On Android it is
inert unless the app is debuggable. In a release Dart build, `NeupodAudio` throws before it reaches the engine.

**Seams.**
- iOS: `TrackSource.swift`, a `TrackSource` protocol (processing format, length, file format, schedule on the node)
  with `AVAudioFileSource` for the system formats, and `TrackSources.open`, the one place that chooses a source. The
  engine now plays sources, not `AVAudioFile`s. An Ogg/Opus source goes in its own file, plus one line in
  `TrackSources.open`.
- Android: `NeupodRenderersFactory.kt` (a `DefaultRenderersFactory`) builds the service's renderers. The ALAC renderer
  is added in `buildAudioRenderers`, and float or 24-bit output and the PCM capture go in `buildAudioSink`.

**This PR's native side** implements queue editing, `getQueue`, storing and reporting the modes, checking the next
round (`bad-round`, `stale-round`), the start counter, and the 4.0 s skip-back boundary. The rest are stubs that keep
today's behaviour:
- repeat, gapless and the next round are stored but not applied;
- the route is `unknown`;
- `skipsUnplayable` is false, so Dart still skips;
- PCM capture answers `unimplemented` in debug builds.

The engine packages fill these in. `integration_test/playback_contract_test.dart` checks the contract on the emulator
and the simulator:
- the queue read back through the Android session;
- entry ids through edits;
- the start count on a restart;
- the 3.9 s and 4.0 s Previous boundary;
- the next round's refusals.

### Resume (the queue controller, PRs #190 and the scan-complete follow-up)

The resume rules are written down in `mobile/lib/domain/playback/resume.dart` (the firmware's `resume.c` rules and
where the app keeps more). The parts that depend on the library:

- The record keeps each entry's file; songs are found again by file, not by library id.
- `sources.last_complete_scan` (library schema 6) is set when a scan lists that folder in full. Every folder held gets
  its row at the start of each scan, available or not, so a folder never listed (unavailable, or cut off by a kill)
  shows as such. A song not found is gone when its file lies under the root of a folder listed in full (the root its
  tracks share), or when every folder has been (a removed folder's songs then too); otherwise it is not known yet.
  `ScanProgress.firstComplete` marks a folder's first complete scan, after which the app tries the restore again if
  nothing is playing.
- A song there but unplayable for now (an iCloud file not on the phone) is not gone either.
- Songs not known yet, like unplayable ones, are left out of a restored queue, and the record is then rewritten without
  them (the restored queue saves its own). If the saved song is one of them, nothing is restored and the record is kept.
- An engine that comes back empty with its start count dropped (Android's service recreated under the live app) is not
  an end: the queue is restored from the record. Emptied with the count kept (a Clear from other code), the record goes.
- The record is cleared when the queue runs out, when every song in it is gone, or when its two parts do not match;
  never because the library could not be read.
- A song not found by its file's URI is looked for by where it was (its folder and relative path), for a folder that
  comes back under a new identity (removed and added again, picked again after a restore, an iOS container that
  moved), only where exactly one file fits: [0017](0017-resume-fallback.md).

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
- **A separate "stop reason" field for ended versus idle.** Rejected at first (2026-11-30) as redundant: the status,
  the kept queue and the error seemed to say it all. Taken up on 2026-12-01 as `EngineEvent.stopReason`, for idle
  only: `ended` still needs no reason, but idle covers both Next at the end and a plain Stop, which the firmware
  handles differently (see "Ended versus idle").
- **A one-off "queue ended" event instead of a state field.** Rejected: with no Flutter engine listening (Android's
  service lives on) the event would be lost, and the app at its next launch would bring back a queue the user had
  ended. A field on the state is read again by `getState` and `adoptQueue`, and `EngineQueue.endedQueueId` on disk
  covers the process dying in between.
- **PCM capture by recording the device's output (a loopback).** Rejected: not possible on iOS, and on Android it would
  record the system mixer's resampled output, not the engine's.

## Sources

- Firmware (read only): `app/runtime/play_queue.c` (`pq_next`, `pq_auto_next`, `pq_prev`, `pq_peek_auto`, `pq_commit`,
  `wrap`, `pick_wrap_first`), `app/include/play_queue.h`, `app/runtime/player.c` (`player_gapless_enabled`,
  `begin_track`, `apply_next`, `track_over`, `player_next`, `player_stop`, `go_idle`, `rs_queue_clear`).
- Media3 1.11.1: `DefaultRenderersFactory.buildAudioRenderers` and `buildAudioSink` (checked against the 1.11.1
  artefact); `Player.EVENT_MEDIA_ITEM_TRANSITION`.
- Apple: `AVAudioPlayerNode.scheduleSegment` and `scheduleBuffer`; `AVAudioSession.Port`.
