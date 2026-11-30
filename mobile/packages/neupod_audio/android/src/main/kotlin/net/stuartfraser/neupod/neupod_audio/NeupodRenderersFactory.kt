// SPDX-License-Identifier: MPL-2.0

package net.stuartfraser.neupod.neupod_audio

import android.content.Context
import android.os.Handler
import androidx.annotation.OptIn
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.Renderer
import androidx.media3.exoplayer.audio.AudioRendererEventListener
import androidx.media3.exoplayer.audio.AudioSink
import androidx.media3.exoplayer.mediacodec.MediaCodecSelector

/**
 * The renderers [PlaybackService]'s ExoPlayer is built with: Media3's defaults today.
 *
 * The seam for audio work that must not edit the service (decision 0014):
 * - **Decoders** Android lacks go in their own files and are added in [buildAudioRenderers]. The
 *   ALAC renderer (Apple's decoder as a Media3 decoder, decision 0001) goes ahead of the MediaCodec
 *   renderer, so it is chosen for ALAC on every phone, whatever the phone's own codecs claim.
 * - **The audio sink** is built in [buildAudioSink]: where float or 24-bit output, and the
 *   debug-only PCM capture (an audio processor that copies the PCM going to the AudioTrack), are
 *   added.
 */
@OptIn(UnstableApi::class)
class NeupodRenderersFactory(context: Context) : DefaultRenderersFactory(context) {
    override fun buildAudioRenderers(
        context: Context,
        extensionRendererMode: Int,
        mediaCodecSelector: MediaCodecSelector,
        enableDecoderFallback: Boolean,
        audioSink: AudioSink,
        eventHandler: Handler,
        eventListener: AudioRendererEventListener,
        out: ArrayList<Renderer>,
    ) {
        // ALAC with Apple's decoder first, so it wins over a phone's own ALAC codec (decision 0016);
        // a stream it declines falls through to the MediaCodec renderer that super adds.
        out.add(AlacAudioRenderer(eventHandler, eventListener, audioSink))
        super.buildAudioRenderers(
            context,
            extensionRendererMode,
            mediaCodecSelector,
            enableDecoderFallback,
            audioSink,
            eventHandler,
            eventListener,
            out,
        )
    }

    /**
     * Media3's DefaultAudioSink with float output on, so 24-bit and 32-bit decodes reach the
     * AudioTrack whole instead of cut to 16 bits (constitution V: no processing). With it on,
     * Media3 also asks MediaCodec decoders for float where they can give it (the platform FLAC
     * decoder does; 16-bit samples are exact in float); 16-bit integer PCM stays 16-bit. Only in
     * a debuggable app, the PCM capture: a TeeAudioProcessor that copies the 16-bit PCM going to
     * the AudioTrack to [PcmRecorder], and a wrapper around the sink that takes high-resolution
     * PCM (which float output sends past every processor) and tells it where streams start.
     */
    override fun buildAudioSink(
        context: Context,
        enableFloatOutput: Boolean,
        enableAudioOutputPlaybackParams: Boolean,
    ): AudioSink? {
        val debuggable = (context.applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE) != 0
        val builder = androidx.media3.exoplayer.audio.DefaultAudioSink.Builder(context)
            .setEnableFloatOutput(true)
            .setEnableAudioOutputPlaybackParameters(enableAudioOutputPlaybackParams)
        if (!debuggable) return builder.build()
        builder.setAudioProcessors(arrayOf(androidx.media3.exoplayer.audio.TeeAudioProcessor(PcmRecorder.bufferSink)))
        return PcmRecorder.wrap(builder.build())
    }
}
