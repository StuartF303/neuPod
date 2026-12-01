// SPDX-License-Identifier: MPL-2.0

package net.stuartfraser.neupod.neupod_audio

import androidx.annotation.OptIn
import androidx.media3.common.C
import androidx.media3.common.DataReader
import androidx.media3.common.util.ParsableByteArray
import androidx.media3.common.util.UnstableApi
import androidx.media3.container.VorbisUtil
import androidx.media3.extractor.DefaultExtractorInput
import java.io.ByteArrayOutputStream
import java.io.File
import kotlin.test.BeforeTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

/**
 * The Ogg trim worked out from the app's fixtures (mobile/integration_test/assets/audio) and from generated streams.
 * The fixtures' expected end paddings are what the API 29 and 36 emulators decoded past the source's length before
 * the fix (44608 - 44100 Vorbis frames, 48648 - 48000 Opus frames, the Vorbis join 355 frames late).
 */
@OptIn(UnstableApi::class)
class OggTrimScannerTest {
    // Media3 decides whether ParsableByteArray checks its limit from Build.FINGERPRINT, which the JVM's android.jar
    // leaves null; check it, as Media3's own tests do.
    @BeforeTest
    fun strictParsing() = ParsableByteArray.setShouldEnforceLimitOnLegacyMethods(true)

    private val fixtures = File("../../../integration_test/assets/audio")

    private class Scan(val scanner: OggTrimScanner, val bytesRead: Long) {
        val result = scanner.result()
    }

    /** Runs the scan over [bytes] as the extractor does: reading from where it asks, counting the bytes read. */
    private fun scan(bytes: ByteArray, modes: Array<VorbisUtil.Mode>? = null): Scan {
        var bytesRead = 0L
        fun open(from: Long): DefaultExtractorInput {
            var position = from.toInt()
            val reader = DataReader { buffer, offset, length ->
                if (position >= bytes.size) {
                    C.RESULT_END_OF_INPUT
                } else {
                    val n = minOf(length, bytes.size - position)
                    System.arraycopy(bytes, position, buffer, offset, n)
                    position += n
                    bytesRead += n
                    n
                }
            }
            return DefaultExtractorInput(reader, from, bytes.size.toLong())
        }
        val scanner = OggTrimScanner(modes)
        var input = open(0)
        var steps = 0
        while (true) {
            if (input.position != scanner.nextPosition) input = open(scanner.nextPosition)
            if (scanner.step(input)) break
            assertTrue(++steps < 10_000, "the scan does not end")
        }
        return Scan(scanner, bytesRead)
    }

    private fun fixture(name: String) = File(fixtures, name).readBytes()

    // --- The fixtures --------------------------------------------------------------------------------------------

    @Test
    fun `vorbis - the last page's granule trims the padding of the last packet`() {
        val s = scan(fixture("vorbis_44k_st.ogg"))
        assertEquals(OggTrim(delay = 0, padding = 508), s.result)
        assertNull(s.scanner.failure)
    }

    @Test
    fun `vorbis gapless track A - the 355 frames the join came late`() {
        assertEquals(OggTrim(delay = 0, padding = 355), scan(fixture("gapless_vorbis_a.ogg")).result)
    }

    @Test
    fun `opus - end padding only, the decoder drops the pre-skip itself`() {
        // 48960 frames of packets: 312 pre-skip (dropped by the decoder), 48000 of audio, 648 past the last granule.
        assertEquals(OggTrim(delay = 0, padding = 648), scan(fixture("opus_48k_st.opus")).result)
    }

    @Test
    fun `a file cut off part way through a page is trimmed by the pages it has`() {
        val bytes = fixture("opus_48k_st.opus")
        val s = scan(bytes.copyOf(bytes.size - 100))
        assertNull(s.scanner.failure)
        // The granule of an inner page is where its packets end: nothing to trim.
        assertEquals(OggTrim.NONE, s.result)
    }

