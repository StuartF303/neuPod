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
import androidx.media3.extractor.SniffFailure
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
 * Before handing the stream to OggExtractor, [OggTrimScanner] reads its head and its tail (not
 * the whole file, as libopusfile and FFmpeg do) and works out the end padding, and for Vorbis a
 * start trim if the first granule declares one. They go in the stream's [Format.encoderPadding]
 * and [Format.encoderDelay], and Media3's audio sink trims exactly that many frames, as it does
 * for MP3's LAME header and AAC's iTunSMPB. The samples are not touched: only the frames the file
 * itself declares are not part of the track are dropped (constitution V).
 *
 * The Opus pre-skip is not in that delay: the platform's Opus decoder takes it from the codec's
 * initialization data and drops it itself (measured: 48960 frames of packets, 312 of pre-skip,
 * 48648 out). A stream the scan cannot follow is played as OggExtractor plays it: another codec in
 * Ogg; a second logical stream (chained or multiplexed) among the head's pages or anywhere in the
 * tail window it reads (one only in the middle of the file is not seen); damaged headers, or a
 * damaged page in the tail; granules that contradict the packets; an end it cannot find within
 * 1 MB of the end of the file.
 */
@OptIn(UnstableApi::class)
internal class OggGaplessExtractor(private val delegate: Extractor) : Extractor {
    private var scanner: OggTrimScanner? = OggTrimScanner()
    private var trim = OggTrim.NONE

    /** Where the loader wanted to read when the scan began: reading goes back there after it. */
    private var resumePosition = C.INDEX_UNSET.toLong()

    override fun sniff(input: ExtractorInput): Boolean = delegate.sniff(input)

    override fun getSniffFailureDetails(): List<SniffFailure> = delegate.sniffFailureDetails

    override fun init(output: ExtractorOutput) = delegate.init(TrimmingOutput(output))

    override fun read(input: ExtractorInput, seekPosition: PositionHolder): Int {
        val scan = scanner ?: return delegate.read(input, seekPosition)
        if (resumePosition == C.INDEX_UNSET.toLong()) resumePosition = input.position
        // The scan says where it reads next: the next page of the head, or the tail.
        if (input.position != scan.nextPosition) {
            seekPosition.position = scan.nextPosition
            return Extractor.RESULT_SEEK
        }
        if (!scan.step(input)) return Extractor.RESULT_CONTINUE
        trim = scan.result()
        scanner = null
        scan.failure?.let { if (scan.isVorbisOrOpus) Log.w(TAG, "Ogg trim not applied: $it") }
        if (input.position != resumePosition) {
            seekPosition.position = resumePosition
            return Extractor.RESULT_SEEK
        }
        return delegate.read(input, seekPosition)
    }

    override fun seek(position: Long, timeUs: Long) {
        // A seek before the scan has finished: the loader then reads from [position]; the scan
        // carries on from where it was first and returns there.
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
    }
}

/** Frames to trim from the start and the end of the decoder's output. */
internal data class OggTrim(val delay: Int, val padding: Int) {
    companion object {
        val NONE = OggTrim(0, 0)
    }
}

/**
 * Works out the trim an Ogg Vorbis or Opus stream's granule positions declare ([result]), from
 * the head and the tail of the file. Parsing only, no decoding, no logging (so the JVM tests can
 * run it).
 *
 * The decoder's output is the sum of the packets' sample counts: for Vorbis a quarter of the
 * previous block plus a quarter of the current one (the first audio packet gives none), for Opus
 * the packet's frames (RFC 6716, section 3.1); OggExtractor computes the same counts. A page's
 * granule is the stream position at the end of the last packet completed on it. So:
 * - **End padding** = the granule of the page before the last granule page, plus the samples of
 *   the packets completed after it, less the last granule. The tail (from 64 KB before the end,
 *   then 256 KB, then 1 MB) is searched for a page (by capture pattern and CRC); the packets that
 *   count must start within it, and for Vorbis the packet before them too (for its block size).
 *   A file whose audio after its first page fits in 64 KB is read on from there instead.
 * - **Start trim** (Vorbis only): read with the header pages, the first audio page's granule
 *   less the samples up to its end, where that is negative: the stream starts part way into its
 *   first page. When the first audio page is also the last, a short granule is end trim only
 *   (Vorbis I spec, A.2). Opus has no such start trim: its pre-skip is the start trim, and a short
 *   first granule is invalid there (RFC 7845, 4.5).
 * For Opus the counts and the granules both include the pre-skip, which the decoder drops, so the
 * same sums hold. Anything it cannot resolve (or a parser exception on damaged data) gives no
 * trim at all: the stream plays as OggExtractor plays it.
 *
 * [step] reads from [nextPosition]; the caller seeks there first.
 */
