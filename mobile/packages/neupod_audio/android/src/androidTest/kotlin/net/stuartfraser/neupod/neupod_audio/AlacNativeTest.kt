// SPDX-License-Identifier: MPL-2.0

package net.stuartfraser.neupod.neupod_audio

import androidx.annotation.OptIn
import androidx.media3.common.Format
import androidx.media3.common.Metadata
import androidx.media3.common.MimeTypes
import androidx.media3.common.util.UnstableApi
import androidx.media3.decoder.DecoderInputBuffer
import androidx.media3.extractor.metadata.id3.InternalFrame
import androidx.test.platform.app.InstrumentationRegistry
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.MessageDigest
import kotlin.random.Random
import kotlin.test.assertEquals
import kotlin.test.assertNotEquals
import kotlin.test.assertNull
import kotlin.test.assertTrue
import org.json.JSONObject
import org.junit.Test

/**
 * The ALAC decoder below the player: packets read straight from the fixtures' MP4 boxes and fed to [AlacNative]
 * and [AlacDecoder] (decision 0016).
 *
 * - The packets decode to the manifest's PCM.
 * - Damaged, truncated and random packets, in buffers exactly their own size, never crash the process (a read past
 *   the packet is what alac_jni.c's scratch buffer prevents); each one decodes or reports an error.
 * - A packet that decodes no channel leaves silence, not the previous packet's audio.
 * - `iTunSMPB`'s length ends the decoder's output (the padding route in AlacAudioRenderer).
 */
@OptIn(UnstableApi::class)
class AlacNativeTest {
    private val assets = InstrumentationRegistry.getInstrumentation().context.assets

    @Test
    fun packets_decodeToTheManifestPcm() {
        for (name in FIXTURES) {
            val file = Mp4Alac.read(assets.open(name).use { it.readBytes() })
            val pcm = decodeAll(file.cookie, file.packets)
            val entry = manifest(name)
            assertEquals(entry.getString("pcm_md5"), md5(pcm), name)
        }
    }

    @Test
    fun damagedPackets_neverCrash() {
        val random = Random(20261130)
        var decoded = 0
        var rejected = 0
        for (name in FIXTURES) {
            val file = Mp4Alac.read(assets.open(name).use { it.readBytes() })
            val handle = AlacNative.nativeOpen(file.cookie)
            assertNotEquals(0L, handle)
            val config = AlacConfig.of(AlacNative.nativeConfig(handle))
            val output = ByteBuffer.allocateDirect(config.frameLength * config.bytesPerFrame)
            val maxPacket = file.packets.maxOf { it.size }
            fun feed(bytes: ByteArray) {
                if (bytes.isEmpty()) return
                // Exactly the packet's size: no padding for a read past the end to land in.
                val input = ByteBuffer.allocateDirect(bytes.size).put(bytes)
                input.flip()
                val result = AlacNative.nativeDecode(handle, input, bytes.size, output)
                if (result >= 0) {
                    assertTrue(result <= output.capacity() && result % config.bytesPerFrame == 0)
                    decoded++
                } else {
                    rejected++
                }
            }
            repeat(ROUNDS) {
                val packet = file.packets[random.nextInt(file.packets.size)]
                // Truncated: the header promises more than is there.
                feed(packet.copyOf(1 + random.nextInt(packet.size)))
                // Bit flips anywhere, the header included.
                feed(packet.copyOf().also { p -> repeat(1 + random.nextInt(8)) { p[random.nextInt(p.size)] = random.nextInt(256).toByte() } })
                // Random bytes of any length up to twice the largest packet, and short ones.
                feed(random.nextBytes(1 + random.nextInt(maxPacket * 2)))
                feed(random.nextBytes(1 + random.nextInt(16)))
                // Short hand-made element headers (a channel pair, a single channel) with nothing after them.
                feed(byteArrayOf(0x20, 0x00, 0x00, 0x13, 0x00, 0x00, 0x10, 0x00))
                feed(byteArrayOf(0x00, 0x00, 0x00, 0x13, 0x00, 0x00, 0x10, 0x00))
            }
            AlacNative.nativeClose(handle)
        }
        android.util.Log.i("AlacNativeTest", "fuzz: $decoded decoded, $rejected rejected, no crash")
        assertTrue(rejected > 0)
    }

