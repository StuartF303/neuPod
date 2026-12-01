// SPDX-License-Identifier: MPL-2.0

package net.stuartfraser.neupod.neupod_audio

import androidx.annotation.OptIn
import androidx.media3.common.C
import androidx.media3.common.DataReader
import androidx.media3.common.Format
import androidx.media3.common.MimeTypes
import androidx.media3.common.ParserException
import androidx.media3.common.util.Log
import androidx.media3.common.util.ParsableByteArray
import androidx.media3.common.util.UnstableApi
import androidx.media3.container.OpusUtil
import androidx.media3.container.VorbisUtil
import androidx.media3.extractor.Extractor
import androidx.media3.extractor.ExtractorInput
import androidx.media3.extractor.ExtractorOutput
import androidx.media3.extractor.PositionHolder
import androidx.media3.extractor.SeekMap
import androidx.media3.extractor.TrackOutput
import java.io.EOFException
import java.nio.ByteBuffer

/**
 * Media3's OggExtractor, plus the trim the file declares (decision 0014, gapless).
 *
 * An Ogg Vorbis or Opus stream says where its audio ends with the granule position of its last
 * page: the codec works in whole packets, and the encoder pads the last one; a player trims what
 * lies past the last granule (Vorbis I spec, section A.2; RFC 7845, section 4.4). Media3 1.11's
 * OggExtractor does not: it times packets by adding up their sample counts, never reads the last
 * granule but to give the duration, and leaves the Format's encoder padding unset. So the last
 * packet plays whole: Vorbis and Opus tracks were measured 508 and 648 frames long (11.5 and
 * 13.5 ms) on the API 29 and 36 emulators, and a gapless join came late by that much.
 *
 * Before handing the stream to OggExtractor this reads it once, page by page: the codec's header
 * packets, the sample count of every audio packet (the same counts OggExtractor gives the
 * decoder), and the granule of the first and the last audio page. From those it sets the
 * stream's [Format.encoderPadding] (and [Format.encoderDelay], for a stream whose first granule
 * declares a start trim), and Media3's audio sink trims exactly that many frames, as it does for
 * MP3's LAME header and AAC's iTunSMPB. Nothing else changes: the samples are not touched, only
 * the frames the file itself declares are not part of the track are dropped (constitution V).
 *
 * The Opus pre-skip is not in that delay: the platform's Opus decoder takes it from the codec's
 * initialization data and drops it itself (measured: 48960 frames of packets, 312 of pre-skip,
 * 48648 out). A stream the scan cannot follow (another codec in Ogg, FLAC, chained or
 * multiplexed streams, a granule that contradicts the packets) is played as OggExtractor plays it.
 *
 * The scan is one sequential read of the whole file (a local file, a few megabytes) through the
 * same input the extractor then reads, on the loading thread, before the first sample.
 */
@OptIn(UnstableApi::class)
internal class OggGaplessExtractor(private val delegate: Extractor) : Extractor {
    private var scanner: OggTrimScanner? = OggTrimScanner()
    private var trim = OggTrim.NONE

    /** Where the loader wanted to read when the scan began: reading goes back there after it. */
    private var resumePosition = C.INDEX_UNSET.toLong()

    override fun sniff(input: ExtractorInput): Boolean = delegate.sniff(input)

    override fun init(output: ExtractorOutput) = delegate.init(TrimmingOutput(output))

    override fun read(input: ExtractorInput, seekPosition: PositionHolder): Int {
        val scan = scanner ?: return delegate.read(input, seekPosition)
        if (resumePosition == C.INDEX_UNSET.toLong()) resumePosition = input.position
        // The scan reads whole pages from where it stopped; a read that was cut off (or a new
        // input) resumes at the page it was reading.
        if (input.position != scan.nextPagePosition) {
            seekPosition.position = scan.nextPagePosition
            return Extractor.RESULT_SEEK
        }
        if (!scan.readPages(input, MAX_PAGES_PER_READ)) return Extractor.RESULT_CONTINUE
        trim = scan.result()
        scanner = null
        scan.failure?.let { if (scan.isVorbisOrOpus) Log.w(TAG, "end padding not trimmed: $it") }
        if (input.position != resumePosition) {
            seekPosition.position = resumePosition
            return Extractor.RESULT_SEEK
        }
        return delegate.read(input, seekPosition)
    }

    override fun seek(position: Long, timeUs: Long) {
        // A seek before the scan has finished: the loader then reads from [position]; the scan
        // carries on from its own page first and returns there.
        if (scanner != null) resumePosition = C.INDEX_UNSET.toLong()
        delegate.seek(position, timeUs)
    }

    override fun release() = delegate.release()

    override fun getUnderlyingImplementation(): Extractor = delegate.underlyingImplementation

