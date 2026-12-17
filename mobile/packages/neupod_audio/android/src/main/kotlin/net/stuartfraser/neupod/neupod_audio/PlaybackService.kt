// SPDX-License-Identifier: MPL-2.0

package net.stuartfraser.neupod.neupod_audio

import android.app.PendingIntent
import android.content.Intent
import androidx.annotation.OptIn
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DataSourceBitmapLoader
import androidx.media3.exoplayer.DefaultLoadControl
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import androidx.media3.session.CacheBitmapLoader
import androidx.media3.session.MediaSession
import androidx.media3.session.MediaSessionService
import com.google.common.util.concurrent.Futures
import com.google.common.util.concurrent.ListenableFuture
import com.google.common.util.concurrent.MoreExecutors
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

/**
 * Owns the ExoPlayer, the engine around it ([NeupodPlayer]) and its MediaSession (decision 0002).
 * Media3 runs it as a foreground service while playing and posts the media notification from the
 * session's state, which also drives the lock screen, Bluetooth and headset buttons. The session
 * wraps the engine, so the notification, the buttons and the app all follow the same rules, and
 * the engine's modes and counters live as long as the service, with or without a Flutter engine.
 * NeupodAudioPlugin keeps a MediaController connected (which keeps the service bound) and calls
 * the engine directly ([engine]: the same process, the main thread).
 */
@OptIn(UnstableApi::class)
class PlaybackService : MediaSessionService() {
    private var session: MediaSession? = null
    private var artExecutor: ExecutorService? = null
    private var routes: RouteMonitor? = null

    override fun onCreate() {
        super.onCreate()
        val dataSources = LocalDataSource.Factory(this)
        // Renderers (decoders and the audio sink) come from NeupodRenderersFactory.kt, extractors
        // (the Ogg trim) from NeupodExtractorsFactory.kt.
        val player = ExoPlayer.Builder(this, NeupodRenderersFactory(this))
            .setMediaSourceFactory(DefaultMediaSourceFactory(dataSources, NeupodExtractorsFactory()))
            .setAudioAttributes(
                AudioAttributes.Builder()
                    .setUsage(C.USAGE_MEDIA)
                    .setContentType(C.AUDIO_CONTENT_TYPE_MUSIC)
                    .build(),
                // handleAudioFocus, Media3's own: a permanent loss (another music app) pauses; a
                // transient one (a call) holds playback with the play intent kept and resumes when
                // focus comes back. playback_android_engine_test.dart pins both as they are today.
                true,
            )
            // Headphones unplugged pauses.
            .setHandleAudioBecomingNoisy(true)
            .setWakeMode(C.WAKE_MODE_LOCAL)
            // The skip-back rule: previous restarts the track from 4.0 s (SKIP_BACK_MAX_PREVIOUS_MS).
            .setMaxSeekToPreviousPositionMs(SKIP_BACK_MAX_PREVIOUS_MS)
            // The read-ahead, in the Java heap: TARGET_BUFFER_BYTES, not Media3's 12.5 MiB.
            .setLoadControl(DefaultLoadControl.Builder().setTargetBufferBytes(TARGET_BUFFER_BYTES).build())
            .build()
        // The engine: the firmware's queue rules, the modes and the counters (NeupodPlayer.kt).
        val neupod = NeupodPlayer(player, EndedQueueMarker(getSharedPreferences(EndedQueueMarker.PREFS, MODE_PRIVATE)))
        // Debug builds only: the PCM capture's marks (DebugTools, src/debug).
        neupod.startListener = DebugTools.entryStarted
        neupod.editListener = DebugTools.queueEdited
        // Debug builds only: log each audio decoder chosen (Mp3GaplessExtractor assumes the MP3 one
        // removes its own decoder delay, as c2.android and OMX.google do).
        DebugTools.watchDecoders(player)
        routes = RouteMonitor(this, player) { neupod.notifyChanged() }

        val executor = Executors.newSingleThreadExecutor().also { artExecutor = it }
        val artLoader = DataSourceBitmapLoader(MoreExecutors.listeningDecorator(executor), dataSources)
        val builder = MediaSession.Builder(this, neupod)
            .setCallback(SessionCallback())
            .setBitmapLoader(CacheBitmapLoader(artLoader))
        launchIntent()?.let(builder::setSessionActivity)
        session = builder.build()
        current = this
    }

    /** The engine, while the service runs. */
    val engine: NeupodPlayer?
        get() = session?.player as? NeupodPlayer

    /** The platform session's token: what the system UI and Bluetooth control it through. */
    val platformToken: android.media.session.MediaSession.Token?
        get() = session?.platformToken

    /** What the output is (route, rate, depth). */
    val output: EngineOutput
        get() = routes?.output ?: EngineOutput(route = EngineRoute.UNKNOWN)

