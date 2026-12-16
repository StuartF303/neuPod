// SPDX-License-Identifier: MPL-2.0

package net.stuartfraser.neupod.neupod_audio

import androidx.annotation.OptIn
import androidx.media3.common.C
import androidx.media3.common.ForwardingPlayer
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.PlaybackParameters
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.ExoPlaybackException
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.analytics.AnalyticsListener
import androidx.media3.exoplayer.source.LoadEventInfo
import androidx.media3.exoplayer.source.MediaLoadData
import androidx.media3.exoplayer.source.ShuffleOrder
import java.io.IOException
import java.lang.reflect.InvocationTargetException
import java.lang.reflect.Proxy
import java.util.concurrent.CopyOnWriteArrayList

/**
 * The engine: the player [PlaybackService]'s session wraps, so the app, the lock screen, the
 * notification and Bluetooth all reach the same rules (decision 0014, the package README's
 * "Phase 4 contract"). It owns the modes and the counters, which therefore outlive any Flutter
 * engine: repeat, gapless, the next round, the round, the start count, and the unplayable-entry
 * rule. The plugin calls it directly (the same process and the main thread), and reads its state
 * back from it, so what Dart sees is the player itself, not a controller's masked copy.
 *
 * Navigation is the firmware's (`app/runtime/play_queue.c`, `player.c`), not Media3's:
 * - Next ([seekToNext]) moves on; on the last entry it wraps under repeat all and otherwise stops
 *   idle with the queue kept (`player_next`).
 * - Previous ([seekToPrevious]) restarts from 4.0 s and on the first entry, never wrapping.
 * - The end of a track follows repeat (`pq_auto_next`): Media3's own repeat modes do that, and so
 *   gaplessly; with gapless off the player pauses at each end and the engine moves on itself.
 *
 * **The wrap into a next round, gaplessly.** The queue's order never changes before the wrap.
 * Instead, while the last entry plays, the ExoPlayer's shuffle order ([RoundShuffleOrder]) makes
 * the round's first entry the one that follows it, so Media3 pre-buffers it and the wrap is
 * gapless. At that transition the engine reorders the queue to the round (the playing entry moves
 * to index 0 and plays on) and counts the round up, before anything is reported. The ExoPlayer's
 * shuffle mode is always on for this; the order is the identity everywhere else, and the session
 * is told shuffle is off ([getShuffleModeEnabled]): the shuffle order is a Dart rule.
 */