internal class OggTrimScanner(private val modesForTest: Array<VorbisUtil.Mode>? = null) {
    /** Where the next read starts. */
    var nextPosition = 0L
        private set

    /** Why no trim is given, if a Vorbis or Opus stream gets none; for the log. */
    var failure: String? = null
        private set

    val isVorbisOrOpus: Boolean
        get() = codec == Codec.VORBIS || codec == Codec.OPUS

    private enum class Codec { UNKNOWN, VORBIS, OPUS, OTHER }

    private enum class Phase { HEAD, SEQUENTIAL, TAIL, DONE }

    private var phase = Phase.HEAD
    private var codec = Codec.UNKNOWN
    private var serial = 0
    private var serialKnown = false
    private var vorbisId: VorbisUtil.VorbisIdHeader? = null
    private var vorbisModes: Array<VorbisUtil.Mode>? = null

    private val head = Walker(fromStart = true)
    private var headEnd = 0L
    private var length = C.LENGTH_UNSET.toLong()
    private var window = INITIAL_WINDOW
    private var firstPageIsLast = false

    /** The resolved end: the granule before the last, the samples since, the last granule. */
    private var endResolved = false
    private var endPrevGranule = 0L
    private var endSamples = 0L
    private var endGranule = 0L

    private val pageHeader = ByteArray(27 + 255)
    private val pageBody = ByteArray(255 * 255)

    /** Reads some of the stream from [nextPosition]; true when the scan is over. */
    fun step(input: ExtractorInput): Boolean {
        try {
            when (phase) {
                Phase.HEAD, Phase.SEQUENTIAL -> readPages(input)
                Phase.TAIL -> readTail(input)
                Phase.DONE -> Unit
            }
        } catch (e: EOFException) {
            // A partial page at the end of the file: the pages before it are the stream.
            endOfInput()
        } catch (e: ParserException) {
            fail("malformed stream (${e.message})")
        } catch (e: RuntimeException) {
            // Damaged data Media3's parsers index past (a corrupt mode number, a short header).
            fail("malformed stream ($e)")
        }
        return phase == Phase.DONE
    }

    /** The trim, or [OggTrim.NONE] for a stream it could not follow. */
    fun result(): OggTrim {
        if (!isVorbisOrOpus || failure != null) return OggTrim.NONE
        if (!head.firstAudioSeen) {
            failure = "no audio page with a granule"
            return OggTrim.NONE
        }
        if (!endResolved) {
            failure = "the end of the stream was not found"
            return OggTrim.NONE
        }
        val delay = if (codec == Codec.VORBIS && !firstPageIsLast) {
            maxOf(0L, head.firstTotal - head.firstGranule)
        } else {
            0L
        }
        val padding = endPrevGranule + endSamples - endGranule
        // A trim the packets contradict (more than the pages hold) could cut real audio.
        if (padding < 0 || padding > endSamples || delay > head.firstPageSamples) {
            failure = "granules contradict the packets (padding $padding of $endSamples, delay $delay)"
            return OggTrim.NONE
        }
        return OggTrim(delay.toInt(), padding.toInt())
    }

    private fun fail(reason: String) {
        failure = reason
        phase = Phase.DONE
    }

    private fun finish() {
        phase = Phase.DONE
    }

    private fun takeEnd(walker: Walker) {
        if (!walker.haveCandidate || !walker.candidateKnown) return
        // The last granule page is the first audio page (no EOS flag needed): a short granule there
        // is end trim only, never a start trim as well.
        if (walker.candidateIsFirstAudioPage) firstPageIsLast = true
        endResolved = true
        endPrevGranule = walker.candidatePrevGranule
        endSamples = walker.candidateSamples
        endGranule = walker.candidateGranule
    }

    // --- Head, and a short stream read on to its end ---------------------------------------------

