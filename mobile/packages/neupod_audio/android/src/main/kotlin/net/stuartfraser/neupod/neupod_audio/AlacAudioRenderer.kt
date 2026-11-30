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
import androidx.media3.exoplayer.DecoderReuseEvaluation
import androidx.media3.exoplayer.audio.AudioRendererEventListener
import androidx.media3.exoplayer.audio.AudioSink
import androidx.media3.exoplayer.audio.DecoderAudioRenderer
import androidx.media3.exoplayer.audio.ForwardingAudioSink
import androidx.media3.exoplayer.source.MediaSource
import androidx.media3.extractor.metadata.id3.CommentFrame
import androidx.media3.extractor.metadata.id3.InternalFrame

/**
 * Plays ALAC with Apple's decoder ([AlacDecoder]) on every phone, whatever its own codecs claim
 * (decision 0016). [NeupodRenderersFactory] puts it ahead of the MediaCodec renderer, so for a stream
 * both take, this one is chosen. A stream it declines (more than two channels, 32-bit, a cookie it
 * cannot read) is left to the MediaCodec renderer, which plays it if the phone has a decoder.
 *
 * Gapless: Media3's MP4 extractor turns an edit list or `iTunSMPB` into the format's encoder delay
 * and padding, and [DecoderAudioRenderer] hands both to the audio sink, which trims them. The delay
 * is right either way, and so is an edit list's padding (counted from the sample table, which has
 * the real length of the short last packet). `iTunSMPB`'s padding is not: it counts whole packets
 * (afconvert's 44,100-frame file is 11 x 4096 frames less 956 of padding), but Apple's decoder
 * already returns the last packet short, so the sink would cut 956 real frames. For that case
 * ([AlacGapless]) the decoder ends the audio at `iTunSMPB`'s own length and the sink is told there
 * is no padding.
 */
@OptIn(UnstableApi::class)
class AlacAudioRenderer private constructor(
    eventHandler: Handler?,
    eventListener: AudioRendererEventListener?,
    audioSink: ItunesPaddingSink,
) : DecoderAudioRenderer<AlacDecoder>(eventHandler, eventListener, audioSink) {

    constructor(
        eventHandler: Handler?,
        eventListener: AudioRendererEventListener?,
        audioSink: AudioSink,
    ) : this(eventHandler, eventListener, ItunesPaddingSink(audioSink))

    /** The renderer-time offset of the stream being read; a decoder is made for each stream (no reuse). */
    private var streamOffsetUs = 0L

    override fun getName(): String = TAG

    override fun onStreamChanged(
        formats: Array<out Format>,
        startPositionUs: Long,
        offsetUs: Long,
        mediaPeriodId: MediaSource.MediaPeriodId,
    ) {
        super.onStreamChanged(formats, startPositionUs, offsetUs, mediaPeriodId)
        streamOffsetUs = offsetUs
    }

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
        AlacDecoder(format, NUM_BUFFERS, NUM_BUFFERS, AlacGapless.endFrame(format) ?: AlacDecoder.NO_END, streamOffsetUs)

    override fun getOutputFormat(decoder: AlacDecoder): Format = decoder.outputFormat

    /**
     * Never reuse a decoder across formats: its end point ([AlacGapless.endFrame]) and stream offset
     * are fixed when it is made, for the one stream it decodes. This is also Media3's default today;
     * it is stated here because the end point depends on it.
     */
    override fun canReuseDecoder(decoderName: String, oldFormat: Format, newFormat: Format): DecoderReuseEvaluation =
        DecoderReuseEvaluation(
            decoderName,
            oldFormat,
            newFormat,
            DecoderReuseEvaluation.REUSE_RESULT_NO,
            DecoderReuseEvaluation.DISCARD_REASON_REUSE_NOT_IMPLEMENTED,
        )

    /**
     * The sink as given, except that a stream whose padding came from `iTunSMPB` is configured with
     * none: its decoder already stopped at the right frame, or, when `iTunSMPB` gives no length,
     * returned the short last packet as it is (the sample table's length), which is the better of the
     * two (trimming whole-packet padding again would cut real audio).
     */
    private class ItunesPaddingSink(sink: AudioSink) : ForwardingAudioSink(sink) {
        override fun configure(audioSinkConfig: AudioSink.AudioSinkConfig) {
            val format = audioSinkConfig.format
            if (format.encoderPadding <= 0 || !AlacGapless.paddingIsItunes(format)) {
                super.configure(audioSinkConfig)
                return
            }
            @Suppress("DEPRECATION")
            val trimmed = AudioSink.AudioSinkConfig.Builder(format.buildUpon().setEncoderPadding(0).build())
                .setPreferredBufferSizeOverride(audioSinkConfig.preferredBufferSizeOverride)
                .setOutputChannelMapping(audioSinkConfig.outputChannelMapping)
                .setTimeline(audioSinkConfig.timeline)
                .setMediaPeriodId(audioSinkConfig.mediaPeriodId)
                .build()
            super.configure(trimmed)
        }
    }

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

/**
 * `iTunSMPB` (` 00000000 delay padding length ...`, hexadecimal) as an ALAC stream's end.
 *
 * Media3 takes the format's encoder delay and padding from `iTunSMPB`, unless the track has an edit
 * list it can use, which then wins (`BoxParser`). So the padding came from `iTunSMPB` exactly when
 * the format's delay and padding are `iTunSMPB`'s.
 */
@OptIn(UnstableApi::class)
object AlacGapless {
    private const val DOMAIN = "com.apple.iTunes"
    private const val DESCRIPTION = "iTunSMPB"
    // Media3's own pattern (GaplessInfoHolder) for the delay and padding, then the length if there is one.
    private val PATTERN = Regex("^ [0-9a-fA-F]{8} ([0-9a-fA-F]{8}) ([0-9a-fA-F]{8})(?: ([0-9a-fA-F]{16}))?")

    private class Smpb(val delay: Long, val padding: Long, val length: Long?)

    /** The first `iTunSMPB` whose delay and padding are the format's: where Media3 took them from. */
    private fun source(format: Format): Smpb? {
        val metadata = format.metadata ?: return null
        for (i in 0 until metadata.length()) {
            val text = when (val entry = metadata.get(i)) {
                is InternalFrame -> entry.text.takeIf { entry.domain == DOMAIN && entry.description == DESCRIPTION }
                is CommentFrame -> entry.text.takeIf { entry.description == DESCRIPTION }
                else -> null
            } ?: continue
            val match = PATTERN.find(text) ?: continue
            val delay = match.groupValues[1].toLongOrNull(16) ?: continue
            val padding = match.groupValues[2].toLongOrNull(16) ?: continue
            if (delay != format.encoderDelay.toLong() || padding != format.encoderPadding.toLong()) continue
            return Smpb(delay, padding, match.groupValues[3].toLongOrNull(16))
        }
        return null
    }

    /** Whether the format's delay and padding came from `iTunSMPB` (so the padding counts whole packets). */
    fun paddingIsItunes(format: Format): Boolean = source(format) != null

    /**
     * The frame where the audio ends (delay + length, counted from the stream's first frame), or
     * null when the format's padding did not come from `iTunSMPB` or it gives no length (or 0).
     */
    fun endFrame(format: Format): Long? {
        val smpb = source(format) ?: return null
        val length = smpb.length?.takeIf { it > 0 } ?: return null
        return smpb.delay + length
    }
}