    /** Passes the extractor's output on, with the trim in the Vorbis or Opus track's format. */
    private inner class TrimmingOutput(private val output: ExtractorOutput) : ExtractorOutput {
        override fun track(id: Int, type: Int): TrackOutput = TrimmingTrack(output.track(id, type))

        override fun endTracks() = output.endTracks()

        override fun seekMap(seekMap: SeekMap) = output.seekMap(seekMap)
    }

    private inner class TrimmingTrack(private val track: TrackOutput) : TrackOutput {
        override fun format(format: Format) {
            val codec = format.sampleMimeType
            if (trim == OggTrim.NONE || (codec != MimeTypes.AUDIO_VORBIS && codec != MimeTypes.AUDIO_OPUS)) {
                track.format(format)
                return
            }
            track.format(
                format.buildUpon()
                    .setEncoderDelay(trim.delay)
                    .setEncoderPadding(trim.padding)
                    .build(),
            )
        }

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

    private companion object {
        const val TAG = "OggGapless"

        /** Pages scanned per read, so a cancelled load stops soon. */
        const val MAX_PAGES_PER_READ = 64
    }
}

/** Frames to trim from the start and the end of the decoder's output. */
internal data class OggTrim(val delay: Int, val padding: Int) {
    companion object {
        val NONE = OggTrim(0, 0)
    }
}

/**
 * Reads an Ogg Vorbis or Opus stream page by page and works out the trim its granule positions
 * declare ([result]). Parsing only, no decoding, no logging (so the JVM tests can run it).
 *
 * The decoder's output for the whole stream is the sum of its packets' sample counts: for Vorbis
 * a quarter of the previous block plus a quarter of the current one (the first audio packet gives
 * none), for Opus the packet's frames (RFC 6716, section 3.1). These are the counts OggExtractor
 * computes too. A page's granule is the stream position at the end of the last packet completed
 * on it. With `total` the samples of every packet up to the last page, and `shift` the first audio
 * page's granule less the samples up to the end of that page:
 * - end padding = total + shift - last granule: the last page's packets run past the end;
 * - start trim = -shift when shift is negative: the stream starts part way into its first page.
 *   A positive shift is a stream that does not start at 0 (cut from a longer one), and moves the
 *   end the same way. When the first audio page is also the last, a short granule is end trim
 *   only (Vorbis I spec, A.2; RFC 7845, 4.5).
 * For Opus the counts and the granules both include the pre-skip, which the decoder drops, so the
 * same sums hold.
 */
internal class OggTrimScanner {
    /** Where the next page starts. */
    var nextPagePosition = 0L
        private set

    /** Why no trim is given for a Vorbis or Opus stream, if it is not; for the log. */
    var failure: String? = null
        private set

    private enum class Codec { UNKNOWN, VORBIS, OPUS, OTHER }

    private var codec = Codec.UNKNOWN
    private var done = false

    private var serial = 0
    private var pages = 0
    private var packets = 0
    private var packet = ByteArray(64 * 1024)
    private var packetSize = 0

    private val header = ByteArray(27 + 255)
    private val body = ByteArray(255 * 255)

    // Vorbis.
    private var vorbisId: VorbisUtil.VorbisIdHeader? = null
    private var vorbisModes: Array<VorbisUtil.Mode>? = null
    private var previousBlockSize = 0
    private var seenFirstAudioPacket = false

    // Sample counts and granules.
    private var total = 0L
    private var firstAudioPage = -1
    private var firstAudioPageSamples = 0L
    private var shift = 0L
    private var lastGranule = 0L
    private var lastGranulePage = -1
    private var totalAtLastGranule = 0L
    private var lastGranulePageSamples = 0L

    /** True for an Ogg Vorbis or Opus stream. */
    val isVorbisOrOpus: Boolean
        get() = codec == Codec.VORBIS || codec == Codec.OPUS

    /**
     * Reads up to [maxPages] pages from [input], which must be at [nextPagePosition]. Returns true
     * when the scan is over: the end of the input, or a stream it does not follow.
     */
    fun readPages(input: ExtractorInput, maxPages: Int): Boolean {
        repeat(maxPages) {
            if (done) return true
            try {
                if (!readPage(input)) done = true
            } catch (e: EOFException) {
                // A partial page at the end of the file: the pages before it are the stream.
                done = true
            } catch (e: ParserException) {
                fail("malformed header (${e.message})")
            }
        }
        return done
    }

    /** The trim, or [OggTrim.NONE] for a stream it could not follow. */
    fun result(): OggTrim {
        if (!isVorbisOrOpus || failure != null) return OggTrim.NONE
        if (lastGranulePage < 0) {
            failure = "no audio page with a granule"
            return OggTrim.NONE
        }
        val start = if (firstAudioPage == lastGranulePage) 0L else shift
        val delay = maxOf(0L, -start)
        val padding = totalAtLastGranule + start - lastGranule
        // A trim the packets contradict (more than the page holds) could cut real audio.
        if (padding < 0 || padding > lastGranulePageSamples || delay > firstAudioPageSamples) {
            failure = "granules contradict the packets (shift $shift, $totalAtLastGranule samples, " +
                "last granule $lastGranule)"
            return OggTrim.NONE
        }
        return OggTrim(delay.toInt(), padding.toInt())
    }