    override fun onGetSession(controllerInfo: MediaSession.ControllerInfo): MediaSession? = session

    override fun onDestroy() {
        if (current === this) current = null
        routes?.release()
        routes = null
        session?.run {
            player.release()
            release()
        }
        session = null
        artExecutor?.shutdown()
        artExecutor = null
        super.onDestroy()
    }

    /** Opens the app when the notification is tapped. */
    private fun launchIntent(): PendingIntent? {
        val intent = packageManager.getLaunchIntentForPackage(packageName) ?: return null
        intent.flags = Intent.FLAG_ACTIVITY_SINGLE_TOP
        return PendingIntent.getActivity(
            this,
            0,
            intent,
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
    }

    private inner class SessionCallback : MediaSession.Callback {
        /**
         * Other apps' controllers (the system UI, Bluetooth, Android Auto) may play, pause, seek,
         * skip and set repeat, but not edit the queue or shuffle it: the queue is the app's, and
         * shuffle is a Dart rule (the engine reports shuffle off). No controller, this app's
         * included, may change the speed, the pitch or the player's volume (that would process
         * the samples) or set the device volume through the session (the system volume is the
         * system's): NeupodPlayer.NO_PROCESSING_COMMANDS.
         */
        override fun onConnectAsync(
            session: MediaSession,
            controller: MediaSession.ControllerInfo,
        ): ListenableFuture<MediaSession.ConnectionResult> {
            val base = MediaSession.ConnectionResult.AcceptedResultBuilder(session, controller).build()
            val commands = base.availablePlayerCommands.buildUpon()
                .remove(Player.COMMAND_SET_SHUFFLE_MODE)
                .removeAll(*NeupodPlayer.NO_PROCESSING_COMMANDS)
            if (controller.packageName != packageName) {
                commands.removeAll(Player.COMMAND_CHANGE_MEDIA_ITEMS, Player.COMMAND_SET_MEDIA_ITEM)
            }
            return Futures.immediateFuture(
                MediaSession.ConnectionResult.AcceptedResultBuilder(session, controller)
                    .setAvailableSessionCommands(base.availableSessionCommands)
                    .setAvailablePlayerCommands(commands.build())
                    .build(),
            )
        }

        /**
         * A MediaController's items arrive without their URI (Media3 strips the local configuration
         * when it crosses the session boundary), so the plugin carries it in the request metadata
         * and it is restored here. Only this app may set the queue: the service is exported so the
         * system UI and Bluetooth can control it, not so other apps can make it open their URIs.
         */
        override fun onAddMediaItems(
            mediaSession: MediaSession,
            controller: MediaSession.ControllerInfo,
            mediaItems: MutableList<MediaItem>,
        ): ListenableFuture<MutableList<MediaItem>> {
            if (controller.packageName != packageName) {
                return Futures.immediateFailedFuture(UnsupportedOperationException("queue is app-only"))
            }
            val resolved = mediaItems.map { item ->
                val uri = item.requestMetadata.mediaUri ?: item.localConfiguration?.uri
                if (uri == null) item else item.buildUpon().setUri(uri).build()
            }
            return Futures.immediateFuture(resolved.toMutableList())
        }
    }

    companion object {
        /**
         * The firmware's skip-back rule (`pq_prev`) counts whole seconds: it restarts when
         * floor(position s) > 3, so from 4.0 s. Media3 goes to the previous item while the position
         * is at most this, and restarts above it: 3999 ms makes 3.999 s go back and 4.000 s restart.
         * NeupodPlayer applies the rule itself with this boundary (on the first item it always
         * restarts, never wrapping, whatever the repeat mode).
         */
        const val SKIP_BACK_MAX_PREVIOUS_MS = 3999L

        /**
         * How much of the files ahead Media3 holds, in byte arrays on the Java heap. Its default for
         * audio is at least 12.5 MiB (`DefaultLoadControl.DEFAULT_MIN_BUFFER_SIZE`), reached by any
         * file of 2 Mbit/s or more within its 50 s local read-ahead (24-bit WAV and FLAC, every
         * hi-res file). CI's API 29 emulator gives the app a 16 MiB heap, which that read-ahead
         * alone nearly fills: run 46734082322 died of OutOfMemoryError on the playback thread at a
         * 192 kHz FLAC, after the loader had already run out at a 24-bit WAV. The files are local, so read-ahead buys nothing but cover for
         * a slow read: 4 MiB is 5 s of 24/192 FLAC, 1.4 s of 32-bit 384 kHz WAV, and Media3 still
         * loads at least 1 s whatever the size (local playback puts time first).
         */
        const val TARGET_BUFFER_BYTES = 4 * 1024 * 1024

        /** The running service (one per process), for the plugin; null when there is none. */
        @Volatile
        var current: PlaybackService? = null
            private set
    }
}