    @Test
    fun `a last granule the packets contradict is not trusted`() {
        val bytes = fixture("opus_48k_st.opus")
        val last = pageOffsets(bytes).last()
        // 0.5 s less than the packets reach: more than the last page holds.
        setGranule(bytes, last, granule(bytes, last) - 24000)
        val s = scan(bytes)
        assertEquals(OggTrim.NONE, s.result)
        assertNotNull(s.scanner.failure)
    }

    @Test
    fun `a granule past the packets is not trusted either`() {
        val bytes = fixture("vorbis_44k_st.ogg")
        val last = pageOffsets(bytes).last()
        setGranule(bytes, last, granule(bytes, last) + 1000)
        val s = scan(bytes)
        assertEquals(OggTrim.NONE, s.result)
        assertNotNull(s.scanner.failure)
    }

    @Test
    fun `when the first audio page is the last a short granule is end trim only`() {
        // All of this Vorbis file's audio is on one page (Vorbis I spec, A.2).
        val bytes = fixture("vorbis_44k_st.ogg")
        val audioPages = pageOffsets(bytes).filter { granule(bytes, it) > 0 }
        assertEquals(1, audioPages.size)
        setGranule(bytes, audioPages[0], granule(bytes, audioPages[0]) - 100)
        assertEquals(OggTrim(delay = 0, padding = 608), scan(bytes).result)
    }

    @Test
    fun `opus gets no start trim from a short first granule`() {
        // The Opus fixture has two audio pages (granules 48000 and 48312). Both 100 short: a Vorbis stream would start
        // 100 frames in; for Opus the pre-skip is the start trim and a short first granule is not one (RFC 7845, 4.5).
        // The end is relative to the page before, so it is where it was.
        val bytes = fixture("opus_48k_st.opus")
        val audioPages = pageOffsets(bytes).filter { granule(bytes, it) > 0 }
        assertEquals(2, audioPages.size)
        for (p in audioPages) setGranule(bytes, p, granule(bytes, p) - 100)
        assertEquals(OggTrim(delay = 0, padding = 648), scan(bytes).result)
    }

    @Test
    fun `another codec in Ogg is left alone`() {
        // One page holding a FLAC-in-Ogg mapping header.
        val packet = byteArrayOf(0x7f) + "FLAC".toByteArray() + ByteArray(46)
        val s = scan(OggWriter(1).page(listOf(packet), granule = 0, type = 0x02).bytes())
        assertFalse(s.scanner.isVorbisOrOpus)
        assertEquals(OggTrim.NONE, s.result)
        assertNull(s.scanner.failure)
    }

    @Test
    fun `a second logical stream stops the scan`() {
        val bytes = fixture("opus_48k_st.opus")
        val other = OggWriter(99).page(listOf(byteArrayOf(1, 2, 3)), granule = 0, type = 0x02).bytes()
        val s = scan(bytes.copyOf(pageOffsets(bytes)[2]) + other)
        assertTrue(s.scanner.isVorbisOrOpus)
        assertEquals(OggTrim.NONE, s.result)
        assertNotNull(s.scanner.failure)
    }

    @Test
    fun `not an Ogg file`() {
        val s = scan(ByteArray(200) { 7 })
        assertEquals(OggTrim.NONE, s.result)
        assertFalse(s.scanner.isVorbisOrOpus)
    }

    @Test
    fun `a corrupt mode number Media3 indexes past is caught and gives no trim`() {
        // As if the stream had three modes (two bits of mode number) and its first audio packet named mode 3:
        // VorbisUtil.getPacketBlockSize then indexes past the modes (ArrayIndexOutOfBoundsException).
        val bytes = fixture("vorbis_44k_st.ogg")
        val audioPage = pageOffsets(bytes)[2]
        val segments = bytes[audioPage + 26].toInt() and 0xff
        bytes[audioPage + 27 + segments] = 0x06 // audio packet (bit 0 clear), mode bits 3
        val threeModes = Array(3) { VorbisUtil.Mode(it == 1, 0, 0, 0) }
        val s = scan(bytes, modes = threeModes)
        assertEquals(OggTrim.NONE, s.result)
        assertTrue(s.scanner.failure!!.contains("ArrayIndexOutOfBounds"), s.scanner.failure)
    }

