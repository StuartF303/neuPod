// SPDX-License-Identifier: MPL-2.0

package net.stuartfraser.neupod.neupod_audio

import androidx.annotation.OptIn
import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.common.util.UnstableApi
import androidx.media3.common.util.Util
import androidx.media3.decoder.DecoderException
import androidx.media3.decoder.DecoderInputBuffer
import androidx.media3.decoder.SimpleDecoder
import androidx.media3.decoder.SimpleDecoderOutputBuffer
import java.nio.ByteBuffer

/**
 * Apple's ALAC decoder (Apache-2.0, `src/main/cpp/alac`) as a Media3 decoder (decision 0016).
 *
 * Each input buffer is one ALAC packet, as Media3's MP4 extractor gives it; the cookie is the
 * format's initialization data (the `alac` box body). The output is the file's own PCM, at its own
 * rate and depth: 16-bit as [C.ENCODING_PCM_16BIT], 20-bit and 24-bit as [C.ENCODING_PCM_24BIT]
 * (20-bit left-aligned, as Apple's decoder writes it). Nothing is resampled, dithered or truncated
 * here; whether 24-bit reaches the output intact is the audio sink's business (float output).
 *
 * [endFrame], when set, is the frame (counted from the stream's first, priming included) where the
 * audio ends: output past it is dropped. [AlacAudioRenderer] sets it from `iTunSMPB` (see
 * [AlacGapless]), because that padding counts whole packets while the decoder already returns a
 * short last packet.
 *
 * A packet that does not decode fails the decoder, so a damaged file fails as other unplayable
 * files do (EngineEvent.errorMessage), rather than playing on with holes.
 */
@OptIn(UnstableApi::class)
class AlacDecoder private constructor(
    private var handle: Long,
    /** The stream's configuration, from the cookie. */
    val config: AlacConfig,
    format: Format,
    numInputBuffers: Int,
    numOutputBuffers: Int,
    private val endFrame: Long,
    private val streamOffsetUs: Long,
) : SimpleDecoder<DecoderInputBuffer, SimpleDecoderOutputBuffer, AlacDecoderException>(
        // SimpleDecoder fills the arrays itself (createInputBuffer, createOutputBuffer).
        @Suppress("UNCHECKED_CAST") (arrayOfNulls<DecoderInputBuffer>(numInputBuffers) as Array<DecoderInputBuffer>),
        @Suppress("UNCHECKED_CAST") (arrayOfNulls<SimpleDecoderOutputBuffer>(numOutputBuffers) as Array<SimpleDecoderOutputBuffer>),
    ) {
    /**
     * Opens the native decoder before [SimpleDecoder] starts its decode thread, so a stream that
     * cannot be opened throws without leaving a thread behind.
     */
    constructor(
        format: Format,
        numInputBuffers: Int,
        numOutputBuffers: Int,
        endFrame: Long = NO_END,
        streamOffsetUs: Long = 0,
    ) : this(open(format), format, numInputBuffers, numOutputBuffers, endFrame, streamOffsetUs)

    private constructor(
        opened: Pair<Long, AlacConfig>,
        format: Format,
        numInputBuffers: Int,
        numOutputBuffers: Int,
        endFrame: Long,
        streamOffsetUs: Long,
    ) : this(opened.first, opened.second, format, numInputBuffers, numOutputBuffers, endFrame, streamOffsetUs)

    init {
        val maxInput = if (format.maxInputSize != Format.NO_VALUE) format.maxInputSize else DEFAULT_INPUT_SIZE
        setInitialInputBufferSize(maxInput)
    }

    /** The PCM this decoder outputs. */
    val outputFormat: Format
        get() = Util.getPcmFormat(config.pcmEncoding, config.channels, config.sampleRate)

    override fun getName(): String = NAME

    override fun createInputBuffer(): DecoderInputBuffer =
        DecoderInputBuffer(DecoderInputBuffer.BUFFER_REPLACEMENT_MODE_DIRECT)

    override fun createOutputBuffer(): SimpleDecoderOutputBuffer =
        SimpleDecoderOutputBuffer { releaseOutputBuffer(it) }

    override fun createUnexpectedDecodeException(error: Throwable): AlacDecoderException =
        AlacDecoderException("Unexpected ALAC decode error", error)

    override fun decode(
        inputBuffer: DecoderInputBuffer,
        outputBuffer: SimpleDecoderOutputBuffer,
        reset: Boolean,
    ): AlacDecoderException? {
        // ALAC packets are independent: nothing carries over, so a reset (after a seek) needs nothing.
        val input = inputBuffer.data ?: return AlacDecoderException("No input data")
        val output = outputBuffer.init(inputBuffer.timeUs, config.frameLength * config.bytesPerFrame)
        val result = AlacNative.nativeDecode(handle, input, input.limit(), output)
        if (result < 0) return AlacDecoderException("ALAC packet did not decode (error $result)")
        val bytes = bytesBeforeEnd(inputBuffer.timeUs, result)
        output.position(0)
        output.limit(bytes)
        if (bytes == 0) outputBuffer.shouldBeSkipped = true
        return null
    }

    /**
     * The bytes of a packet starting at [timeUs] that lie before [endFrame]. Input timestamps are the player's
     * renderer time: the stream's own time plus [streamOffsetUs] (ExoPlayer starts its renderers at a large offset).
     */
    private fun bytesBeforeEnd(timeUs: Long, decodedBytes: Int): Int {
        if (endFrame == NO_END) return decodedBytes
        val startFrame = Math.round((timeUs - streamOffsetUs).toDouble() * config.sampleRate / C.MICROS_PER_SECOND)
        val frames = (endFrame - startFrame).coerceIn(0L, (decodedBytes / config.bytesPerFrame).toLong())
        return frames.toInt() * config.bytesPerFrame
    }

    override fun release() {
        super.release()
        AlacNative.nativeClose(handle)
        handle = 0L
    }

    companion object {
        /** The decoder's name, as Media3 reports it. */
        const val NAME = "neupod-alac"

        /** No [endFrame]: every decoded frame is output. */
        const val NO_END = -1L

        /** Used when the extractor gives no maximum sample size. */
        private const val DEFAULT_INPUT_SIZE = 64 * 1024

        private fun open(format: Format): Pair<Long, AlacConfig> {
            if (!AlacNative.isAvailable) throw AlacDecoderException("The ALAC library did not load")
            val cookie = format.initializationData.firstOrNull()
                ?: throw AlacDecoderException("No ALAC magic cookie")
            val handle = AlacNative.nativeOpen(cookie)
            if (handle == 0L) throw AlacDecoderException("Unsupported ALAC configuration")
            return handle to AlacConfig.of(AlacNative.nativeConfig(handle))
        }
    }
}

