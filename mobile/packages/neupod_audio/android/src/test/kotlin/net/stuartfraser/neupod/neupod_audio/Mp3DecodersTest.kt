// SPDX-License-Identifier: MPL-2.0

package net.stuartfraser.neupod.neupod_audio

import androidx.annotation.OptIn
import androidx.media3.common.Format
import androidx.media3.common.MimeTypes
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.mediacodec.MediaCodecInfo
import androidx.media3.exoplayer.mediacodec.MediaCodecSelector
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertSame

/**
 * Which MP3 decoder is chosen, and the delay and padding the sink gets for it (decision 0018): the LAME header's own
 * for a decoder that removes its 529-sample delay, Mp3Extractor's for any other decoder or none.
 */
@OptIn(UnstableApi::class)
class Mp3DecodersTest {
    // mp3_44k_st.mp3: LAME delay 576, padding 1404; Mp3Extractor's 576 + 529 and 1404 - 529.
    private val lame = LameGapless(576, 1404)
    private val media3 = Format.Builder().setSampleMimeType(MimeTypes.AUDIO_MPEG).setEncoderDelay(1105)
        .setEncoderPadding(875).build()
    private val extracted = lame.attachTo(media3)

    private fun codec(name: String, mimeType: String = MimeTypes.AUDIO_MPEG) = MediaCodecInfo.newInstance(
        name,
        mimeType,
        mimeType,
        /* capabilities= */ null,
        /* hardwareAccelerated= */ !name.startsWith("c2.android") && !name.startsWith("OMX.google"),
        /* softwareOnly= */ name.startsWith("c2.android") || name.startsWith("OMX.google"),
        /* vendor= */ !name.startsWith("c2.android") && !name.startsWith("OMX.google"),
        /* forceDisableAdaptive= */ false,
        /* forceSecure= */ false,
    )

    private fun selected(mimeType: String, vararg names: String): List<String> {
        val base = MediaCodecSelector { mime, _, _ -> names.map { codec(it, mime) } }
        return Mp3Decoders.selector(base).getDecoderInfos(mimeType, false, false).map { it.name }
    }

    @Test
    fun `the extractor attaches the header and leaves Mp3Extractor's values`() {
        assertEquals(lame, extracted.customData)
        assertEquals(1105, extracted.encoderDelay)
        assertEquals(875, extracted.encoderPadding)
        // Values not derived from this header (iTunSMPB, another encoder): nothing attached.
        val other = Format.Builder().setSampleMimeType(MimeTypes.AUDIO_MPEG).setEncoderDelay(2112)
            .setEncoderPadding(100).build()
        assertSame(other, lame.attachTo(other))
    }

    @Test
    fun `an allowlisted decoder gets the header's own values`() {
        for (name in listOf("c2.android.mp3.decoder", "OMX.google.mp3.decoder")) {
            val sink = Mp3Decoders.sinkFormat(extracted, name)
            assertEquals(576, sink.encoderDelay, name)
            assertEquals(1404, sink.encoderPadding, name)
            // 46080 decoded frames, the source's frame 0 at frame 576: the source's 44100 exactly.
            assertEquals(44100, 46080 - sink.encoderDelay - sink.encoderPadding)
        }
    }

    @Test
    fun `a decoder not allowlisted gets Mp3Extractor's values`() {
        for (name in listOf("c2.sec.mp3.decoder", "OMX.qcom.audio.decoder.mp3", "c2.android.mp3.decoder.vendor", "")) {
            assertSame(extracted, Mp3Decoders.sinkFormat(extracted, name), name)
        }
    }

    @Test
    fun `no decoder (bypass) gets Mp3Extractor's values`() {
        assertSame(extracted, Mp3Decoders.sinkFormat(extracted, null))
    }

    @Test
    fun `a Format without the header, or not MP3, is left alone`() {
        assertSame(media3, Mp3Decoders.sinkFormat(media3, "c2.android.mp3.decoder"))
        val aac = Format.Builder().setSampleMimeType(MimeTypes.AUDIO_AAC).setEncoderDelay(1105)
            .setEncoderPadding(875).setCustomData(lame).build()
        assertSame(aac, Mp3Decoders.sinkFormat(aac, "c2.android.mp3.decoder"))
    }

    @Test
    fun `the allowlisted decoder is preferred for MP3`() {
        assertEquals(
            listOf("c2.android.mp3.decoder", "OMX.vendor.mp3.hw", "c2.vendor.mp3.decoder"),
            selected(MimeTypes.AUDIO_MPEG, "OMX.vendor.mp3.hw", "c2.android.mp3.decoder", "c2.vendor.mp3.decoder"),
        )
        assertEquals(
            listOf("c2.android.mp3.decoder", "OMX.google.mp3.decoder", "c2.vendor.mp3.decoder"),
            selected(MimeTypes.AUDIO_MPEG, "c2.vendor.mp3.decoder", "c2.android.mp3.decoder", "OMX.google.mp3.decoder"),
        )
    }

    @Test
    fun `without an allowlisted decoder the order is Media3's`() {
        assertEquals(
            listOf("c2.vendor.mp3.decoder", "OMX.vendor.mp3.hw"),
            selected(MimeTypes.AUDIO_MPEG, "c2.vendor.mp3.decoder", "OMX.vendor.mp3.hw"),
        )
        assertEquals(emptyList(), selected(MimeTypes.AUDIO_MPEG))
    }

    @Test
    fun `other types keep Media3's order`() {
        assertEquals(
            listOf("c2.vendor.aac.decoder", "c2.android.aac.decoder"),
            selected(MimeTypes.AUDIO_AAC, "c2.vendor.aac.decoder", "c2.android.aac.decoder"),
        )
        // Even a list that happens to hold an MP3 decoder's name.
        assertEquals(
            listOf("x.decoder", "c2.android.mp3.decoder"),
            selected(MimeTypes.AUDIO_FLAC, "x.decoder", "c2.android.mp3.decoder"),
        )
    }

    @Test
    fun `the generic preference keeps the rest in order`() {
        assertEquals(listOf("b", "a", "c"), Mp3Decoders.preferred(MimeTypes.AUDIO_MPEG, listOf("a", "b", "c")) {
            if (it == "b") "c2.android.mp3.decoder" else it
        })
    }
}

/** The renderer swap in NeupodRenderersFactory, on plain values (the real factory: NeupodRenderersFactoryTest). */
class ReplaceEachTest {
    @Test
    fun `the one target is replaced in place`() {
        val r = replaceEach(listOf("alac", "mediacodec", "midi"), { it == "mediacodec" }) { "mp3aware" }
        assertEquals(listOf("alac", "mp3aware", "midi"), r.renderers)
        assertEquals(1, r.count)
    }

    @Test
    fun `no target, or two, is counted so the factory can report it`() {
        assertEquals(0, replaceEach(listOf("alac", "subclass"), { it == "mediacodec" }) { "x" }.count)
        assertEquals(2, replaceEach(listOf("mediacodec", "mediacodec"), { it == "mediacodec" }) { "x" }.count)
    }
}
