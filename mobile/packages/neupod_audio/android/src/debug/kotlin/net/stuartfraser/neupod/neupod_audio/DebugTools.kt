// SPDX-License-Identifier: MPL-2.0

package net.stuartfraser.neupod.neupod_audio

import android.content.Context
import androidx.annotation.OptIn
import androidx.media3.common.util.Log
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.analytics.AnalyticsListener
import androidx.media3.exoplayer.audio.AudioSink
import androidx.media3.exoplayer.audio.DefaultAudioSink
import androidx.media3.exoplayer.audio.TeeAudioProcessor
import androidx.media3.session.MediaController
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.CoroutineScope

/**
 * The debug build's tools: the PCM capture ([PcmRecorder]) and the engine test hooks
 * ([EngineTestHooks]). This source set is compiled only into debug builds; the release (and
 * profile) build has src/release's DebugTools, which has none of it, so the capture and the
 * hooks are not in a release APK at all.
 */
@OptIn(UnstableApi::class)
internal object DebugTools {
    const val ENABLED = true

    /**
     * The sink with the capture: a TeeAudioProcessor (it passes the PCM through unchanged) and a
     * ForwardingAudioSink around the sink. Otherwise the release build's sink.
     */
    fun audioSink(builder: DefaultAudioSink.Builder): AudioSink {
        builder.setAudioProcessors(arrayOf(TeeAudioProcessor(PcmRecorder.bufferSink)))
        return PcmRecorder.wrap(builder.build())
    }

    val entryStarted: ((String) -> Unit)? = PcmRecorder::entryStarted

    val queueEdited: ((String?, Long) -> Unit)? = PcmRecorder::queueEdited

    /** Logs each audio decoder the player initializes, with the stream's sample type. */
    fun watchDecoders(player: ExoPlayer) = player.addAnalyticsListener(object : AnalyticsListener {
        override fun onAudioDecoderInitialized(
            eventTime: AnalyticsListener.EventTime,
            decoderName: String,
            initializedTimestampMs: Long,
            initializationDurationMs: Long,
        ) {
            Log.i("NeupodAudio", "audio decoder: $decoderName")
        }

        override fun onAudioInputFormatChanged(
            eventTime: AnalyticsListener.EventTime,
            format: androidx.media3.common.Format,
            decoderReuseEvaluation: androidx.media3.exoplayer.DecoderReuseEvaluation?,
        ) {
            Log.i(
                "NeupodAudio",
                "audio input: ${format.sampleMimeType}, delay ${format.encoderDelay}, padding ${format.encoderPadding}",
            )
        }
    })

    fun startCapture(path: String, maxDurationMs: Long, afterFlush: Boolean) =
        PcmRecorder.start(path, maxDurationMs, afterFlush)

    fun stopCapture(): PcmCapture? = PcmRecorder.stop()

    fun testHooks(
        engine: suspend () -> NeupodPlayer,
        controller: suspend () -> MediaController,
        reconnect: suspend () -> Unit,
        scope: CoroutineScope,
        context: Context,
    ): MethodChannel.MethodCallHandler? = EngineTestHooks(engine, controller, reconnect, scope, context)
}
