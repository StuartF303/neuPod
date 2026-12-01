// SPDX-License-Identifier: MPL-2.0

package net.stuartfraser.neupod.neupod_audio

import java.nio.ByteBuffer
import kotlin.test.Test
import kotlin.test.assertEquals

/** The debug capture's copy of Media3's trimming rules (src/debug PcmCapture.kt), on one-byte frames. */
class DirectTrimTest {
    private fun DirectTrim.feed(vararg chunks: IntRange): List<Int> = chunks.flatMap { range ->
        val out = take(ByteBuffer.wrap(range.map { it.toByte() }.toByteArray())) ?: return@flatMap emptyList()
        List(out.remaining()) { out.get().toInt() }
    }

    @Test
    fun `delay and padding are dropped whatever the buffer sizes`() {
        val trim = DirectTrim()
        trim.configure(delayFrames = 3, paddingFrames = 4, frameSize = 1)
        // 0..19 in uneven buffers: 3..15 reach the track, 16..19 stay held.
        assertEquals((3..15).toList(), trim.feed(0..1, 2..6, 7..7, 8..17, 18..19))
    }

    @Test
    fun `a gapless switch drops the previous stream's padding`() {
        val trim = DirectTrim()
        trim.configure(delayFrames = 0, paddingFrames = 2, frameSize = 1)
        val a = trim.feed(0..9)
        trim.configure(delayFrames = 1, paddingFrames = 0, frameSize = 1)
        val b = trim.feed(100..104)
        assertEquals((0..7).toList() + (101..104).toList(), a + b)
    }

    @Test
    fun `a seek drops what is held and does not trim the start again`() {
        val trim = DirectTrim()
        trim.configure(delayFrames = 2, paddingFrames = 2, frameSize = 1)
        val before = trim.feed(0..9)
        trim.flushed()
        val after = trim.feed(50..55)
        assertEquals((2..7).toList() + (50..53).toList(), before + after)
    }

    @Test
    fun `no trim passes everything`() {
        val trim = DirectTrim()
        trim.configure(delayFrames = 0, paddingFrames = 0, frameSize = 4)
        assertEquals((0..11).toList(), trim.feed(0..11))
    }
}
