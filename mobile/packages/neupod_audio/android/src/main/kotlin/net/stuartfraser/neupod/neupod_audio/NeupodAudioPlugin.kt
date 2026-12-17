// SPDX-License-Identifier: MPL-2.0

package net.stuartfraser.neupod.neupod_audio

import android.content.ComponentName
import android.content.Context
import android.net.Uri
import android.os.Bundle
import androidx.annotation.OptIn
import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.common.MediaItem
import androidx.media3.common.MediaMetadata
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.session.MediaController
import androidx.media3.session.SessionToken
import com.google.common.util.concurrent.ListenableFuture
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.MainScope
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.guava.await
import kotlinx.coroutines.launch
import java.io.File
import java.io.IOException

/**
 * The Flutter side of the engine. It keeps a MediaController connected to [PlaybackService],
 * which binds the service (and so keeps it, and the session the notification and the buttons
 * use, alive), and calls the service's engine ([NeupodPlayer]) directly: the same process and
 * the main thread. Every rule, mode and counter lives in the engine, so a new Flutter engine's
 * plugin reads back what the service kept, and the lock screen and Bluetooth follow the same
 * rules with no Flutter engine at all.
 */
@OptIn(UnstableApi::class)
class NeupodAudioPlugin : FlutterPlugin, AudioHostApi {
    private var context: Context? = null
    private var scope: CoroutineScope? = null
    private var flutterApi: AudioFlutterApi? = null
    private var controllerFuture: ListenableFuture<MediaController>? = null
    private var testChannel: MethodChannel? = null

    /** The engine this plugin listens to. */
    private var attached: NeupodPlayer? = null
    private val onChange: () -> Unit = { attached?.let(::emit) }

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        val context: Context = binding.applicationContext
        this.context = context
        val scope = MainScope().also { scope = it }
        AudioHostApi.setUp(binding.binaryMessenger, this)
        flutterApi = AudioFlutterApi(binding.binaryMessenger)
        connect(context)
        scope.launch {
            try {
                emit(engine())
            } catch (_: FlutterError) {
                // Detached before the service connected.
            }
        }
        // Debug builds only: the Android engine's own integration tests (DebugTools, src/debug).
        DebugTools.testHooks(this::engine, this::controller, this::reconnect, scope, context)?.let { hooks ->
            testChannel = MethodChannel(binding.binaryMessenger, TEST_CHANNEL).also { it.setMethodCallHandler(hooks) }
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        AudioHostApi.setUp(binding.binaryMessenger, null)
        testChannel?.setMethodCallHandler(null)
        testChannel = null
        flutterApi = null
        disconnect()
        scope?.cancel()
        scope = null
        context = null
    }

    /**
     * Connects a controller, which binds (and if need be creates) the service. If the service
     * goes away under it (the system stopped it), the plugin connects again, which creates a new
     * service, and sends Dart its state: Dart never sits on a dead engine.
     */
    private fun connect(context: Context) {
        val token = SessionToken(context, ComponentName(context, PlaybackService::class.java))
        var mine: ListenableFuture<MediaController>? = null
        val listener = object : MediaController.Listener {
            override fun onDisconnected(controller: MediaController) {
                if (mine == null || controllerFuture !== mine) return // one this plugin let go of
                reconnectSoon()
            }
        }
        mine = MediaController.Builder(context, token).setListener(listener).buildAsync()
        controllerFuture = mine
    }

    private var reconnecting = false

    /**
     * Reconnects after the service went away: a few tries, waiting longer each time (0.5, 1, 2
     * and 4 s). If they all fail, the next call from Dart connects again ([controller]).
     */
    private fun reconnectSoon() {
        if (reconnecting) return
        val scope = scope ?: return
        reconnecting = true
        scope.launch {
            try {
                for (attempt in 0 until RECONNECT_TRIES) {
                    try {
                        reconnect()
                        return@launch
                    } catch (_: Exception) {
                        if (!isActive || context == null) return@launch // detached
                        delay(RECONNECT_FIRST_WAIT_MS shl attempt)
                    }
                }
            } finally {
                reconnecting = false
            }
        }
    }

    private fun disconnect() {
        attached?.removeChangeListener(onChange)
        attached = null
        // Forget it first: releasing it tells its listener it disconnected, and that must not
        // read as the service going away.
        val future = controllerFuture
        controllerFuture = null
        future?.let(MediaController::releaseFuture)
    }