    @Test
    fun packetWithNoChannel_leavesSilence() {
        val file = Mp4Alac.read(assets.open("alac24_48k_st.m4a").use { it.readBytes() })
        val handle = AlacNative.nativeOpen(file.cookie)
        val config = AlacConfig.of(AlacNative.nativeConfig(handle))
        val output = ByteBuffer.allocateDirect(config.frameLength * config.bytesPerFrame)
        val first = file.packets[0]
        val written = AlacNative.nativeDecode(handle, direct(first), first.size, output)
        assertTrue(written > 0)
        assertTrue((0 until written).any { output.get(it) != 0.toByte() }, "the tone is not silent")
        // ID_END (tag 7) as the first element: no channel is decoded.
        val end = byteArrayOf(0xE0.toByte(), 0, 0, 0)
        val result = AlacNative.nativeDecode(handle, direct(end), end.size, output)
        assertTrue(result >= 0)
        assertTrue((0 until output.capacity()).all { output.get(it) == 0.toByte() }, "stale audio after ID_END")
        AlacNative.nativeClose(handle)
    }

    @Test
    fun itunesLength_endsTheOutput() {
        val file = Mp4Alac.read(assets.open("alac16_44k_st.m4a").use { it.readBytes() })
        // afconvert's own iTunSMPB for this file: no delay, 956 padding (whole packets), 44,100 frames.
        assertEquals(44100, frames(file, itunes(0, 956, 44100), padding = 956))
        // A length shorter than the packets: the decoder stops there, mid-packet.
        assertEquals(44000, frames(file, itunes(0, 1056, 44000), padding = 1056))
        // The same in renderer time: ExoPlayer's renderers start at a large offset.
        assertEquals(44000, frames(file, itunes(0, 1056, 44000), padding = 1056, offsetUs = 1_000_000_000_000L))
        // Padding from an edit list (iTunSMPB disagrees with the format): no end, every decoded frame.
        assertEquals(44100, frames(file, itunes(0, 956, 44100), padding = 0))
        // iTunSMPB with no length: the padding is still iTunSMPB's (the sink gets none), and every frame is output.
        val noLength = Format.Builder()
            .setEncoderPadding(956)
            .setMetadata(Metadata(InternalFrame("com.apple.iTunes", "iTunSMPB", " 00000000 00000000 000003BC")))
            .build()
        assertTrue(AlacGapless.paddingIsItunes(noLength))
        assertNull(AlacGapless.endFrame(noLength))
        assertEquals(44100, frames(file, " 00000000 00000000 000003BC", padding = 956))
    }

    // --- Helpers ----------------------------------------------------------------------------------------------

    private fun itunes(delay: Int, padding: Int, length: Long): String =
        " 00000000 %08X %08X %016X 00000000 00000000 00000000 00000000".format(delay, padding, length)

    /** Frames [AlacDecoder] outputs for [file], given a format with this iTunSMPB and encoder padding. */
    private fun frames(file: Mp4Alac, smpb: String, padding: Int, offsetUs: Long = 0): Int {
        val format = Format.Builder()
            .setSampleMimeType(MimeTypes.AUDIO_ALAC)
            .setInitializationData(listOf(file.cookie))
            .setEncoderPadding(padding)
            .setMetadata(Metadata(InternalFrame("com.apple.iTunes", "iTunSMPB", smpb)))
            .build()
        val decoder = AlacDecoder(format, 2, 2, AlacGapless.endFrame(format) ?: AlacDecoder.NO_END, offsetUs)
        val rate = decoder.config.sampleRate
        var total = 0
        var start = 0L
        try {
            for (packet in file.packets) {
                val input = decoder.dequeueInputBuffer()!!
                input.ensureSpaceForWrite(packet.size)
                input.data!!.put(packet)
                input.flip()
                input.timeUs = offsetUs + start * 1_000_000 / rate
                decoder.queueInputBuffer(input)
                var output = decoder.dequeueOutputBuffer()
                while (output == null) {
                    Thread.sleep(1)
                    output = decoder.dequeueOutputBuffer()
                }
                if (!output.shouldBeSkipped) total += output.data!!.remaining() / decoder.config.bytesPerFrame
                start += decoder.config.frameLength
                output.release()
            }
        } finally {
            decoder.release()
        }
        return total
    }

