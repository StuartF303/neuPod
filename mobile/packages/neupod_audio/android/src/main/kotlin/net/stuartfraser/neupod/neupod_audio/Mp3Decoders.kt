// SPDX-License-Identifier: MPL-2.0

package net.stuartfraser.neupod.neupod_audio

import android.content.Context
import android.media.MediaFormat
import android.os.Handler
import androidx.annotation.OptIn
import androidx.media3.common.Format
import androidx.media3.common.MimeTypes
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.audio.AudioRendererEventListener
import androidx.media3.exoplayer.audio.AudioSink
import androidx.media3.exoplayer.audio.MediaCodecAudioRenderer
import androidx.media3.exoplayer.mediacodec.MediaCodecAdapter
import androidx.media3.exoplayer.mediacodec.MediaCodecSelector

/**
 * Which MP3 decoders get the LAME header's own delay and padding (decision 0018).
 *
 * [Mp3GaplessExtractor] leaves the Format's delay and padding as Mp3Extractor derived them (the header's plus an MP3
 * decoder's 529-sample delay) and attaches the header's own values as the Format's custom data ([LameGapless]). Which
 * pair is right depends on the decoder: the platform's software decoders remove those 529 samples themselves, so they
 * need the header's own values; a decoder that keeps them needs Mp3Extractor's. The renderer decides once the decoder
 * is chosen ([Mp3AwareAudioRenderer]), and the MP3 decoder list puts the known software decoders first, so they are
 * the ones chosen wherever they exist.
 */
@OptIn(UnstableApi::class)
internal object Mp3Decoders {
    /**
     * Decoders known to remove their own 529-sample delay (AOSP C2SoftMp3Dec.cpp: it cuts 529 samples off its first
     * output and appends 529 zeros at the end of the stream; OMX.google.mp3.decoder is the same software decoder
     * through OMX, and on Android 10+ an alias of the Codec 2 one).
     */
    val STRIPS_OWN_DELAY: Set<String> = setOf("c2.android.mp3.decoder", "OMX.google.mp3.decoder")

    fun stripsOwnDelay(decoderName: String?): Boolean = decoderName in STRIPS_OWN_DELAY

    /**
     * [decoders] for [mimeType], with the [STRIPS_OWN_DELAY] decoders first when it is MP3 (the rest keep their
     * order); any other type unchanged.
     */
    fun <T> preferred(mimeType: String?, decoders: List<T>, name: (T) -> String): List<T> {
        if (mimeType != MimeTypes.AUDIO_MPEG) return decoders
        val (known, other) = decoders.partition { stripsOwnDelay(name(it)) }
        return if (known.isEmpty() || other.isEmpty()) decoders else known + other
    }

    /** [base] with the MP3 decoders reordered by [preferred]. */
    fun selector(base: MediaCodecSelector): MediaCodecSelector =
        MediaCodecSelector { mimeType, requiresSecureDecoder, requiresTunnelingDecoder ->
            preferred(mimeType, base.getDecoderInfos(mimeType, requiresSecureDecoder, requiresTunnelingDecoder)) {
                it.name
            }
        }

    /**
     * The Format the audio sink should get for samples of [format] decoded by [decoderName] (null: no decoder, as in
     * bypass). The header's own delay and padding where the extractor found a LAME header and the decoder is one of
     * [STRIPS_OWN_DELAY]; otherwise [format] itself, with Mp3Extractor's values.
     */
    fun sinkFormat(format: Format, decoderName: String?): Format {
        val lame = format.customData as? LameGapless ?: return format
        if (format.sampleMimeType != MimeTypes.AUDIO_MPEG || !stripsOwnDelay(decoderName)) return format
        return lame.forPlatformDecoder(format)
    }
}

/**
 * Media3's MediaCodecAudioRenderer, giving the sink the delay and padding that match the MP3 decoder in use
 * ([Mp3Decoders.sinkFormat]). Every other format, and MP3 on any other decoder, reaches the sink as Media3 makes it.
 */
@OptIn(UnstableApi::class)
internal class Mp3AwareAudioRenderer(
    context: Context,
    codecAdapterFactory: MediaCodecAdapter.Factory,
    mediaCodecSelector: MediaCodecSelector,
    enableDecoderFallback: Boolean,
    eventHandler: Handler?,
    eventListener: AudioRendererEventListener?,
    audioSink: AudioSink,
) : MediaCodecAudioRenderer(
    context,
    codecAdapterFactory,
    Mp3Decoders.selector(mediaCodecSelector),
    enableDecoderFallback,
    eventHandler,
    eventListener,
    audioSink,
) {
    // The sink takes its delay and padding from this Format (MediaCodecAudioRenderer 1.11.1); it is called with each
    // new stream's Format, a gapless join's included, with the codec that decodes it already chosen.
    override fun onOutputFormatChanged(format: Format, mediaFormat: MediaFormat?) =
        super.onOutputFormatChanged(Mp3Decoders.sinkFormat(format, codecInfo?.name), mediaFormat)
}