    /** Drops the controller and connects again, as a new Flutter engine's plugin would. */
    private suspend fun reconnect() {
        val context = context ?: throw FlutterError("detached", "The audio engine is not attached", null)
        disconnect()
        connect(context)
        emit(engine())
    }

    private suspend fun controller(): MediaController {
        val future = controllerFuture ?: throw FlutterError("detached", "The audio engine is not attached", null)
        val controller = future.await()
        if (controller.isConnected) return controller
        // The service went away: connecting again creates it again.
        val context = context ?: throw FlutterError("detached", "The audio engine is not attached", null)
        disconnect()
        connect(context)
        val again = controllerFuture?.await()
        if (again == null || !again.isConnected) {
            throw FlutterError("detached", "The playback service is not running", null)
        }
        return again
    }

    /** The service's engine, listened to; connects to the service first. */
    private suspend fun engine(): NeupodPlayer {
        controller()
        val engine = PlaybackService.current?.engine
            ?: throw FlutterError("detached", "The playback service is not running", null)
        if (engine !== attached) {
            attached?.removeChangeListener(onChange)
            engine.addChangeListener(onChange)
            attached = engine
        }
        return engine
    }

    /** Sends the engine's state to Dart, in the order the changes happened. */
    private fun emit(engine: NeupodPlayer) {
        val api = flutterApi ?: return
        val scope = scope ?: return
        val event = snapshot(engine)
        scope.launch(start = CoroutineStart.UNDISPATCHED) {
            try {
                api.onEvent(event)
            } catch (_: FlutterError) {
                // No Dart listener (the engine is starting or stopping): the next event catches up.
            }
        }
    }

    override suspend fun setQueue(
        queueId: String,
        items: List<EngineItem>,
        startIndex: Long,
        startPositionMs: Long,
    ) {
        engine().setQueue(queueId, items.map { toMediaItem(it, queueId) }, startIndex.toInt(), startPositionMs)
    }

    /** The queue edits' guard: `stale-queue` when the engine has moved on (see the contract). */
    private fun expect(e: NeupodPlayer, itemId: String?, round: Long?) {
        if (!e.isCurrent(itemId, round)) {
            throw FlutterError("stale-queue", "The current entry or round has moved on", null)
        }
    }

    override suspend fun insert(index: Long, items: List<EngineItem>, expectedItemId: String?, expectedRound: Long?) {
        val e = engine()
        expect(e, expectedItemId, expectedRound)
        val queueId = e.queueId
        e.insert(index.toInt(), items.map { toMediaItem(it, queueId) })
    }

    override suspend fun remove(index: Long, expectedItemId: String?, expectedRound: Long?) {
        val e = engine()
        expect(e, expectedItemId, expectedRound)
        e.remove(index.toInt())
    }

    override suspend fun removeRange(start: Long, end: Long, expectedItemId: String?, expectedRound: Long?) {
        val e = engine()
        expect(e, expectedItemId, expectedRound)
        e.removeRange(start.toInt(), end.toInt())
    }

    override suspend fun move(from: Long, to: Long, expectedItemId: String?, expectedRound: Long?) {
        val e = engine()
        expect(e, expectedItemId, expectedRound)
        e.move(from.toInt(), to.toInt())
    }

    override suspend fun clear() {
        engine().clearQueue()
    }

    override suspend fun play() {
        engine().play()
    }

    override suspend fun pause() {
        engine().pause()
    }

    override suspend fun seekTo(positionMs: Long) {
        engine().seekTo(positionMs)
    }

    /** The start of [index]; the entry that is current starts again (a start). */
    override suspend fun skipTo(index: Long) {
        engine().skipTo(index.toInt())
    }

    override suspend fun skipToNext() {
        engine().seekToNext()
    }

    override suspend fun skipToPrevious() {
        engine().seekToPrevious()
    }

    override suspend fun getState(): EngineEvent = snapshot(engine())

    override suspend fun getQueue(): EngineQueue {
        val e = engine()
        val count = e.mediaItemCount
        return EngineQueue(
            queueId = e.queueId,
            items = (0 until count).map { toEngineItem(e.getMediaItemAt(it)) },
            index = if (count > 0) e.currentMediaItemIndex.toLong() else null,
            round = e.round,
            repeatMode = repeatOf(e.repeatMode),
            gapless = e.gapless,
            endedQueueId = e.endedQueueId,
        )
    }