@OptIn(UnstableApi::class)
class NeupodPlayer(
    private val exo: ExoPlayer,
    /** Where [endedQueueId] is kept across the process's death ([EndedQueueMarker]). */
    private val ended: EndedQueueMarker = EndedQueueMarker(null),
) : ForwardingPlayer(exo) {
    /** The repeat mode (a `Player.REPEAT_MODE_*`), from the app or any controller. */
    private var repeat = Player.REPEAT_MODE_OFF

    /** Gapless on (the device's default) or off. */
    var gapless = true
        private set

    /** The order of the next round ([setNextRound]), or null: wrap in the same order. */
    private var nextRound: List<String>? = null

    /** The repeat-all wraps of the current queue. */
    var round = 0L
        private set

    /** Track starts, for play counts: the firmware's `track_id`. Never goes back. */
    var startCount = 0L
        private set

    /** The id given to the setQueue that made an empty queue (a non-empty one carries it). */
    private var emptyQueueId: String? = null

    // The unplayable-entry rule (`service()` in app/runtime/player.c, lines 412 to 424).
    /** The current entry was reached by itself (an end, an advance, a wrap, a skip). */
    private var automatic = false

    /** The current entry failed to open or decode. */
    private var failed = false

    /** Failed entries skipped in a row. */
    private var skips = 0

    /**
     * An entry the queue would go on to by itself that failed to load while the current one
     * plays (Media3 loads ahead and then never moves on). The player pauses at the current
     * entry's end and goes on to it the ordinary way, where it fails as the current entry.
     */
    private var unplayableNext: String? = null

    /** The id of the current entry, to tell a wrap from an advance. */
    private var currentId: String? = null

    /**
     * The command that stopped the player with the queue kept: Next on the last entry ([next]) or
     * a plain [stop]. Dropped when the player leaves idle or the queue is cleared; reported only
     * while idle ([stopReason]).
     */
    private var stoppedBy: EngineStopReason? = null

    /**
     * `EngineQueue.endedQueueId`: the queue Next on its last entry ended, until a new queue, an
     * insert into an empty one, a clear, a removal of the current entry (as on iOS, where that
     * loads or clears) or a start of it again. On disk ([ended]), so a launch after
     * the process died (a Bluetooth Next with no Dart running, then the process killed) still learns
     * that the saved record's queue was ended.
     */
    var endedQueueId: String?
        get() = ended.id
        private set(id) {
            ended.id = id
        }

    /** Told of every start of an entry's audio, for the debug PCM capture's marks. */
    var startListener: ((String) -> Unit)? = null

    /**
     * Told of every queue edit with the entry playing then and its position (ms), for the debug PCM
     * capture: an edit that
     * changes what follows a renderer already reading ahead makes Media3 seek to where it is, by
     * itself, with no seek event.
     */
    var editListener: ((String?, Long) -> Unit)? = null

    private val changeListeners = CopyOnWriteArrayList<() -> Unit>()
    private var batchDepth = 0

    init {
        exo.setShuffleOrder(ShuffleOrder.UnshuffledShuffleOrder(exo.mediaItemCount))
        exo.shuffleModeEnabled = true
        exo.addListener(ExoListener())
        exo.addAnalyticsListener(object : AnalyticsListener {
            override fun onLoadError(
                eventTime: AnalyticsListener.EventTime,
                loadEventInfo: LoadEventInfo,
                mediaLoadData: MediaLoadData,
                error: IOException,
                wasCanceled: Boolean,
            ) {
                val window = eventTime.windowIndex
                if (window == exo.currentMediaItemIndex || window !in 0 until exo.mediaItemCount) return
                unplayableNext = exo.getMediaItemAt(window).mediaId
                applyNavigation()
            }

            /**
             * The current entry's sound is playing out (`player_file_started`): the skip count
             * starts again. Not on READY or isPlaying, which come before the decoder has made any
             * sound: a file that gets that far and then fails must not restart the lap, or an
             * all-broken queue under repeat all would skip for ever. (Media3 says this when an
             * AudioTrack starts, which follows every recovery from an error.)
             */
            override fun onAudioPositionAdvancing(eventTime: AnalyticsListener.EventTime, playoutStartSystemTimeMs: Long) {
                if (eventTime.windowIndex == exo.currentMediaItemIndex) {
                    failed = false
                    skips = 0
                }
            }
        })
        applyNavigation()
    }

    // ---- What the plugin reads.

    /** The queue id of the current queue: from the first entry's extras, or of an empty one. */
    val queueId: String?
        get() = if (exo.mediaItemCount == 0) {
            emptyQueueId
        } else {
            exo.getMediaItemAt(0).mediaMetadata.extras?.getString(QUEUE_ID)
        }

    /**
     * `EngineEvent.stopReason`: why a command stopped the player, while it is idle with a queue
     * and no error; null otherwise.
     */
    val stopReason: EngineStopReason?
        get() = stoppedBy.takeIf {
            exo.playbackState == Player.STATE_IDLE && exo.mediaItemCount > 0 && exo.playerError == null
        }

    /** Called after every change of the engine's state (on the main thread). */
    fun addChangeListener(listener: () -> Unit) {
        changeListeners.add(listener)
    }

    fun removeChangeListener(listener: () -> Unit) {
        changeListeners.remove(listener)
    }

    /** Re-sends the state, for a change the engine does not see (the output route). */
    fun notifyChanged() = changed()

    // ---- The queue (the plugin's calls; indexes are the queue's own).

    fun setQueue(id: String, items: List<MediaItem>, startIndex: Int, startPositionMs: Long) = batch {
        nextRound = null
        round = 0
        endedQueueId = null
        if (items.isEmpty()) {
            clearQueue()
            emptyQueueId = id
            return@batch
        }
        emptyQueueId = null
        command()
        exo.setMediaItems(items, startIndex, startPositionMs)
        exo.prepare()
    }

    /** Inserts before [index]; into an empty queue, the first inserted entry is loaded. */
    fun insert(index: Int, items: List<MediaItem>) = batch {
        editListener?.invoke(exo.currentMediaItem?.mediaId, exo.currentPosition)
        nextRound = null
        val wasEmpty = exo.mediaItemCount == 0
        if (wasEmpty) {
            command()
            endedQueueId = null
        }
        exo.addMediaItems(index, items)
        if (wasEmpty && items.isNotEmpty()) {
            emptyQueueId = null
            exo.prepare()
        }
    }

    fun remove(index: Int) = batch {
        editListener?.invoke(exo.currentMediaItem?.mediaId, exo.currentPosition)
        nextRound = null
        // Removing the last entry empties the queue: keep its id, as iOS does.
        if (exo.mediaItemCount == 1) emptyQueueId = queueId
        if (index == exo.currentMediaItemIndex) {
            command()
            // Media3 makes the next entry by its order current (with none after it, the first)
            // and, when idle, stays idle: nothing is loaded. The stop reason and the ended mark go
            // all the same, so both engines report alike: iOS loads another entry or clears here,
            // which drops them there.
            stoppedBy = null
            endedQueueId = null
        }
        exo.removeMediaItem(index)
    }

    fun move(from: Int, to: Int) = batch {
        editListener?.invoke(exo.currentMediaItem?.mediaId, exo.currentPosition)
        nextRound = null
        exo.moveMediaItem(from, to)
    }

    /**
     * Removes entries [start] until [end] at once (Clear Queue: Media3's removeMediaItems, so the
     * current entry, outside the range, plays on untouched). With the current entry inside, as
     * [remove] of it.
     */
    fun removeRange(start: Int, end: Int) = batch {
        if (start < 0 || start >= end || end > exo.mediaItemCount) return@batch
        editListener?.invoke(exo.currentMediaItem?.mediaId, exo.currentPosition)
        nextRound = null
        if (end - start == exo.mediaItemCount) emptyQueueId = queueId
        if (exo.currentMediaItemIndex in start until end) {
            command()
            stoppedBy = null
            endedQueueId = null
        }
        exo.removeMediaItems(start, end)
    }

    /**
     * The queue edits' guard: true when [itemId] is null, or is the current entry in round
     * [expectedRound] (null: any round).
     */
    fun isCurrent(itemId: String?, expectedRound: Long?): Boolean {
        if (itemId == null) return true
        return exo.currentMediaItem?.mediaId == itemId && (expectedRound == null || expectedRound == round)
    }

    /** Empties the queue and drops the play intent; repeat and gapless are kept. */
    fun clearQueue() = batch {
        nextRound = null
        round = 0
        emptyQueueId = null
        stoppedBy = null
        endedQueueId = null
        command()
        exo.pause()
        exo.stop()
        exo.clearMediaItems()
    }

    /** [AudioHostApi.setNextRound]: null when taken, else the refusal's code. */
    fun setNextRound(afterRound: Long, itemIds: List<String>?): String? {
        if (afterRound != round) return "stale-round"
        if (itemIds != null) {
            val ids = (0 until exo.mediaItemCount).map { exo.getMediaItemAt(it).mediaId }
            val given = itemIds.toSet()
            if (itemIds.size != ids.size || given.size != ids.size || given != ids.toSet()) return "bad-round"
        }
        nextRound = itemIds?.toList()
        applyNavigation()
        return null
    }

    fun setGapless(on: Boolean) = batch {
        gapless = on
    }

    // ---- The Player as every controller sees it.

    override fun getRepeatMode(): Int = repeat

    /** As `player_set_repeat`: under repeat all, a failed entry the queue reached may now be skipped. */
    override fun setRepeatMode(repeatMode: Int) = batch {
        repeat = repeatMode
        skipIfUnplayable()
    }

    /** Shuffle is the Dart side's rule (it orders the queue); the session never shuffles. */
    override fun getShuffleModeEnabled(): Boolean = false

    override fun setShuffleModeEnabled(shuffleModeEnabled: Boolean) {}

    /**
     * Shuffle is never offered. Next always is while there is a queue: on the last entry it
     * wraps or stops (`player_next`), where Media3 would refuse it, and a headset's or Bluetooth
     * device's Next must reach the rule.
     *
     * Speed and pitch and the player's own volume are never offered ([NO_PROCESSING_COMMANDS]):
     * either would process the samples, against the constitution's no-processing rule. A speed
     * would be time-stretched (by Sonic, or with float output, which bypasses Sonic, by the
     * AudioTrack's playback params); a volume would be a track gain in the mixer. Nor is setting the device volume through the player: the
     * system volume is the system's (owner decision 10). The volume keys and the device's volume
     * bar do not need it: the session plays locally, so the platform adjusts the stream itself.
     */
    override fun getAvailableCommands(): Player.Commands {
        val commands = super.getAvailableCommands().buildUpon()
            .remove(Player.COMMAND_SET_SHUFFLE_MODE)
            .removeAll(*NO_PROCESSING_COMMANDS)
        if (exo.mediaItemCount > 0) commands.addAll(Player.COMMAND_SEEK_TO_NEXT, Player.COMMAND_SEEK_TO_NEXT_MEDIA_ITEM)
        return commands.build()
    }

    override fun isCommandAvailable(command: Int): Boolean = availableCommands.contains(command)

    // The second guard for [NO_PROCESSING_COMMANDS]: whatever reaches the player, the speed and
    // pitch stay 1 and the volume 1. (The device-volume setters are already no-ops: the ExoPlayer
    // is built without device volume control.)

    override fun setPlaybackParameters(playbackParameters: PlaybackParameters) {}

    override fun setPlaybackSpeed(speed: Float) {}

    override fun setVolume(volume: Float) {}

    override fun mute() {}

    override fun unmute() {}

    /** Every listener added, with the wrapper that reports this player's commands ([commandsListener]). */
    private val listeners = HashMap<Player.Listener, Player.Listener>()

    /**
     * Listeners (the session among them) are told of a change of the available commands with this
     * player's set, not the ExoPlayer's. The session keeps the set it is told and checks a Media3
     * controller's commands against it (MediaSessionImpl's `onAvailableCommandsChanged`): with the
     * ExoPlayer's set a car's or a watch's Next on the last entry would be refused, never reaching
     * [next].
     */
    override fun addListener(listener: Player.Listener) {
        val wrapper = commandsListener(listener)
        listeners.put(listener, wrapper)?.let { super.removeListener(it) }
        super.addListener(wrapper)
    }

    override fun removeListener(listener: Player.Listener) {
        listeners.remove(listener)?.let { super.removeListener(it) }
    }

    /**
     * [inner] with `onAvailableCommandsChanged` given this player's set; every other call passes
     * through. A proxy, not Kotlin's `by` delegation: that does not forward a Java interface's
     * default methods, and every `Player.Listener` method is one, so the session would hear nothing
     * else (no metadata, no state).
     */
    private fun commandsListener(inner: Player.Listener): Player.Listener {
        val type = Player.Listener::class.java
        return Proxy.newProxyInstance(type.classLoader, arrayOf(type)) { self, method, args ->
            val a = args ?: emptyArray()
            when {
                isAvailableCommandsCallback(method) ->
                    inner.onAvailableCommandsChanged(availableCommands)
                // Identity, so ForwardingPlayer's removeListener finds the wrapper it was given.
                method.declaringClass == Any::class.java -> when (method.name) {
                    "equals" -> a[0] === self
                    "hashCode" -> System.identityHashCode(self)
                    else -> "commands($inner)"
                }
                else -> try {
                    method.invoke(inner, *a)
                } catch (e: InvocationTargetException) {
                    throw e.targetException
                }
            }
        } as Player.Listener
    }

    /** Play after the end starts the last entry again; after an error or a stop, loads it again. */
    override fun play() = batch {
        if (exo.mediaItemCount > 0) {
            when (exo.playbackState) {
                Player.STATE_IDLE -> prepare()
                Player.STATE_ENDED -> moveTo(exo.currentMediaItemIndex, 0)
            }
        }
        exo.play()
    }

    /** Preparing an idle player (after an error or a stop) loads the entry again: a start. */
    override fun prepare() = batch {
        if (exo.playbackState == Player.STATE_IDLE && exo.mediaItemCount > 0) {
            command()
            startCount++
        }
        exo.prepare()
    }

    /**
     * The app's skipTo: the start of [index]. The entry that is current starts again (a start).
     * Another controller's seek to the current entry's top is only a seek ([seekTo]).
     */
    fun skipTo(index: Int) = batch { moveTo(index, 0) }

    /** Another entry is a move (it counts at its transition); within the current one, a seek. */
    override fun seekTo(mediaItemIndex: Int, positionMs: Long) = batch {
        if (mediaItemIndex == exo.currentMediaItemIndex) {
            exo.seekTo(mediaItemIndex, positionMs)
            loadIfStopped()
        } else {
            moveTo(mediaItemIndex, positionMs)
        }
    }

    /** After the end it is Play's restart (Media3's play button does this), else a seek to the top. */
    override fun seekToDefaultPosition() = batch { toTop(exo.currentMediaItemIndex) }

    override fun seekToDefaultPosition(mediaItemIndex: Int) = batch { toTop(mediaItemIndex) }

    private fun toTop(index: Int) {
        if (index != exo.currentMediaItemIndex || exo.playbackState == Player.STATE_ENDED) {
            moveTo(index, 0)
        } else {
            exo.seekTo(index, 0)
            loadIfStopped()
        }
    }

    /**
     * Stopped with no error (Next on the last entry): a seek loads the entry again, as before the
     * stop, but is no start. A failed entry is left failed (a seek is not a retry).
     */
    private fun loadIfStopped() {
        if (exo.playerError == null) prepareIfIdle()
    }

    /**
     * A plain Stop (a Bluetooth device's, a car's, a watch's, through the session): the queue and
     * the index are kept, and the reason says it was not Next at the end (`player_stop` keeps the
     * place to resume).
     */
    override fun stop() = batch {
        if (exo.mediaItemCount > 0 && exo.playbackState != Player.STATE_IDLE) stoppedBy = EngineStopReason.STOP
        exo.stop()
    }

    override fun seekToNext() = batch { next() }

    override fun seekToNextMediaItem() = batch { next() }

    /** `pq_prev`: back to the previous entry until 4.0 s, else (and on the first) a restart. */
    override fun seekToPrevious() = batch {
        if (exo.mediaItemCount == 0) return@batch
        val index = exo.currentMediaItemIndex
        val back = index > 0 && exo.currentPosition <= exo.maxSeekToPreviousPosition
        moveTo(if (back) index - 1 else index, 0)
    }

    override fun seekToPreviousMediaItem() = batch {
        if (exo.mediaItemCount == 0) return@batch
        moveTo(maxOf(exo.currentMediaItemIndex - 1, 0), 0)
    }

    override fun hasNextMediaItem(): Boolean = nextMediaItemIndex != C.INDEX_UNSET

    override fun getNextMediaItemIndex(): Int {
        val n = exo.mediaItemCount
        val index = exo.currentMediaItemIndex
        return when {
            n == 0 -> C.INDEX_UNSET
            index < n - 1 -> index + 1
            repeat == Player.REPEAT_MODE_ALL -> nextRound?.let { indexOf(it[0]) } ?: 0
            else -> C.INDEX_UNSET
        }
    }

    override fun hasPreviousMediaItem(): Boolean = previousMediaItemIndex != C.INDEX_UNSET

    override fun getPreviousMediaItemIndex(): Int =
        if (exo.mediaItemCount > 0 && exo.currentMediaItemIndex > 0) exo.currentMediaItemIndex - 1 else C.INDEX_UNSET

    // ---- The rules.

    /** `player_next`. */
    private fun next() {
        val n = exo.mediaItemCount
        if (n == 0) return
        val index = exo.currentMediaItemIndex
        when {
            index < n - 1 -> moveTo(index + 1, 0)
            repeat == Player.REPEAT_MODE_ALL -> {
                command()
                wrap()
                prepareIfIdle()
            }
            else -> {
                // Next on the last entry (repeat off or one): stop, the queue and the index kept, the
                // play intent dropped, and the reason given, so the Dart side ends the queue as
                // `player_next` does at PQ_END.
                command()
                stoppedBy = EngineStopReason.NEXT_AT_END
                endedQueueId = queueId
                exo.pause()
                exo.stop()
            }
        }
    }

    /** A move the user asked for (skipTo, Next, Previous, a restart): `begin_track(false)`. */
    private fun moveTo(index: Int, positionMs: Long) {
        if (exo.mediaItemCount == 0) return
        command()
        // The same entry again starts it again; another entry counts at its transition.
        if (index == exo.currentMediaItemIndex) startCount++
        exo.seekTo(index, positionMs)
        prepareIfIdle()
    }

    /** The end of the last entry under repeat all, or Next on it: the next round, from index 0. */
    private fun wrap() {
        round++
        nextRound?.let(::reorderTo)
        nextRound = null
        if (exo.currentMediaItemIndex == 0) startCount++
        exo.seekTo(0, 0)
    }

    /** Puts the queue in [ids]' order; the playing entry plays on. */
    private fun reorderTo(ids: List<String>) {
        val n = exo.mediaItemCount
        if (ids.size != n) return
        val byId = (0 until n).associate { exo.getMediaItemAt(it).mediaId to exo.getMediaItemAt(it) }
        val current = exo.currentMediaItem?.mediaId
        val at = ids.indexOf(current)
        if (at < 0) return
        exo.moveMediaItem(exo.currentMediaItemIndex, at)
        val before = ids.subList(0, at).mapNotNull(byId::get)
        val after = ids.subList(at + 1, n).mapNotNull(byId::get)
        if (after.isNotEmpty()) exo.replaceMediaItems(at + 1, n, after)
        if (before.isNotEmpty()) exo.replaceMediaItems(0, at, before)
    }

    /**
     * The player paused at the end of an entry (gapless off, or a wrap that cannot be gapless):
     * go on the ordinary way, a stop and a start, by `pq_auto_next`'s rule.
     */
    private fun advanceAtEnd() {
        val n = exo.mediaItemCount
        if (n == 0) return
        val index = exo.currentMediaItemIndex
        reachedByItself()
        when {
            repeat == Player.REPEAT_MODE_ONE -> {
                startCount++
                exo.seekTo(index, 0)
            }
            index < n - 1 -> exo.seekTo(index + 1, 0)
            repeat == Player.REPEAT_MODE_ALL -> wrap()
            // The end of the queue: let the player end (repeat off).
            else -> Unit
        }
        exo.play()
    }

    /** `service()`'s skip: a failed entry the queue reached by itself is skipped with Next's move. */
    private fun skipIfUnplayable() {
        val n = exo.mediaItemCount
        if (!failed || !automatic || n == 0) return
        val index = exo.currentMediaItemIndex
        val again = if (repeat == Player.REPEAT_MODE_ALL) skips < n else index < n - 1
        if (!again) return
        skips++
        reachedByItself()
        if (index < n - 1) exo.seekTo(index + 1, 0) else wrap()
        exo.prepare()
    }

    private fun prepareIfIdle() {
        if (exo.playbackState == Player.STATE_IDLE && exo.mediaItemCount > 0) exo.prepare()
    }

    /** The current entry is the user's choice (`begin_track(false)`): it is never skipped. */
    private fun command() {
        automatic = false
        failed = false
        skips = 0
    }

    /** The current entry is reached by itself (`begin_track(true)`): the skip count goes on. */
    private fun reachedByItself() {
        automatic = true
        failed = false
    }

    /**
     * Sets the ExoPlayer up so that its own advance follows the rules: its repeat mode is the
     * engine's; gapless off pauses at each end ([advanceAtEnd]); and on the last entry under
     * repeat all with a next round, the round's first entry follows ([RoundShuffleOrder]), or, if
     * that is the entry playing, the player pauses at the end and the engine wraps.
     */
    private fun applyNavigation() {
        val n = exo.mediaItemCount
        val index = exo.currentMediaItemIndex
        val first = nextRound?.takeIf { repeat == Player.REPEAT_MODE_ALL && n > 1 && index == n - 1 }
            ?.let { indexOf(it[0]) } ?: C.INDEX_UNSET
        val order = exo.shuffleOrder
        if (first != C.INDEX_UNSET && first != index) {
            if (!(order is RoundShuffleOrder && order.first == first && order.length == n)) {
                exo.setShuffleOrder(RoundShuffleOrder(n, first))
            }
        } else if (order !is ShuffleOrder.UnshuffledShuffleOrder || order.length != n) {
            exo.setShuffleOrder(ShuffleOrder.UnshuffledShuffleOrder(n))
        }
        val badNext = unplayableNext?.let(::indexOf)?.takeIf { it != C.INDEX_UNSET && it == autoNextIndex() }
        val pauseAtEnd = !gapless || (first != C.INDEX_UNSET && first == index) || badNext != null
        if (exo.pauseAtEndOfMediaItems != pauseAtEnd) exo.pauseAtEndOfMediaItems = pauseAtEnd
        if (exo.repeatMode != repeat) exo.repeatMode = repeat
    }

    /** The entry the queue goes on to by itself (`pq_peek_auto`), or unset. */
    private fun autoNextIndex(): Int =
        if (repeat == Player.REPEAT_MODE_ONE && exo.mediaItemCount > 0) exo.currentMediaItemIndex else nextMediaItemIndex

    private fun indexOf(id: String): Int =
        (0 until exo.mediaItemCount).firstOrNull { exo.getMediaItemAt(it).mediaId == id } ?: C.INDEX_UNSET

    /** Runs [block] and then reports the state once, whatever it changed. */
    private inline fun batch(block: () -> Unit) {
        batchDepth++
        try {
            block()
        } finally {
            batchDepth--
        }
        applyNavigation()
        changed()
    }

    private fun changed() {
        if (batchDepth > 0) return
        for (listener in changeListeners) listener()
    }

    private inner class ExoListener : Player.Listener {
        override fun onMediaItemTransition(mediaItem: MediaItem?, reason: Int) {
            val previousId = currentId
            currentId = mediaItem?.mediaId
            unplayableNext = null
            if (mediaItem == null) return
            startCount++
            startListener?.invoke(mediaItem.mediaId)
            if (reason != Player.MEDIA_ITEM_TRANSITION_REASON_AUTO &&
                reason != Player.MEDIA_ITEM_TRANSITION_REASON_REPEAT
            ) {
                return
            }
            reachedByItself()
            // The end of the last entry under repeat all is a wrap: the ExoPlayer has gone on to
            // the next round's first entry (or to the first, with no round).
            val wrapped = repeat == Player.REPEAT_MODE_ALL &&
                (reason == Player.MEDIA_ITEM_TRANSITION_REASON_REPEAT ||
                    (previousId != null && indexOf(previousId) == exo.mediaItemCount - 1))
            if (wrapped) {
                batchDepth++
                try {
                    round++
                    // The ExoPlayer went on to the round's first entry only if the round was
                    // handed over before it moved: a round that arrived later is dropped, the wrap
                    // keeps the queue's order, and Dart sees the round move and plans again.
                    val order = nextRound
                    nextRound = null
                    if (order != null && order[0] == exo.currentMediaItem?.mediaId) reorderTo(order)
                } finally {
                    batchDepth--
                }
            }
        }

        override fun onPositionDiscontinuity(
            oldPosition: Player.PositionInfo,
            newPosition: Player.PositionInfo,
            reason: Int,
        ) {
            // A seek within the same entry starts its audio again (the capture's marks).
            if (reason == Player.DISCONTINUITY_REASON_SEEK && oldPosition.periodUid == newPosition.periodUid) {
                newPosition.mediaItem?.mediaId?.let { startListener?.invoke(it) }
            }
        }

        override fun onPlayWhenReadyChanged(playWhenReady: Boolean, reason: Int) {
            if (!playWhenReady && reason == Player.PLAY_WHEN_READY_CHANGE_REASON_END_OF_MEDIA_ITEM) {
                batchDepth++
                try {
                    advanceAtEnd()
                } finally {
                    batchDepth--
                }
            }
        }

        override fun onPlayerError(error: PlaybackException) {
            val failedWindow = (error as? ExoPlaybackException)?.let { ErrorRecovery.windowOf(it, exo.currentTimeline) }
            val index = exo.currentMediaItemIndex
            batchDepth++
            try {
                if (failedWindow != null && failedWindow != index) {
                    // An error from another entry than the current one (ErrorRecovery.kt).
                    if (ErrorRecovery.shouldPrepare(exo.playbackState, failedWindow, index, exo.mediaItemCount)) {
                        exo.prepare()
                    }
                    return
                }
                failed = true
                skipIfUnplayable()
            } finally {
                batchDepth--
            }
        }

        override fun onEvents(player: Player, events: Player.Events) {
            if (exo.playbackState != Player.STATE_IDLE) {
                stoppedBy = null
                // The ended queue plays again (Play from Bluetooth): it is not ended any more.
                if (exo.mediaItemCount > 0) endedQueueId = null
            }
            if (events.contains(Player.EVENT_MEDIA_ITEM_TRANSITION) || events.contains(Player.EVENT_TIMELINE_CHANGED)) {
                applyNavigation()
            }
            changed()
        }
    }

    companion object {
        /** Where an entry carries its queue's id (the metadata extras live in the session). */
        const val QUEUE_ID = "net.stuartfraser.neupod.queueId"
        const val TRACK_ID = "net.stuartfraser.neupod.trackId"

        /**
         * Commands no controller is given, the app's own included: speed and pitch, the player's
         * volume, and setting or adjusting the device volume. The engine never offers them
         * ([getAvailableCommands]) and the session takes them from every controller
         * (PlaybackService's `onConnectAsync`).
         */
        val NO_PROCESSING_COMMANDS = intArrayOf(
            Player.COMMAND_SET_SPEED_AND_PITCH,
            Player.COMMAND_SET_VOLUME,
            Player.COMMAND_SET_DEVICE_VOLUME,
            Player.COMMAND_SET_DEVICE_VOLUME_WITH_FLAGS,
            Player.COMMAND_ADJUST_DEVICE_VOLUME,
            Player.COMMAND_ADJUST_DEVICE_VOLUME_WITH_FLAGS,
        )
    }
}

