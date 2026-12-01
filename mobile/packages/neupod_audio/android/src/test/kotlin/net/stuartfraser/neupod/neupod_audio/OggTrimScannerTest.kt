// SPDX-License-Identifier: MPL-2.0

package net.stuartfraser.neupod.neupod_audio

import androidx.annotation.OptIn
import androidx.media3.common.C
import androidx.media3.common.DataReader
import androidx.media3.common.util.ParsableByteArray
import androidx.media3.common.util.UnstableApi
import androidx.media3.extractor.DefaultExtractorInput
import java.io.File
import kotlin.test.BeforeTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

/**
 * The Ogg trim worked out from the app's fixtures (mobile/integration_test/assets/audio). The expected end paddings
 * are what the API 29 and 36 emulators decoded past the source's length before the fix (44608 - 44100 Vorbis frames,
 * 48648 - 48000 Opus frames, the Vorbis join 355 frames late), and what the files' own packets and last granules say.
 */
@OptIn(UnstableApi::class)
class OggTrimScannerTest {
    // Media3 decides whether ParsableByteArray checks its limit from Build.FINGERPRINT, which the JVM's android.jar
    // leaves null; check it, as Media3's own tests do.
    @BeforeTest
    fun strictParsing() = ParsableByteArray.setShouldEnforceLimitOnLegacyMethods(true)

    private val fixtures = File("../../../integration_test/assets/audio")

    private fun scan(bytes: ByteArray): OggTrimScanner {
        var position = 0
        val reader = DataReader { buffer, offset, length ->
            if (position >= bytes.size) {
                C.RESULT_END_OF_INPUT
            } else {
                val n = minOf(length, bytes.size - position)
                System.arraycopy(bytes, position, buffer, offset, n)
                position += n
                n
            }
        }
        val input = DefaultExtractorInput(reader, 0, bytes.size.toLong())
        val scanner = OggTrimScanner()
        // A few pages per call, as the extractor reads them.
        while (!scanner.readPages(input, 3)) assertEquals(scanner.nextPagePosition, input.position)
        return scanner
    }

    private fun fixture(name: String) = File(fixtures, name).readBytes()

    @Test
    fun `vorbis - the last page's granule trims the padding of the last packet`() {
        val s = scan(fixture("vorbis_44k_st.ogg"))
        assertEquals(OggTrim(delay = 0, padding = 508), s.result())
        assertNull(s.failure)
    }

    @Test
    fun `vorbis gapless track A - the 355 frames the join came late`() {
        assertEquals(OggTrim(delay = 0, padding = 355), scan(fixture("gapless_vorbis_a.ogg")).result())
    }

    @Test
    fun `opus - end padding only, the decoder drops the pre-skip itself`() {
        // 48960 frames of packets: 312 pre-skip (dropped by the decoder), 48000 of audio, 648 past the last granule.
        assertEquals(OggTrim(delay = 0, padding = 648), scan(fixture("opus_48k_st.opus")).result())
    }

    @Test
    fun `a file cut off part way through a page is trimmed by the pages it has`() {
        val bytes = fixture("opus_48k_st.opus")
        val s = scan(bytes.copyOf(bytes.size - 100))
        assertNull(s.failure)
        // The granule of an inner page is where its packets end: nothing to trim.
        assertEquals(OggTrim.NONE, s.result())
    }

    @Test
    fun `a last granule the packets contradict is not trusted`() {
        val bytes = fixture("opus_48k_st.opus")
        val last = lastPage(bytes)
        // 0.5 s less than the packets reach: more than the last page holds.
        setGranule(bytes, last, granule(bytes, last) - 24000)
        val s = scan(bytes)
        assertEquals(OggTrim.NONE, s.result())
        assertNotNull(s.failure)
    }

    @Test
    fun `a granule past the packets is not trusted either`() {
        val bytes = fixture("vorbis_44k_st.ogg")
        val last = lastPage(bytes)
        setGranule(bytes, last, granule(bytes, last) + 1000)
        val s = scan(bytes)
        assertEquals(OggTrim.NONE, s.result())
        assertNotNull(s.failure)
    }

    @Test
    fun `a stream that starts part way into its first page trims the start`() {
        // The Opus fixture has two audio pages (granules 48000 and 48312). Both 100 short: the stream declares that its
        // first 100 frames (after the pre-skip) are not part of it, and its end is where it was.
        val bytes = fixture("opus_48k_st.opus")
        val audioPages = pageOffsets(bytes).filter { granule(bytes, it) > 0 }
        assertEquals(2, audioPages.size)
        for (p in audioPages) setGranule(bytes, p, granule(bytes, p) - 100)
        assertEquals(OggTrim(delay = 100, padding = 648), scan(bytes).result())
    }

    @Test
    fun `when the first audio page is the last a short granule is end trim only`() {
        // All of this Vorbis file's audio is on one page (Vorbis I spec, A.2).
        val bytes = fixture("vorbis_44k_st.ogg")
        val audioPages = pageOffsets(bytes).filter { granule(bytes, it) > 0 }
        assertEquals(1, audioPages.size)
        setGranule(bytes, audioPages[0], granule(bytes, audioPages[0]) - 100)
        assertEquals(OggTrim(delay = 0, padding = 608), scan(bytes).result())
    }

    @Test
    fun `another codec in Ogg is left alone`() {
        // One page holding a FLAC-in-Ogg mapping header.
        val packet = byteArrayOf(0x7f) + "FLAC".toByteArray() + ByteArray(46)
        val page = page(packet, granule = 0, type = 0x02)
        val s = scan(page)
        assertFalse(s.isVorbisOrOpus)
        assertEquals(OggTrim.NONE, s.result())
        assertNull(s.failure)
    }

    @Test
    fun `a second logical stream stops the scan`() {
        val bytes = fixture("opus_48k_st.opus")
        val other = page(byteArrayOf(1, 2, 3), granule = 0, type = 0x02, serial = 99)
        val s = scan(bytes.copyOf(pageOffsets(bytes)[2]) + other)
        assertTrue(s.isVorbisOrOpus)
        assertEquals(OggTrim.NONE, s.result())
        assertNotNull(s.failure)
    }

    @Test
    fun `not an Ogg file`() {
        val s = scan(ByteArray(200) { 7 })
        assertEquals(OggTrim.NONE, s.result())
        assertFalse(s.isVorbisOrOpus)
    }

    // --- Ogg pages --------------------------------------------------------------------------------------------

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

    private fun lastPage(bytes: ByteArray) = pageOffsets(bytes).last()

    private fun granule(bytes: ByteArray, page: Int): Long {
        var v = 0L
        for (i in 7 downTo 0) v = (v shl 8) or (bytes[page + 6 + i].toLong() and 0xff)
        return v
    }

    private fun setGranule(bytes: ByteArray, page: Int, granule: Long) {
        for (i in 0 until 8) bytes[page + 6 + i] = (granule shr (8 * i)).toByte()
    }

    /** One page holding one packet (under 255 bytes); no CRC (the scan does not check it). */
    private fun page(packet: ByteArray, granule: Long, type: Int, serial: Int = 1): ByteArray {
        require(packet.size < 255)
        val head = ByteArray(28)
        "OggS".toByteArray().copyInto(head)
        head[5] = type.toByte()
        for (i in 0 until 8) head[6 + i] = (granule shr (8 * i)).toByte()
        for (i in 0 until 4) head[14 + i] = (serial shr (8 * i)).toByte()
        head[26] = 1
        head[27] = packet.size.toByte()
        return head + packet
    }
}