    // --- Generated streams: the head and the tail only --------------------------------------------------------------

    @Test
    fun `a long opus stream is read at its head and its tail only`() {
        val bytes = longOpus()
        val s = scan(bytes)
        assertEquals(OggTrim(delay = 0, padding = 500), s.result)
        assertTrue(bytes.size > 4_000_000)
        assertTrue(s.bytesRead < 150_000, "read ${s.bytesRead} of ${bytes.size} bytes")
    }

    @Test
    fun `a chained stream after the end is seen in the tail and gives no trim`() {
        val chained = OggWriter(99).page(listOf(opusHead(preSkip = 312)), granule = 0, type = 0x02).bytes()
        val s = scan(longOpus() + chained)
        assertEquals(OggTrim.NONE, s.result)
        assertTrue(s.scanner.failure!!.contains("second logical stream"), s.scanner.failure)
    }

    @Test
    fun `a damaged page in the tail gives no trim`() {
        val bytes = longOpus()
        val pages = pageOffsets(bytes)
        bytes[pages[pages.size - 3] + 100] = (bytes[pages[pages.size - 3] + 100] + 1).toByte() // breaks its CRC
        val s = scan(bytes)
        assertEquals(OggTrim.NONE, s.result)
        assertTrue(s.scanner.failure!!.contains("damaged"), s.scanner.failure)
    }

    @Test
    fun `a false capture pattern in the tail's packets is passed over`() {
        // Every packet of the last pages carries "OggS" and a page-like header in its payload: the search for the first
        // page in the tail window must check the CRC, not the capture pattern alone.
        val s = scan(longOpus(falsePatterns = true))
        assertEquals(OggTrim(delay = 0, padding = 500), s.result)
    }

    @Test
    fun `a lone audio page with a short granule and no end-of-stream flag is trimmed once`() {
        // The fixture's one audio page, its EOS flag cleared and its granule 100 short: end padding 608, not also a
        // start trim of 100 (the first audio page is the last, whatever its flags).
        val bytes = fixture("vorbis_44k_st.ogg")
        val last = pageOffsets(bytes).last()
        bytes[last + 5] = (bytes[last + 5].toInt() and 0x04.inv()).toByte()
        setGranule(bytes, last, granule(bytes, last) - 100)
        fixCrc(bytes, last)
        assertEquals(OggTrim(delay = 0, padding = 608), scan(bytes).result)
    }

    @Test
    fun `a long vorbis stream - the tail backs up for the block size before the last page`() {
        // The fixture's header pages (identification, comment and setup; libvorbis: mode 0 short 256, mode 1 long
        // 2048), then generated packets. The last page starts with the end of a short packet that began on the page
        // before, after a long one: its samples need the long block before it.
        val g = VorbisGen(fixture("vorbis_44k_st.ogg"))
        repeat(800) { g.page(List(40) { it % 7 != 3 }) }
        g.page(List(39) { true }, splitLastAsShort = true)
        val lastPageEnd = g.page(List(6) { true }, lastShortfall = 300)
        val bytes = g.bytes()
        val s = scan(bytes)
        assertEquals(OggTrim(delay = 0, padding = 300), s.result, s.scanner.failure)
        assertTrue(lastPageEnd > 1_500_000)
        assertTrue(s.bytesRead < 150_000, "read ${s.bytesRead} of ${bytes.size} bytes")
    }

    @Test
    fun `a vorbis stream that starts part way into its first page trims the start`() {
        // Every granule 100 short of the samples (the first 100 decoded frames are not part of the stream), and the
        // last page 200 more: start trim 100, end padding 200. Short enough to be read on from the head.
        val g = VorbisGen(fixture("vorbis_44k_st.ogg"), granuleShift = -100)
        repeat(5) { g.page(List(20) { it % 5 != 2 }) }
        g.page(List(8) { true }, lastShortfall = 200)
        assertEquals(OggTrim(delay = 100, padding = 200), scan(g.bytes()).result)
    }