/**
 * The ExoPlayer's play order while the last entry plays under repeat all with a next round:
 * [first] (the round's first entry) and then every other entry in queue order. The last entry
 * stays last, so the order differs from the queue's only in what follows the last entry: the wrap
 * goes to [first]. Any edit gives the identity order back (the edit drops the round anyway).
 */
@OptIn(UnstableApi::class)
class RoundShuffleOrder(private val count: Int, val first: Int) : ShuffleOrder {
    init {
        require(first in 0 until count - 1) { "the round's first entry must not be the last" }
    }

    private fun at(position: Int): Int = when {
        position == 0 -> first
        position <= first -> position - 1
        else -> position
    }

    private fun positionOf(index: Int): Int = when {
        index == first -> 0
        index < first -> index + 1
        else -> index
    }

    override fun getLength(): Int = count

    override fun getNextIndex(index: Int): Int {
        val p = positionOf(index) + 1
        return if (p < count) at(p) else C.INDEX_UNSET
    }

    override fun getPreviousIndex(index: Int): Int {
        val p = positionOf(index) - 1
        return if (p >= 0) at(p) else C.INDEX_UNSET
    }

    override fun getLastIndex(): Int = at(count - 1)

    override fun getFirstIndex(): Int = first

    override fun cloneAndInsert(insertionIndex: Int, insertionCount: Int): ShuffleOrder =
        ShuffleOrder.UnshuffledShuffleOrder(count + insertionCount)

    override fun cloneAndRemove(indexFrom: Int, indexToExclusive: Int): ShuffleOrder =
        ShuffleOrder.UnshuffledShuffleOrder(count - (indexToExclusive - indexFrom))

    override fun cloneAndClear(): ShuffleOrder = ShuffleOrder.UnshuffledShuffleOrder(0)
}