    override suspend fun setRepeatMode(mode: EngineRepeatMode) {
        engine().repeatMode = when (mode) {
            EngineRepeatMode.OFF -> Player.REPEAT_MODE_OFF
            EngineRepeatMode.ONE -> Player.REPEAT_MODE_ONE
            EngineRepeatMode.ALL -> Player.REPEAT_MODE_ALL
        }
    }

    override suspend fun setNextRound(afterRound: Long, itemIds: List<String>?) {
        when (engine().setNextRound(afterRound, itemIds)) {
            null -> Unit
            "stale-round" -> throw FlutterError("stale-round", "The round has moved on; give the next one", null)
            else -> throw FlutterError("bad-round", "The next round must list every entry of the queue once", null)
        }
    }

    override suspend fun setGapless(on: Boolean) {
        engine().setGapless(on)
    }

    /**
     * Debug builds only (DebugTools; a release build has no capture code and answers
     * `unavailable`). While something is loaded, the capture starts at a seek to where the player
     * is, so that audio the sink already took is not captured as if new.
     */
    override suspend fun startPcmCapture(path: String, maxDurationMs: Long, holdAtEnd: Boolean) {
        // holdAtEnd is ignored: the capture is taken before the AudioTrack and never keeps the
        // player from ending.
        if (!DebugTools.ENABLED) throw FlutterError("unavailable", "PCM capture is debug-only", null)
        // Only into the app's own data folder (a test's temporary file), never beside the music.
        val app = context ?: throw FlutterError("detached", "The audio engine is not attached", null)
        if (!File(path).canonicalFile.startsWith(app.dataDir.canonicalFile)) {
            throw FlutterError("bad-path", "The capture goes in the app's own data folder", null)
        }
        val e = engine()
        val loaded = e.mediaItemCount > 0 &&
            (e.playbackState == Player.STATE_READY || e.playbackState == Player.STATE_BUFFERING)
        try {
            DebugTools.startCapture(path, maxDurationMs, afterFlush = loaded)
        } catch (err: IOException) {
            throw FlutterError("io", "Cannot write the capture: ${err.message}", null)
        }
        if (loaded) e.seekTo(e.currentPosition)
    }

    override suspend fun stopPcmCapture(): PcmCapture? = DebugTools.stopCapture()

    /** iOS engine test hooks (AVAudioEngine stops, the session's IO buffer); Media3 has no equivalent. */
    override suspend fun debugEngine(action: String): String {
        throw FlutterError("unavailable", "debugEngine is an iOS test hook", null)
    }

    override suspend fun getSessionInfo(): SessionInfo {
        val c = controller()
        val metadata = c.mediaMetadata
        val commands = buildList {
            if (c.isCommandAvailable(Player.COMMAND_PLAY_PAUSE)) addAll(listOf("play", "pause"))
            if (c.isCommandAvailable(Player.COMMAND_SEEK_TO_NEXT)) add("next")
            if (c.isCommandAvailable(Player.COMMAND_SEEK_TO_PREVIOUS)) add("previous")
            if (c.isCommandAvailable(Player.COMMAND_SEEK_IN_CURRENT_MEDIA_ITEM)) add("seek")
        }
        return SessionInfo(
            title = metadata.title?.toString(),
            artist = metadata.artist?.toString(),
            album = metadata.albumTitle?.toString(),
            durationMs = c.duration.takeIf { it != C.TIME_UNSET },
            positionMs = c.currentPosition,
            playbackRate = if (c.isPlaying) c.playbackParameters.speed.toDouble() else 0.0,
            hasArtwork = metadata.artworkData != null || metadata.artworkUri != null,
            commands = commands,
        )
    }