    private fun readPages(input: ExtractorInput) {
        repeat(MAX_PAGES_PER_STEP) {
            // Done, or off to the tail (the caller seeks there first).
            if (phase != Phase.HEAD && phase != Phase.SEQUENTIAL) return
            if (!input.readFully(pageHeader, 0, 27, /* allowEndOfInput= */ true)) return endOfInput()
            if (!isPageStart(pageHeader, 0)) return fail("no page at byte ${input.position - 27}")
            val segments = pageHeader[26].toInt() and 0xff
            input.readFully(pageHeader, 27, segments)
            var bodySize = 0
            for (i in 0 until segments) bodySize += pageHeader[27 + i].toInt() and 0xff
            input.readFully(pageBody, 0, bodySize)
            nextPosition = input.position
            val pageSerial = littleEndian(pageHeader, 14, 4).toInt()
            if (!serialKnown) {
                serial = pageSerial
                serialKnown = true
            } else if (pageSerial != serial) {
                return fail("a second logical stream (chained or multiplexed Ogg)")
            }
            val type = pageHeader[5].toInt()
            val wasFirst = head.firstAudioSeen
            head.feed(pageHeader, segments, type, littleEndian(pageHeader, 6, 8), pageBody, 0)
            if (phase == Phase.DONE) return
            if (phase == Phase.HEAD && !wasFirst && head.firstAudioSeen) {
                afterFirstAudioPage(input, endOfStream = type and 0x04 != 0)
            } else if (phase == Phase.SEQUENTIAL && type and 0x04 != 0) {
                takeEnd(head)
                return finish()
            }
        }
    }

    private fun afterFirstAudioPage(input: ExtractorInput, endOfStream: Boolean) {
        headEnd = nextPosition
        length = input.length
        when {
            endOfStream -> endAtFirstPage()
            length == C.LENGTH_UNSET.toLong() -> fail("the file's length is unknown")
            length - headEnd <= INITIAL_WINDOW -> phase = Phase.SEQUENTIAL
            else -> {
                phase = Phase.TAIL
                nextPosition = length - window
            }
        }
    }

    private fun endAtFirstPage() {
        firstPageIsLast = true
        takeEnd(head)
        finish()
    }

    private fun endOfInput() {
        when (phase) {
            Phase.HEAD -> if (head.firstAudioSeen) endAtFirstPage() else fail("no audio page with a granule")
            Phase.SEQUENTIAL -> {
                takeEnd(head)
                finish()
            }
            Phase.TAIL -> fail("the tail could not be read")
            Phase.DONE -> Unit
        }
    }

    // --- Tail ------------------------------------------------------------------------------------

    private fun readTail(input: ExtractorInput) {
        val size = (length - nextPosition).toInt()
        val bytes = ByteArray(size)
        var read = 0
        while (read < size) {
            val n = input.read(bytes, read, size - read)
            if (n == C.RESULT_END_OF_INPUT) break
            read += n
        }
        // A page of another logical stream anywhere in the window (a chained stream after this
        // one's end, or a multiplexed one): its last granule is not this stream's end.
        for (j in 0..read - 27) {
            if (pageSizeAt(bytes, j, read, anySerial = true) > 0 && littleEndian(bytes, j + 14, 4).toInt() != serial) {
                return fail("a second logical stream (serial ${littleEndian(bytes, j + 14, 4)}) in the tail")
            }
        }
        val walker = Walker(fromStart = false)
        var i = 0
        while (i + 27 <= read && pageSizeAt(bytes, i, read) < 0) i++
        while (i + 27 <= read) {
            val pageSize = pageSizeAt(bytes, i, read)
            if (pageSize < 0) {
                // Only a page cut off by the end of the file may end the walk early.
                if (!runsPastEnd(bytes, i, read)) return fail("a damaged page in the tail")
                break
            }
            val segments = bytes[i + 26].toInt() and 0xff
            val type = bytes[i + 5].toInt()
            walker.feed(bytes, segments, type, littleEndian(bytes, i + 6, 8), bytes, i + 27 + segments, i)
            if (phase == Phase.DONE) return
            i += pageSize
            if (type and 0x04 != 0) break
        }
        takeEnd(walker)
        if (endResolved) return finish()
        if (window >= MAX_WINDOW) return fail("the end of the stream was not found in the last ${MAX_WINDOW / 1024} KB")
        window *= 4
        if (length - window <= headEnd) {
            phase = Phase.SEQUENTIAL
            nextPosition = headEnd
        } else {
            nextPosition = length - window
        }
    }

