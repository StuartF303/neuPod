# audio

Implements the domain's `Player` port (`domain/playback/player.dart`) on the in-repo engine plugin
`packages/neupod_audio` (decisions [0001](../../../docs/app/decisions/0001-audio-engine.md),
[0002](../../../docs/app/decisions/0002-media-session.md) and [0014](../../../docs/app/decisions/0014-playback-contract.md)).
May import `domain/` and Flutter plugins; never `ui/`, `app/` or Riverpod.

- `neupod_player.dart`: `NeupodPlayer`, the `Player`. It:
  - maps engine events to `PlayerState`, and extrapolates the position between events;
  - ignores events about an earlier queue;
  - mirrors queue edits, placing each event by its entry id (`<queueId>:<n>`, never reused within a queue);
  - follows a repeat-all wrap into the next round it handed over;
  - reads the engine's queue back when the mirror cannot follow, and adopts a queue the engine is already playing;
  - skips an unplayable entry, so the queue never stops.
- `test_media.dart`: the bundled test tones (copies of `tests/assets/audio` fixtures) for the player debug screen and
  the integration tests.

The engine owns playback state on the native side. On Android it lives in a `MediaSessionService` and outlives the
Flutter engine, so this layer holds no queue of its own beyond the mirror in `PlayerState`. The shuffle order is a
domain rule, applied to the queue before it is set, and to the next round before the wrap (`Player.setNextRound`).
Repeat and gapless are applied by the engine, because the lock screen and the end of a track reach it without Dart.
Resume is a domain rule.