    private fun toMediaItem(item: EngineItem, queueId: String?): MediaItem {
        val uri = Uri.parse(item.uri)
        val metadata = MediaMetadata.Builder()
            .setExtras(
                Bundle().apply {
                    putString(NeupodPlayer.QUEUE_ID, queueId)
                    putString(NeupodPlayer.TRACK_ID, item.trackId)
                },
            )
            .setTitle(item.title)
            .setArtist(item.artist)
            .setAlbumTitle(item.album)
            .setArtworkUri(item.artUri?.let(Uri::parse))
            .setDurationMs(item.durationMs)
            .setIsPlayable(true)
            .setIsBrowsable(false)
            .build()
        return MediaItem.Builder()
            .setMediaId(item.id)
            .setUri(uri)
            // Survives a trip through the session, which drops the URI (PlaybackService.onAddMediaItems).
            .setRequestMetadata(MediaItem.RequestMetadata.Builder().setMediaUri(uri).build())
            .setMediaMetadata(metadata)
            .build()
    }

    /** An item back as Dart gave it; the URI rides in the request metadata (see [toMediaItem]). */
    private fun toEngineItem(m: MediaItem): EngineItem {
        val metadata = m.mediaMetadata
        return EngineItem(
            id = m.mediaId,
            uri = (m.requestMetadata.mediaUri ?: m.localConfiguration?.uri)?.toString() ?: "",
            trackId = metadata.extras?.getString(NeupodPlayer.TRACK_ID),
            title = metadata.title?.toString(),
            artist = metadata.artist?.toString(),
            album = metadata.albumTitle?.toString(),
            artUri = metadata.artworkUri?.toString(),
            durationMs = metadata.durationMs,
        )
    }

    private fun snapshot(e: NeupodPlayer): EngineEvent {
        val hasItems = e.mediaItemCount > 0
        val status = when (e.playbackState) {
            Player.STATE_BUFFERING -> EngineStatus.LOADING
            Player.STATE_READY -> EngineStatus.READY
            Player.STATE_ENDED -> EngineStatus.ENDED
            else -> EngineStatus.IDLE
        }
        return EngineEvent(
            queueId = e.queueId,
            status = status,
            playWhenReady = e.playWhenReady,
            // False while playback is suppressed (a transient loss of audio focus).
            isPlaying = e.isPlaying,
            index = if (hasItems) e.currentMediaItemIndex.toLong() else null,
            itemId = e.currentMediaItem?.mediaId,
            positionMs = if (hasItems) e.currentPosition else 0,
            durationMs = e.duration.takeIf { hasItems && it != C.TIME_UNSET },
            queueLength = e.mediaItemCount.toLong(),
            format = audioFormat(e),
            errorMessage = e.playerError?.let { "${it.errorCodeName}: ${it.message}" },
            // The engine applies the unplayable-entry rule itself (NeupodPlayer).
            skipsUnplayable = true,
            startCount = e.startCount,
            round = e.round,
            repeatMode = repeatOf(e.repeatMode),
            stopReason = e.stopReason,
            output = PlaybackService.current?.output ?: EngineOutput(route = EngineRoute.UNKNOWN),
        )
    }

    private fun audioFormat(p: Player): EngineFormat? {
        val group = p.currentTracks.groups.firstOrNull { it.type == C.TRACK_TYPE_AUDIO && it.isSelected }
            ?: return null
        val track = (0 until group.length).firstOrNull(group::isTrackSelected) ?: return null
        val f = group.getTrackFormat(track)
        fun known(v: Int) = v.takeIf { it != Format.NO_VALUE }?.toLong()
        val bits = when (f.pcmEncoding) {
            C.ENCODING_PCM_16BIT -> 16L
            C.ENCODING_PCM_24BIT -> 24L
            C.ENCODING_PCM_32BIT, C.ENCODING_PCM_FLOAT -> 32L
            C.ENCODING_PCM_8BIT -> 8L
            else -> null
        }
        return EngineFormat(
            codec = f.sampleMimeType,
            sampleRate = known(f.sampleRate),
            channelCount = known(f.channelCount),
            bitsPerSample = bits,
        )
    }

    private fun repeatOf(mode: Int): EngineRepeatMode = when (mode) {
        Player.REPEAT_MODE_ONE -> EngineRepeatMode.ONE
        Player.REPEAT_MODE_ALL -> EngineRepeatMode.ALL
        else -> EngineRepeatMode.OFF
    }

    private companion object {
        /** Debug builds only: the hooks the Android engine's own integration tests drive. */
        const val TEST_CHANNEL = "net.stuartfraser.neupod/neupod_audio_test"

        const val RECONNECT_TRIES = 4
        const val RECONNECT_FIRST_WAIT_MS = 500L
    }
}
