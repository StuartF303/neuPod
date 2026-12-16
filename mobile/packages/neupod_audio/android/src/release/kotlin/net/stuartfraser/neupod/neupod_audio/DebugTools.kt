// SPDX-License-Identifier: MPL-2.0

package net.stuartfraser.neupod.neupod_audio

import android.content.Context
import androidx.annotation.OptIn
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.audio.AudioSink
import androidx.media3.exoplayer.audio.DefaultAudioSink
import androidx.media3.session.MediaController
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.CoroutineScope

/**
 * The release (and profile) build's DebugTools: none. The PCM capture and the engine test hooks
 * are in src/debug and are not compiled into this build; the plugin answers `unavailable`.
 */
@OptIn(UnstableApi::class)
internal object DebugTools {
    const val ENABLED = false

    fun audioSink(builder: DefaultAudioSink.Builder): AudioSink = builder.build()

    val entryStarted: ((String) -> Unit)? = null

    val queueEdited: ((String?, Long) -> Unit)? = null

    @Suppress("UNUSED_PARAMETER")
    fun watchDecoders(player: ExoPlayer) = Unit

    @Suppress("UNUSED_PARAMETER")
    fun startCapture(path: String, maxDurationMs: Long, afterFlush: Boolean): Unit =
        throw FlutterError("unavailable", "PCM capture is debug-only", null)

    fun stopCapture(): PcmCapture? = null

    @Suppress("UNUSED_PARAMETER")
    fun testHooks(
        engine: suspend () -> NeupodPlayer,
        controller: suspend () -> MediaController,
        reconnect: suspend () -> Unit,
        scope: CoroutineScope,
        context: Context,
    ): MethodChannel.MethodCallHandler? = null
}