    private fun fail(reason: String) {
        failure = reason
        done = true
    }

    /** Reads and parses one page; false at the end of the input. */
    private fun readPage(input: ExtractorInput): Boolean {
        if (!input.readFully(header, 0, 27, /* allowEndOfInput= */ true)) return false
        if (header[0] != 'O'.code.toByte() || header[1] != 'g'.code.toByte() || header[2] != 'g'.code.toByte() ||
            header[3] != 'S'.code.toByte() || header[4].toInt() != 0
        ) {
            fail("no page at byte ${input.position - 27}")
            return true
        }
        val segments = header[26].toInt() and 0xff
        input.readFully(header, 27, segments)
        var bodySize = 0
        for (i in 0 until segments) bodySize += header[27 + i].toInt() and 0xff
        input.readFully(body, 0, bodySize)
        nextPagePosition = input.position
        parsePage(segments)
        return true
    }

    private fun parsePage(segments: Int) {
        val type = header[5].toInt()
        val granule = littleEndian(header, 6, 8)
        val pageSerial = littleEndian(header, 14, 4).toInt()
        if (pages == 0) {
            serial = pageSerial
        } else if (pageSerial != serial) {
            return fail("a second logical stream (chained or multiplexed Ogg)")
        }
        val continued = type and 0x01 != 0
        if (continued != (packetSize > 0)) return fail("a broken packet continuation at page $pages")
        val totalBefore = total
        val packetsBefore = packets
        var offset = 0
        for (i in 0 until segments) {
            val lacing = header[27 + i].toInt() and 0xff
            appendToPacket(offset, lacing)
            offset += lacing
            if (lacing < 255) {
                onPacket()
                if (done) return
            }
        }
        // An audio page: one that completes an audio packet (the last packet it completes is not
        // a header). A granule of -1 means no packet ends on the page.
        if (granule != -1L && packets > packetsBefore && packets > headerPackets()) {
            val pageSamples = total - totalBefore
            if (firstAudioPage < 0) {
                firstAudioPage = pages
                firstAudioPageSamples = pageSamples
                shift = granule - total
            }
            lastGranule = granule
            lastGranulePage = pages
            totalAtLastGranule = total
            lastGranulePageSamples = pageSamples
        }
        pages++
    }

    private fun headerPackets() = if (codec == Codec.VORBIS) 3 else 2

    private fun appendToPacket(offset: Int, length: Int) {
        if (packetSize + length > packet.size) packet = packet.copyOf(maxOf(packet.size * 2, packetSize + length))
        System.arraycopy(body, offset, packet, packetSize, length)
        packetSize += length
    }

    private fun onPacket() {
        val size = packetSize
        packetSize = 0
        val index = packets++
        when {
            index == 0 -> identify(size)
            codec == Codec.VORBIS -> vorbisPacket(index, size)
            codec == Codec.OPUS && index >= 2 && size > 0 ->
                total += OpusUtil.parsePacketAudioSampleCount(ByteBuffer.wrap(packet, 0, size).slice())
        }
    }

    private fun identify(size: Int) {
        codec = when {
            size >= 30 && packet[0].toInt() == 0x01 && String(packet, 1, 6, Charsets.US_ASCII) == "vorbis" -> {
                vorbisId = VorbisUtil.readVorbisIdentificationHeader(ParsableByteArray(packet.copyOf(size)))
                Codec.VORBIS
            }
            size >= 19 && String(packet, 0, 8, Charsets.US_ASCII) == "OpusHead" -> Codec.OPUS
            else -> Codec.OTHER
        }
        // Another codec in Ogg (FLAC, Speex): nothing to work out.
        if (codec == Codec.OTHER) done = true
    }

    private fun vorbisPacket(index: Int, size: Int) {
        val id = checkNotNull(vorbisId)
        when (index) {
            1 -> Unit // the comment header
            2 -> vorbisModes = VorbisUtil.readVorbisModes(ParsableByteArray(packet.copyOf(size)), id.channels)
            else -> {
                val modes = vorbisModes ?: return fail("no Vorbis setup header")
                // A packet with its low bit set is not audio; an empty packet carries none.
                if (size == 0 || packet[0].toInt() and 0x01 == 1) return
                val blockSize = VorbisUtil.getPacketBlockSize(packet[0], id, modes)
                total += VorbisUtil.getSampleCountInPacket(blockSize, previousBlockSize, seenFirstAudioPacket)
                seenFirstAudioPacket = true
                previousBlockSize = blockSize
            }
        }
    }

    private companion object {
        fun littleEndian(bytes: ByteArray, offset: Int, length: Int): Long {
            var v = 0L
            for (i in length - 1 downTo 0) v = (v shl 8) or (bytes[offset + i].toLong() and 0xff)
            return v
        }
    }
}
