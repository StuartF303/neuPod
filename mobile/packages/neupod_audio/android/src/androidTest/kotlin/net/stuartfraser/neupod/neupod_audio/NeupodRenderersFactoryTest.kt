// SPDX-License-Identifier: MPL-2.0

package net.stuartfraser.neupod.neupod_audio

import android.os.Handler
import android.os.Looper
import androidx.annotation.OptIn
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.audio.AudioRendererEventListener
import androidx.media3.exoplayer.audio.MediaCodecAudioRenderer
import androidx.media3.exoplayer.video.VideoRendererEventListener
import androidx.test.platform.app.InstrumentationRegistry
import kotlin.test.assertEquals
import kotlin.test.assertTrue
import org.junit.Test

/**
 * The renderers the engine's ExoPlayer gets from [NeupodRenderersFactory], with the real Media3 (decision 0018):
 * exactly one [Mp3AwareAudioRenderer], no plain MediaCodecAudioRenderer left (MP3 would play 529 frames off without a
 * sound), and the ALAC renderer ahead of it (decision 0016). Instrumented, because DefaultRenderersFactory needs a real
 * Context and the module has no Robolectric.
 */
@OptIn(UnstableApi::class)
class NeupodRenderersFactoryTest {
    @Test
    fun audioRenderers_oneMp3AwareAfterAlac() {
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val renderers = NeupodRenderersFactory(context).createRenderers(
            Handler(Looper.getMainLooper()),
            object : VideoRendererEventListener {},
            object : AudioRendererEventListener {},
            { },
            { },
        )
        val names = renderers.joinToString { it.javaClass.name }
        val mp3Aware = renderers.indices.filter { renderers[it] is Mp3AwareAudioRenderer }
        assertEquals(1, mp3Aware.size, names)
        assertTrue(renderers.none { it.javaClass == MediaCodecAudioRenderer::class.java }, names)
        val alac = renderers.indexOfFirst { it is AlacAudioRenderer }
        assertTrue(alac in 0 until mp3Aware.single(), names)
        renderers.forEach { it.release() }
    }
}