    private fun decodeAll(cookie: ByteArray, packets: List<ByteArray>): ByteArray {
        val handle = AlacNative.nativeOpen(cookie)
        assertNotEquals(0L, handle)
        val config = AlacConfig.of(AlacNative.nativeConfig(handle))
        val output = ByteBuffer.allocateDirect(config.frameLength * config.bytesPerFrame)
        val out = ByteArrayOutputStream()
        for (packet in packets) {
            val n = AlacNative.nativeDecode(handle, direct(packet), packet.size, output)
            assertTrue(n >= 0, "packet did not decode: $n")
            val bytes = ByteArray(n)
            output.position(0)
            output.get(bytes)
            output.clear()
            out.write(bytes)
        }
        AlacNative.nativeClose(handle)
        return out.toByteArray()
    }

    private fun direct(bytes: ByteArray): ByteBuffer = ByteBuffer.allocateDirect(bytes.size).put(bytes).also { it.flip() }

    private fun manifest(name: String): JSONObject {
        val files = JSONObject(assets.open("manifest.json").bufferedReader().use { it.readText() }).getJSONArray("files")
        for (i in 0 until files.length()) {
            if (files.getJSONObject(i).getString("path") == name) return files.getJSONObject(i)
        }
        error("$name is not in manifest.json")
    }

    /** An ALAC track's cookie and packets, read from its stsd, stsz, stsc and stco boxes. */
    private class Mp4Alac(val cookie: ByteArray, val packets: List<ByteArray>) {
        companion object {
            fun read(file: ByteArray): Mp4Alac {
                val b = ByteBuffer.wrap(file).order(ByteOrder.BIG_ENDIAN)
                fun box(type: String, from: Int = 0): Int {
                    val t = type.toByteArray()
                    for (i in from until file.size - 4) {
                        if (file[i] == t[0] && file[i + 1] == t[1] && file[i + 2] == t[2] && file[i + 3] == t[3]) return i - 4
                    }
                    error("no $type box")
                }
                // The sample entry is an 'alac' box; the cookie is the full box of the same name inside it.
                val entry = box("alac")
                val inner = box("alac", entry + 8)
                val cookie = file.copyOfRange(inner + 12, inner + b.getInt(inner))
                val stsz = box("stsz")
                val count = b.getInt(stsz + 16)
                val sizes = IntArray(count) { b.getInt(stsz + 20 + 4 * it) }
                val stco = box("stco")
                val offsets = IntArray(b.getInt(stco + 12)) { b.getInt(stco + 16 + 4 * it) }
                val stsc = box("stsc")
                val runs = List(b.getInt(stsc + 12)) { b.getInt(stsc + 16 + 12 * it) to b.getInt(stsc + 20 + 12 * it) }
                val packets = mutableListOf<ByteArray>()
                for ((chunk, offset) in offsets.withIndex()) {
                    val perChunk = runs.last { it.first <= chunk + 1 }.second
                    var at = offset
                    repeat(perChunk) {
                        val size = sizes[packets.size]
                        packets += file.copyOfRange(at, at + size)
                        at += size
                    }
                }
                check(packets.size == count) { "${packets.size} packets, stsz says $count" }
                return Mp4Alac(cookie, packets)
            }
        }
    }

    private companion object {
        val FIXTURES = listOf("alac16_44k_st.m4a", "alac24_48k_st.m4a")
        const val ROUNDS = 3000

        fun md5(bytes: ByteArray): String =
            MessageDigest.getInstance("MD5").digest(bytes).joinToString("") { "%02x".format(it) }
    }
}