    /**
     * The size of the page at [offset] (within [limit]) with a valid CRC, of this stream unless
     * [anySerial], or -1 if none is there whole.
     */
    private fun pageSizeAt(bytes: ByteArray, offset: Int, limit: Int, anySerial: Boolean = false): Int {
        if (offset + 27 > limit || !isPageStart(bytes, offset)) return -1
        if (!anySerial && littleEndian(bytes, offset + 14, 4).toInt() != serial) return -1
        val segments = bytes[offset + 26].toInt() and 0xff
        if (offset + 27 + segments > limit) return -1
        var size = 27 + segments
        for (s in 0 until segments) size += bytes[offset + 27 + s].toInt() and 0xff
        if (offset + size > limit) return -1
        return if (oggCrc(bytes, offset, size) == littleEndian(bytes, offset + 22, 4).toInt()) size else -1
    }

    /** True if the page header at [offset] says the page runs past [limit] (a file cut off). */
    private fun runsPastEnd(bytes: ByteArray, offset: Int, limit: Int): Boolean {
        if (offset + 27 > limit) return true
        if (!isPageStart(bytes, offset)) return false
        val segments = bytes[offset + 26].toInt() and 0xff
        if (offset + 27 + segments > limit) return true
        var size = 27 + segments
        for (s in 0 until segments) size += bytes[offset + 27 + s].toInt() and 0xff
        return offset + size > limit
    }

    // --- Packets ---------------------------------------------------------------------------------

    /**
     * Follows the packets across pages. From the start of the stream it parses the headers and
     * records the first audio page; from a page in the tail, packets it did not see start are
     * counted as unknown. At each page that completes audio packets it keeps the candidate end:
     * the previous such page's granule, the samples completed since, and this page's granule.
     */
    private inner class Walker(private val fromStart: Boolean) {
        private var packet = ByteArray(64 * 1024)
        private var packetSize = 0
        private var inPacket = false
        private var startKnown = fromStart
        private var packets = 0
        private var previousBlockSize = 0
        private var previousBlockKnown = fromStart
        private var seenFirstAudioPacket = !fromStart

        var total = 0L
        private var previousGranule = 0L
        private var previousGranuleKnown = fromStart
        private var samples = 0L
        private var samplesKnown = true

        var haveCandidate = false
        var candidateIsFirstAudioPage = false
        var candidateKnown = false
        var candidatePrevGranule = 0L
        var candidateSamples = 0L
        var candidateGranule = 0L

        var firstAudioSeen = false
        var firstGranule = 0L
        var firstTotal = 0L
        var firstPageSamples = 0L

        /**
         * One page: [lacing] holds the segment table at [lacingOffset] + 27, [body] the payload at
         * [bodyOffset].
         */
        fun feed(
            lacing: ByteArray,
            segments: Int,
            type: Int,
            granule: Long,
            body: ByteArray,
            bodyOffset: Int,
            lacingOffset: Int = 0,
        ) {
            if (type and 0x01 != 0) {
                if (!inPacket) {
                    if (fromStart) return fail("a page continues a packet that never started")
                    // The tail starts in the middle of a packet: its start is not known.
                    startKnown = false
                    inPacket = true
                    packetSize = 0
                }
            } else if (inPacket) {
                return fail("a packet that never ended")
            }
            val totalBefore = total
            var audioCompleted = 0
            var offset = bodyOffset
            for (s in 0 until segments) {
                val size = lacing[lacingOffset + 27 + s].toInt() and 0xff
                if (startKnown) append(body, offset, size)
                offset += size
                inPacket = true
                if (size < 255) {
                    if (onPacket()) audioCompleted++
                    if (phase == Phase.DONE) return
                    inPacket = false
                    startKnown = true
                    packetSize = 0
                }
            }
            // A granule of -1 means no packet ends on the page.
            if (granule == -1L || audioCompleted == 0) return
            haveCandidate = previousGranuleKnown
            candidateIsFirstAudioPage = fromStart && !firstAudioSeen
            candidateKnown = samplesKnown
            candidatePrevGranule = previousGranule
            candidateSamples = samples
            candidateGranule = granule
            if (fromStart && !firstAudioSeen) {
                firstAudioSeen = true
                firstGranule = granule
                firstTotal = total
                firstPageSamples = total - totalBefore
            }
            previousGranule = granule
            previousGranuleKnown = true
            samples = 0
            samplesKnown = true
        }

        private fun append(body: ByteArray, offset: Int, size: Int) {
            if (packetSize + size > packet.size) packet = packet.copyOf(maxOf(packet.size * 2, packetSize + size))
            System.arraycopy(body, offset, packet, packetSize, size)
            packetSize += size
        }

        /** True for an audio packet. */
        private fun onPacket(): Boolean {
            val index = packets++
            if (fromStart && index == 0) {
                identify()
                return false
            }
            if (fromStart && index < headerPackets()) {
                if (codec == Codec.VORBIS && index == 2) {
                    val id = checkNotNull(vorbisId)
                    vorbisModes = modesForTest
                        ?: VorbisUtil.readVorbisModes(ParsableByteArray(packet.copyOf(packetSize)), id.channels)
                }
                return false
            }
            if (!startKnown) {
                samplesKnown = false
                previousBlockKnown = false
                return true
            }
            val count = when (codec) {
                Codec.VORBIS -> vorbisSamples() ?: return false
                Codec.OPUS -> if (packetSize == 0) 0 else
                    OpusUtil.parsePacketAudioSampleCount(ByteBuffer.wrap(packet, 0, packetSize).slice())
                else -> 0
            }
            total += count
            samples += count
            return true
        }

        /** A Vorbis audio packet's samples, or null for a packet that is not audio. */
        private fun vorbisSamples(): Int? {
            // An empty packet carries nothing; one with its low bit set is not audio.
            if (packetSize == 0) return 0
            if (packet[0].toInt() and 0x01 == 1) return null
            val id = checkNotNull(vorbisId)
            val modes = vorbisModes ?: throw ParserException.createForMalformedContainer("no setup header", null)
            val blockSize = VorbisUtil.getPacketBlockSize(packet[0], id, modes)
            val count = when {
                !seenFirstAudioPacket -> 0
                previousBlockKnown -> (blockSize + previousBlockSize) / 4
                else -> {
                    samplesKnown = false
                    0
                }
            }
            seenFirstAudioPacket = true
            previousBlockSize = blockSize
            previousBlockKnown = true
            return count
        }

        private fun identify() {
            val p = packet
            codec = when {
                packetSize >= 30 && p[0].toInt() == 0x01 && String(p, 1, 6, Charsets.US_ASCII) == "vorbis" -> {
                    vorbisId = VorbisUtil.readVorbisIdentificationHeader(ParsableByteArray(p.copyOf(packetSize)))
                    Codec.VORBIS
                }
                packetSize >= 19 && String(p, 0, 8, Charsets.US_ASCII) == "OpusHead" -> Codec.OPUS
                else -> Codec.OTHER
            }
            // Another codec in Ogg (FLAC, Speex): nothing to work out.
            if (codec == Codec.OTHER) finish()
        }

        private fun headerPackets() = if (codec == Codec.VORBIS) 3 else 2
    }

