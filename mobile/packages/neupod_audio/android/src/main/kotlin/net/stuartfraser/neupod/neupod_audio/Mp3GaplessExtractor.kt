// SPDX-License-Identifier: MPL-2.0

package net.stuartfraser.neupod.neupod_audio

import androidx.annotation.OptIn
import androidx.media3.common.DataReader
import androidx.media3.common.Format
import androidx.media3.common.ParserException
import androidx.media3.common.util.ParsableByteArray
import androidx.media3.common.util.UnstableApi
import androidx.media3.extractor.Extractor
import androidx.media3.extractor.ExtractorInput
import androidx.media3.extractor.ExtractorOutput
import androidx.media3.extractor.GaplessInfoHolder
import androidx.media3.extractor.Id3Peeker
import androidx.media3.extractor.MpegAudioUtil
import androidx.media3.extractor.PositionHolder
import androidx.media3.extractor.SeekMap
import androidx.media3.extractor.SniffFailure
import androidx.media3.extractor.TrackOutput
import androidx.media3.extractor.metadata.id3.Id3Decoder
import java.io.EOFException

/**
 * Media3's Mp3Extractor, with the LAME header's own encoder delay and padding attached to the Format for the renderer
 * (decisions 0014, gapless, and 0018).
 *
 * A LAME (or FFmpeg) Info/Xing header gives the encoder's delay and padding, in samples of the source. An MP3 decoder
 * adds a delay of its own, 529 samples, and Media3 1.11's Mp3Extractor adds those 529 to the delay it puts in the
 * Format (and takes them from the padding), for a decoder whose output still holds them, as FFmpeg's does. Android's
 * software MP3 decoder has already removed them: c2.android.mp3.decoder cuts 529 samples off its first output and
 * appends 529 zeros at the end of the stream ("This essentially makes this decoder have zero delay, which the rest of
 * the pipeline assumes", AOSP C2SoftMp3Dec.cpp), and the framework's own MediaExtractor hands MediaCodec the LAME
 * values unchanged. So with Media3's values the sink trimmed 529 frames too many at the start and 529 too few at the
 * end: the track kept its length, but its first 529 frames (12 ms) of the source were lost and 529 frames of padding
 * played at its end; a gapless join had A's padding, then B without its first 529 frames. Measured on the API 29 and
 * 36 emulators: 46080 frames out of the decoder for a 44100-frame source with delay 576 and padding 1404, the source's
 * frame 0 at the decoder's frame 576.
 *
 * Which values are right depends on the decoder, which is chosen after the extractor has run. So this reads the LAME
 * header itself (peeking, so the input does not move) and, when the Format's delay and padding are the ones
 * Mp3Extractor derived from it, attaches the header's own values as the Format's custom data ([LameGapless]); the
 * Format's delay and padding stay Mp3Extractor's. The renderer ([Mp3AwareAudioRenderer]) gives the sink the header's
 * values only when the decoder it chose is one known to remove its own delay ([Mp3Decoders]). Delay and padding taken
 * from an iTunSMPB comment, or a header from another encoder, get nothing attached.
 */
@OptIn(UnstableApi::class)
internal class Mp3GaplessExtractor(private val delegate: Extractor) : Extractor {
    private var checked = false
    private var lame: LameGapless? = null

    override fun sniff(input: ExtractorInput): Boolean = delegate.sniff(input)

    override fun getSniffFailureDetails(): List<SniffFailure> = delegate.sniffFailureDetails

    override fun init(output: ExtractorOutput) = delegate.init(Output(output))

    override fun read(input: ExtractorInput, seekPosition: PositionHolder): Int {
        if (!checked) {
            checked = true
            if (input.position == 0L) {
                lame = try {
                    readLameGapless(input)
                } catch (_: EOFException) {
                    null
                } catch (_: ParserException) {
                    null
                } catch (_: RuntimeException) {
                    // Damaged header data: the stream plays with Mp3Extractor's values.
                    null
                } finally {
                    input.resetPeekPosition()
                }
            }
        }
        return delegate.read(input, seekPosition)
    }

    override fun seek(position: Long, timeUs: Long) = delegate.seek(position, timeUs)

    override fun release() = delegate.release()

    override fun getUnderlyingImplementation(): Extractor = delegate.underlyingImplementation

    private inner class Output(private val output: ExtractorOutput) : ExtractorOutput {
        override fun track(id: Int, type: Int): TrackOutput = Track(output.track(id, type))

        override fun endTracks() = output.endTracks()

        override fun seekMap(seekMap: SeekMap) = output.seekMap(seekMap)
    }

    private inner class Track(private val track: TrackOutput) : TrackOutput {
        override fun format(format: Format) = track.format(lame?.attachTo(format) ?: format)

        override fun durationUs(durationUs: Long) = track.durationUs(durationUs)

        override fun sampleData(input: DataReader, length: Int, allowEndOfInput: Boolean, sampleDataPart: Int): Int =
            track.sampleData(input, length, allowEndOfInput, sampleDataPart)

        override fun sampleData(data: ParsableByteArray, length: Int, sampleDataPart: Int) =
            track.sampleData(data, length, sampleDataPart)

        override fun sampleMetadata(
            timeUs: Long,
            flags: Int,
            size: Int,
            offset: Int,
            cryptoData: TrackOutput.CryptoData?,
        ) = track.sampleMetadata(timeUs, flags, size, offset, cryptoData)
    }
}

