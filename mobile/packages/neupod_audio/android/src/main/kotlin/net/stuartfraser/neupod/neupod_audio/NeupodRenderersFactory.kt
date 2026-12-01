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
import androidx.media3.exoplayer.audio.MediaCodecAudioRenderer
import androidx.media3.exoplayer.mediacodec.MediaCodecSelector

/**
 * The renderers [PlaybackService]'s ExoPlayer is built with: Media3's defaults, with these changes.
 *
 * The seam for audio work that must not edit the service (decision 0014):
 * - **Decoders** Android lacks go in their own files and are added in [buildAudioRenderers]. The
 *   ALAC renderer (Apple's decoder as a Media3 decoder, decision 0001) goes ahead of the MediaCodec
 *   renderer, so it is chosen for ALAC on every phone, whatever the phone's own codecs claim.
 * - **The MediaCodec renderer** is [Mp3AwareAudioRenderer]: Media3's, with the MP3 decoders that
 *   remove their own delay preferred and the MP3 delay and padding set for the decoder chosen
 *   (decision 0018). Every other format is decoded as Media3 does it.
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
        val built = ArrayList<Renderer>()
        super.buildAudioRenderers(
            context,
            extensionRendererMode,
            mediaCodecSelector,
            enableDecoderFallback,
            audioSink,
            eventHandler,
            eventListener,
            built,
        )
        // Media3's MediaCodec renderer becomes Mp3AwareAudioRenderer, in its place and with the same
        // arguments: MP3's sink delay and padding match the decoder chosen (decision 0018). Built after
        // super's, so it is the renderer the sink reports to, as super's was.
        for (renderer in built) {
            out.add(
                if (renderer.javaClass == MediaCodecAudioRenderer::class.java) {
                    Mp3AwareAudioRenderer(
                        context,
                        codecAdapterFactory,
                        mediaCodecSelector,
                        enableDecoderFallback,
                        eventHandler,
                        eventListener,
                        audioSink,
                    )
                } else {
                    renderer
                },
            )
        }
    }

    /**
     * Media3's DefaultAudioSink with float output on, so 24-bit and 32-bit decodes reach the
     * AudioTrack whole instead of cut to 16 bits (constitution V: no processing). With it on,
     * Media3 also asks MediaCodec decoders for float where they can give it (the platform FLAC
     * decoder does; 16-bit samples are exact in float); 16-bit integer PCM stays 16-bit. In a
     * debug build DebugTools (src/debug) adds the PCM capture; a release build has none of it.
     */
    override fun buildAudioSink(
        context: Context,
        enableFloatOutput: Boolean,
        enableAudioOutputPlaybackParams: Boolean,
    ): AudioSink? = DebugTools.audioSink(
        androidx.media3.exoplayer.audio.DefaultAudioSink.Builder(context)
            .setEnableFloatOutput(true)
            .setEnableAudioOutputPlaybackParameters(enableAudioOutputPlaybackParams),
    )
}