    /**
     * About 4 MB of Opus: 1000 pages of 40 packets (TOC 0xFC: CELT fullband 20 ms, one frame, 960 samples), the last
     * page's granule 500 short. With [falsePatterns], the last 30 pages' packets carry "OggS" headers in their payload.
     */
    private fun longOpus(falsePatterns: Boolean = false): ByteArray {
        val pages = 1000
        val w = OggWriter(7)
        w.page(listOf(opusHead(preSkip = 312)), granule = 0, type = 0x02)
        w.page(listOf("OpusTags".toByteArray() + ByteArray(8)), granule = 0, type = 0)
        var total = 0L
        repeat(pages) { p ->
            val fake = falsePatterns && p >= pages - 30
            val packets = List(40) {
                val payload = ByteArray(99) { 1 }
                if (fake) ("OggS".toByteArray() + byteArrayOf(0, 0) + ByteArray(8) + byteArrayOf(7, 0, 0, 0)).copyInto(payload, 10)
                byteArrayOf(0xFC.toByte()) + payload
            }
            total += 960 * 40
            val last = p == pages - 1
            w.page(packets, granule = if (last) total - 500 else total, type = if (last) 0x04 else 0)
        }
        return w.bytes()
    }

    // --- Ogg pages ---------------------------------------------------------------------------------------------------

    private fun pageOffsets(bytes: ByteArray): List<Int> {
        val offsets = mutableListOf<Int>()
        var i = 0
        while (i + 27 <= bytes.size) {
            offsets += i
            val segments = bytes[i + 26].toInt() and 0xff
            var size = 27 + segments
            for (s in 0 until segments) size += bytes[i + 27 + s].toInt() and 0xff
            i += size
        }
        return offsets
    }

    private fun granule(bytes: ByteArray, page: Int): Long {
        var v = 0L
        for (i in 7 downTo 0) v = (v shl 8) or (bytes[page + 6 + i].toLong() and 0xff)
        return v
    }

    private fun setGranule(bytes: ByteArray, page: Int, granule: Long) {
        for (i in 0 until 8) bytes[page + 6 + i] = (granule shr (8 * i)).toByte()
    }

    private fun fixCrc(bytes: ByteArray, page: Int) {
        val segments = bytes[page + 26].toInt() and 0xff
        var size = 27 + segments
        for (s in 0 until segments) size += bytes[page + 27 + s].toInt() and 0xff
        for (i in 22..25) bytes[page + i] = 0
        val crc = oggCrcBitwise(bytes.copyOfRange(page, page + size))
        for (i in 0 until 4) bytes[page + 22 + i] = (crc shr (8 * i)).toByte()
    }

    private fun opusHead(preSkip: Int): ByteArray =
        "OpusHead".toByteArray() + byteArrayOf(1, 2, preSkip.toByte(), (preSkip shr 8).toByte()) +
            byteArrayOf(0x80.toByte(), 0xBB.toByte(), 0, 0) + byteArrayOf(0, 0, 0)

    /** Writes Ogg pages with their CRC (computed here, bit by bit, apart from the scanner's table). */
    private class OggWriter(private val serial: Int) {
        private val out = ByteArrayOutputStream()
        private var sequence = 0

        val size: Int
            get() = out.size()

