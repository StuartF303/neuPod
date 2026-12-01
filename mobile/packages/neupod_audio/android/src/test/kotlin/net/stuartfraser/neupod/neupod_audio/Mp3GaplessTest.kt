// SPDX-License-Identifier: MPL-2.0

package net.stuartfraser.neupod.neupod_audio

import androidx.annotation.OptIn
import androidx.media3.common.C
import androidx.media3.common.DataReader
import androidx.media3.common.Format
import androidx.media3.common.MimeTypes
import androidx.media3.common.util.ParsableByteArray
import androidx.media3.common.util.UnstableApi
import androidx.media3.extractor.DefaultExtractorInput
import java.io.File
import kotlin.test.BeforeTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull
import kotlin.test.assertSame

/**
 * The LAME header read from the app's MP3 fixtures (mobile/integration_test/assets/audio; LAME 4.0, delay 576), and
 * the Format the platform decoder's sink gets from it.
 */
@OptIn(UnstableApi::class)
class Mp3GaplessTest {
    // Media3 decides whether ParsableByteArray checks its limit from Build.FINGERPRINT, which the JVM's android.jar
    // leaves null; check it, as Media3's own tests do.
    @BeforeTest
    fun strictParsing() = ParsableByteArray.setShouldEnforceLimitOnLegacyMethods(true)

    private val fixtures = File("../../../integration_test/assets/audio")

    private fun read(bytes: ByteArray): LameGapless? {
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
        val result = readLameGapless(input)
        // Peeking only: the extractor then reads from the start.
        assertEquals(0, input.position)
        return result
    }

    @Test
    fun `the fixtures' LAME headers`() {
        // 40 frames of 1152 = 46080 = 576 + 44100 + 1404, and so on (the manifest's frame counts).
        assertEquals(LameGapless(576, 1404), read(File(fixtures, "mp3_44k_st.mp3").readBytes()))
        assertEquals(LameGapless(576, 995), read(File(fixtures, "gapless_mp3_a.mp3").readBytes()))
        assertEquals(LameGapless(576, 823), read(File(fixtures, "gapless_mp3_b.mp3").readBytes()))
    }

    @Test
    fun `not an MP3 with a LAME header`() {
        assertNull(read(File(fixtures, "flac16_44k_st.flac").readBytes()))
        assertNull(read(ByteArray(10)))
    }

    @Test
    fun `Mp3Extractor's values become the header's own`() {
        // Mp3Extractor: delay 576 + 529, padding 1404 - 529.
        val media3 = Format.Builder().setSampleMimeType(MimeTypes.AUDIO_MPEG).setEncoderDelay(1105)
            .setEncoderPadding(875).build()
        val out = LameGapless(576, 1404).forPlatformDecoder(media3)
        assertEquals(576, out.encoderDelay)
        assertEquals(1404, out.encoderPadding)
        // The decoder gives 46080 frames, the source's frame 0 at its frame 576: what is left is the source exactly.
        assertEquals(44100, 46080 - out.encoderDelay - out.encoderPadding)
    }

    @Test
    fun `a padding shorter than the decoder delay`() {
        // Mp3Extractor clamps 300 - 529 to 0.
        val media3 = Format.Builder().setEncoderDelay(1105).setEncoderPadding(0).build()
        assertEquals(300, LameGapless(576, 300).forPlatformDecoder(media3).encoderPadding)
    }

    @Test
    fun `values from elsewhere (iTunSMPB) are left alone`() {
        val other = Format.Builder().setEncoderDelay(2112).setEncoderPadding(100).build()
        assertSame(other, LameGapless(576, 1404).forPlatformDecoder(other))
    }
}
