// SPDX-License-Identifier: MPL-2.0

package net.stuartfraser.neupod.neupod_audio

import android.os.Handler
import androidx.annotation.OptIn
import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.common.MimeTypes
import androidx.media3.common.util.UnstableApi
import androidx.media3.common.util.Util
import androidx.media3.decoder.CryptoConfig
import androidx.media3.exoplayer.audio.AudioRendererEventListener
import androidx.media3.exoplayer.audio.AudioSink
import androidx.media3.exoplayer.audio.DecoderAudioRenderer

/**
 * Plays ALAC with Apple's decoder ([AlacDecoder]) on every phone, whatever its own codecs claim
 * (decision 0016). [NeupodRenderersFactory] puts it ahead of the MediaCodec renderer, so for a stream
 * both take, this one is chosen. A stream it declines (more than two channels, 32-bit, a cookie it
 * cannot read) is left to the MediaCodec renderer, which plays it if the phone has a decoder.
 *
 * Gapless: the decoder only decodes. Media3's MP4 extractor turns the edit list (or `iTunSMPB`) into
 * the format's encoder delay and padding, and [DecoderAudioRenderer] hands those to the audio sink,
 * which trims them, as for every other format.
 */
@OptIn(UnstableApi::class)
class AlacAudioRenderer(
    eventHandler: Handler?,
    eventListener: AudioRendererEventListener?,
    audioSink: AudioSink,
) : DecoderAudioRenderer<AlacDecoder>(eventHandler, eventListener, audioSink) {

    override fun getName(): String = TAG

    override fun supportsFormatInternal(format: Format): Int {
        if (!MimeTypes.AUDIO_ALAC.equals(format.sampleMimeType, ignoreCase = true)) {
            return C.FORMAT_UNSUPPORTED_TYPE
        }
        if (!AlacNative.isAvailable) return C.FORMAT_UNSUPPORTED_TYPE
        val config = configOf(format) ?: return C.FORMAT_UNSUPPORTED_SUBTYPE
        val output = Util.getPcmFormat(
            config.pcmEncoding,
            config.channels,
            config.sampleRate,
        )
        return when {
            !sinkSupportsFormat(output) -> C.FORMAT_UNSUPPORTED_SUBTYPE
            format.cryptoType != C.CRYPTO_TYPE_NONE -> C.FORMAT_UNSUPPORTED_DRM
            else -> C.FORMAT_HANDLED
        }
    }

    override fun createDecoder(format: Format, cryptoConfig: CryptoConfig?): AlacDecoder =
        AlacDecoder(format, NUM_BUFFERS, NUM_BUFFERS)

    override fun getOutputFormat(decoder: AlacDecoder): Format = decoder.outputFormat

    private companion object {
        const val TAG = "AlacAudioRenderer"
        const val NUM_BUFFERS = 16

        /** The configuration the native decoder reads from the format's cookie, or null if it declines it. */
        fun configOf(format: Format): AlacConfig? {
            val cookie = format.initializationData.firstOrNull() ?: return null
            val handle = AlacNative.nativeOpen(cookie)
            if (handle == 0L) return null
            return try {
                AlacConfig.of(AlacNative.nativeConfig(handle))
            } finally {
                AlacNative.nativeClose(handle)
            }
        }
    }
}