        /** A page of whole packets, the last of which may be left open ([openTail] bytes of it, a multiple of 255). */
        fun page(packets: List<ByteArray>, granule: Long, type: Int, openTail: ByteArray? = null): OggWriter {
            val lacing = mutableListOf<Int>()
            val body = ByteArrayOutputStream()
            for (p in packets) {
                var n = p.size
                while (n >= 255) {
                    lacing += 255
                    n -= 255
                }
                lacing += n
                body.write(p)
            }
            if (openTail != null) {
                require(openTail.size % 255 == 0)
                repeat(openTail.size / 255) { lacing += 255 }
                body.write(openTail)
            }
            require(lacing.size <= 255)
            val head = ByteArray(27 + lacing.size)
            "OggS".toByteArray().copyInto(head)
            head[5] = type.toByte()
            for (i in 0 until 8) head[6 + i] = (granule shr (8 * i)).toByte()
            for (i in 0 until 4) head[14 + i] = (serial shr (8 * i)).toByte()
            for (i in 0 until 4) head[18 + i] = (sequence shr (8 * i)).toByte()
            sequence++
            head[26] = lacing.size.toByte()
            lacing.forEachIndexed { i, v -> head[27 + i] = v.toByte() }
            val page = head + body.toByteArray()
            val crc = crc(page)
            for (i in 0 until 4) page[22 + i] = (crc shr (8 * i)).toByte()
            out.write(page)
            return this
        }

        fun raw(bytes: ByteArray) = out.write(bytes)

        fun bytes(): ByteArray = out.toByteArray()

        private fun crc(page: ByteArray): Int = oggCrcBitwise(page)
    }

    /**
     * A Vorbis stream: the fixture's two header pages, then pages of generated audio packets (long or short blocks,
     * 50 bytes each, not decodable), each page's granule the samples so far (Vorbis I: a quarter of the previous block
     * plus a quarter of this one; none for the first packet) plus [granuleShift].
     */
    private inner class VorbisGen(fixtureBytes: ByteArray, private val granuleShift: Long = 0) {
        private val w = OggWriter(littleEndianInt(fixtureBytes, 14))
        private var total = 0L
        private var previousBlock = 0
        private var first = true
        private var open: ByteArray? = null

        init {
            val offsets = pageOffsets(fixtureBytes)
            w.raw(fixtureBytes.copyOfRange(0, offsets[2]))
        }

        private fun packet(long: Boolean) = byteArrayOf(if (long) 0x02 else 0x00) + ByteArray(49) { 4 }

        private fun count(long: Boolean) {
            val block = if (long) 2048 else 256
            if (!first) total += (block + previousBlock) / 4
            first = false
            previousBlock = block
        }

        /**
         * A page of packets (true: long). With [splitLastAsShort] a short packet of 510 bytes follows, its first 255
         * bytes on this page and the rest on the next. [lastShortfall] makes it the last page, its granule that many
         * short of the samples. Returns the stream's size so far.
         */
        fun page(longs: List<Boolean>, splitLastAsShort: Boolean = false, lastShortfall: Long? = null): Int {
            val packets = mutableListOf<ByteArray>()
            val carried = open
            if (carried != null) {
                // The open packet's last 255 bytes end on this page.
                count(long = false)
            }
            for (l in longs) {
                packets += packet(l)
                count(l)
            }
            var tail: ByteArray? = null
            if (splitLastAsShort) {
                val split = byteArrayOf(0x00) + ByteArray(509) { 5 }
                tail = split.copyOfRange(0, 255)
                open = split.copyOfRange(255, 510)
            } else {
                open = null
            }
            val granule = total + granuleShift - (lastShortfall ?: 0)
            val type = (if (carried != null) 0x01 else 0) or (if (lastShortfall != null) 0x04 else 0)
            val list = if (carried != null) listOf(carried) + packets else packets
            w.page(list, granule, type, openTail = tail)
            return w.size
        }

        fun bytes() = w.bytes()
    }

    private fun littleEndianInt(bytes: ByteArray, offset: Int): Int {
        var v = 0
        for (i in 3 downTo 0) v = (v shl 8) or (bytes[offset + i].toInt() and 0xff)
        return v
    }
}

/** The Ogg CRC, bit by bit (apart from the scanner's table); the CRC field must be zero. */
private fun oggCrcBitwise(page: ByteArray): Int {
    var c = 0
    for (b in page) {
        c = c xor ((b.toInt() and 0xff) shl 24)
        repeat(8) { c = if (c < 0) (c shl 1) xor 0x04c11db7 else c shl 1 }
    }
    return c
}