    companion object {
        const val INITIAL_WINDOW = 64 * 1024
        const val MAX_WINDOW = 1024 * 1024
        private const val MAX_PAGES_PER_STEP = 64

        private val CRC_TABLE = IntArray(256) { n ->
            var r = n shl 24
            repeat(8) { r = if (r and 0x80000000.toInt() != 0) (r shl 1) xor 0x04c11db7 else r shl 1 }
            r
        }

        /** The Ogg page CRC (polynomial 0x04c11db7, no reflection), its own field taken as zero. */
        fun oggCrc(bytes: ByteArray, offset: Int, size: Int): Int {
            var crc = 0
            for (i in 0 until size) {
                val b = if (i in 22..25) 0 else bytes[offset + i].toInt() and 0xff
                crc = (crc shl 8) xor CRC_TABLE[((crc ushr 24) xor b) and 0xff]
            }
            return crc
        }

        private fun isPageStart(b: ByteArray, o: Int) =
            b[o] == 'O'.code.toByte() && b[o + 1] == 'g'.code.toByte() && b[o + 2] == 'g'.code.toByte() &&
                b[o + 3] == 'S'.code.toByte() && b[o + 4].toInt() == 0

        private fun littleEndian(bytes: ByteArray, offset: Int, length: Int): Long {
            var v = 0L
            for (i in length - 1 downTo 0) v = (v shl 8) or (bytes[offset + i].toLong() and 0xff)
            return v
        }
    }
}