/** A LAME header's encoder delay and padding, as written in the file. */
internal data class LameGapless(val delay: Int, val padding: Int) {
    /**
     * [format] with the header's own delay and padding, if its are the ones Mp3Extractor derived from this header
     * (the header's plus the decoder's 529 samples); otherwise [format] unchanged.
     */
    fun forPlatformDecoder(format: Format): Format {
        if (!derivedFromThis(format)) return format
        return format.buildUpon().setEncoderDelay(delay).setEncoderPadding(padding).build()
    }

    /**
     * [format] with this header attached as its custom data, if its delay and padding are the ones Mp3Extractor
     * derived from this header and it carries no custom data yet; otherwise [format] unchanged. The delay and padding
     * stay Mp3Extractor's: the renderer changes them for a decoder that needs it ([Mp3Decoders.sinkFormat]).
     */
    fun attachTo(format: Format): Format {
        if (!derivedFromThis(format) || format.customData != null) return format
        return format.buildUpon().setCustomData(this).build()
    }

    /** Whether [format]'s delay and padding are Mp3Extractor's for this header: plus and minus the decoder's 529. */
    private fun derivedFromThis(format: Format): Boolean =
        format.encoderDelay == delay + DECODER_DELAY && format.encoderPadding == maxOf(0, padding - DECODER_DELAY)

    companion object {
        /** An MP3 decoder's own delay (528 + 1 samples), which Android's software decoder removes itself. */
        const val DECODER_DELAY = 529
    }
}

/** The ID3 frames iTunSMPB can be in (comments), the ones Mp3Extractor also reads for it. */
private val COMMENT_FRAMES = Id3Decoder.FramePredicate { major, id0, id1, id2, id3 ->
    id0 == 'C'.code && id1 == 'O'.code && id2 == 'M'.code && (id3 == 'M'.code || major == 2)
}

/**
 * Peeks [input] (at its start) for an MP3 whose first frame is a LAME, Lavf or Lavc Info/Xing header with delay and
 * padding fields, and returns them; null for anything else, or where an iTunSMPB comment gives the gapless values
 * (Mp3Extractor prefers those). The input's peek position is left wherever it got to.
 */
@OptIn(UnstableApi::class)
internal fun readLameGapless(input: ExtractorInput): LameGapless? {
    val id3 = Id3Peeker().peekId3Data(input, COMMENT_FRAMES, /* maxTagPeekBytes= */ 0)
    if (id3 != null && GaplessInfoHolder().setFromMetadata(id3)) return null
    val head = ParsableByteArray(4)
    if (!input.peekFully(head.data, 0, 4, /* allowEndOfInput= */ true)) return null
    val headerData = head.readInt()
    val header = MpegAudioUtil.Header()
    if (!header.setForHeaderData(headerData)) return null
    val frame = ParsableByteArray(header.frameSize)
    System.arraycopy(head.data, 0, frame.data, 0, 4)
    if (!input.peekFully(frame.data, 4, header.frameSize - 4, /* allowEndOfInput= */ true)) return null
    return parseLameGapless(header, frame)
}

/** The delay and padding of a LAME/Lavf/Lavc Info or Xing header in [frame] (the whole first frame), or null. */
@OptIn(UnstableApi::class)
internal fun parseLameGapless(header: MpegAudioUtil.Header, frame: ParsableByteArray): LameGapless? {
    // Where the Info/Xing tag sits: after the side information (as Mp3Extractor finds it).
    val xingBase = if (header.version and 1 != 0) {
        if (header.channels != 1) 36 else 21
    } else {
        if (header.channels != 1) 21 else 13
    }
    if (frame.limit() < xingBase + 8) return null
    frame.setPosition(xingBase)
    val tag = frame.readString(4)
    if (tag != "Xing" && tag != "Info") return null
    val flags = frame.readInt()
    var skip = 0
    if (flags and 0x01 != 0) skip += 4 // frame count
    if (flags and 0x02 != 0) skip += 4 // byte count
    if (flags and 0x04 != 0) skip += 100 // table of contents
    if (flags and 0x08 != 0) skip += 4 // quality
    // Encoder (9), revision and VBR method (1), low-pass (1), ReplayGain (8), flags and ATH (1), bitrate (1),
    // then delay and padding (12 bits each).
    if (frame.bytesLeft() < skip + 9 + 1 + 1 + 8 + 1 + 1 + 3) return null
    frame.skipBytes(skip)
    val encoder = frame.readString(9)
    if (!encoder.startsWith("LAME") && !encoder.startsWith("Lavf") && !encoder.startsWith("Lavc")) return null
    frame.skipBytes(1 + 1 + 8 + 1 + 1)
    val delayAndPadding = frame.readUnsignedInt24()
    return LameGapless(delay = delayAndPadding shr 12, padding = delayAndPadding and 0xfff)
}
