// SPDX-License-Identifier: MPL-2.0

package net.stuartfraser.neupod.neupod_audio

import androidx.media3.common.C
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith

class RoundShuffleOrderTest {
    /** The play order, from the first index to the end. */
    private fun order(o: RoundShuffleOrder): List<Int> =
        generateSequence(o.firstIndex) { o.getNextIndex(it).takeIf { n -> n != C.INDEX_UNSET } }.toList()

    @Test
    fun `the last entry is last and the round's first opens the order`() {
        val o = RoundShuffleOrder(5, 2)
        assertEquals(listOf(2, 0, 1, 3, 4), order(o))
        assertEquals(4, o.lastIndex)
        // Nothing follows the last entry: under repeat all the player wraps to the first, entry 2.
        assertEquals(C.INDEX_UNSET, o.getNextIndex(4))
        assertEquals(2, o.firstIndex)
    }

    @Test
    fun `previous is the reverse of next`() {
        val o = RoundShuffleOrder(5, 2)
        for (i in 0 until 5) {
            val next = o.getNextIndex(i)
            if (next != C.INDEX_UNSET) assertEquals(i, o.getPreviousIndex(next))
        }
        assertEquals(C.INDEX_UNSET, o.getPreviousIndex(2))
    }

    @Test
    fun `round's first at 0 is the identity`() {
        assertEquals(listOf(0, 1, 2), order(RoundShuffleOrder(3, 0)))
    }

    @Test
    fun `an edit gives the identity back`() {
        val o = RoundShuffleOrder(4, 1)
        assertEquals(5, o.cloneAndInsert(0, 1).length)
        assertEquals(2, o.cloneAndRemove(1, 3).length)
        assertEquals(0, o.cloneAndClear().length)
        assertEquals(1, o.cloneAndInsert(0, 1).getNextIndex(0))
    }

    @Test
    fun `the round's first cannot be the last entry`() {
        assertFailsWith<IllegalArgumentException> { RoundShuffleOrder(3, 2) }
    }
}