/** An ALAC stream's configuration, as the decoder read it from the cookie. */
data class AlacConfig(
    val sampleRate: Int,
    val channels: Int,
    val bitDepth: Int,
    val frameLength: Int,
    val bytesPerFrame: Int,
) {
    /** 16-bit stays 16-bit; 20-bit and 24-bit are 24-bit PCM. */
    @get:OptIn(UnstableApi::class)
    val pcmEncoding: Int
        get() = if (bitDepth == 16) C.ENCODING_PCM_16BIT else C.ENCODING_PCM_24BIT

    companion object {
        fun of(values: IntArray): AlacConfig =
            AlacConfig(values[0], values[1], values[2], values[3], values[4])
    }
}

/** An ALAC stream the decoder cannot open, or a packet it cannot decode. */
@OptIn(UnstableApi::class)
class AlacDecoderException(message: String, cause: Throwable? = null) : DecoderException(message, cause)

/** The JNI side, `libneupod_alac.so` (`src/main/cpp/alac_jni.c`). */
object AlacNative {
    /** False if the native library did not load: the renderer then declines ALAC. */
    val isAvailable: Boolean = try {
        System.loadLibrary("neupod_alac")
        true
    } catch (e: UnsatisfiedLinkError) {
        false
    }

    /** A decoder for [cookie], or 0 if the decoder does not take this configuration. */
    @JvmStatic external fun nativeOpen(cookie: ByteArray): Long

    /** Sample rate, channels, bit depth, frame length, output bytes per frame. */
    @JvmStatic external fun nativeConfig(handle: Long): IntArray

    /**
     * Decodes one packet of [inSize] bytes from direct [input] into direct [output] (zeroed first); PCM bytes
     * written, or negative. The packet is copied into a bounded scratch buffer first (alac_jni.c), so any bytes,
     * however damaged, are safe to pass.
     */
    @JvmStatic external fun nativeDecode(handle: Long, input: ByteBuffer, inSize: Int, output: ByteBuffer): Int

    @JvmStatic external fun nativeClose(handle: Long)
}
