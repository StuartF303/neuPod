// SPDX-License-Identifier: MPL-2.0

package net.stuartfraser.neupod.neupod_audio

import android.content.Context
import android.net.Uri
import android.os.Handler
import android.os.HandlerThread
import android.util.Log
import androidx.annotation.OptIn
import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.DecoderReuseEvaluation
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.Renderer
import androidx.media3.exoplayer.RenderersFactory
import androidx.media3.exoplayer.analytics.AnalyticsListener
import androidx.media3.exoplayer.audio.AudioSink
import androidx.media3.exoplayer.audio.DefaultAudioSink
import androidx.media3.exoplayer.audio.ForwardingAudioSink
import androidx.media3.exoplayer.audio.MediaCodecAudioRenderer
import androidx.media3.exoplayer.mediacodec.MediaCodecSelector
import androidx.test.platform.app.InstrumentationRegistry
import java.io.ByteArrayOutputStream
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.MessageDigest
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.math.roundToInt
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import org.json.JSONObject
import org.junit.Test

/**
 * Decodes the app's ALAC and high-resolution FLAC fixtures (`mobile/integration_test/assets/audio`, read from this
 * test's assets) through Media3 and compares the PCM the decoder hands to the audio sink with the MD5 in the
 * fixtures' `manifest.json`: the exact samples, at the file's own rate and depth (decision 0016).
 *
 * Runs on a device or emulator: `./gradlew :neupod_audio:connectedDebugAndroidTest` from mobile/android.
 */
@OptIn(UnstableApi::class)
class AlacFlacDecodeTest {
    private val context: Context = InstrumentationRegistry.getInstrumentation().targetContext
    private val testAssets = InstrumentationRegistry.getInstrumentation().context.assets

    @Test
    fun alac16_decodesToTheSourcePcm() = checkAlac("alac16_44k_st.m4a")

    @Test
    fun alac24_decodesToTheSourcePcmAt24Bit() = checkAlac("alac24_48k_st.m4a")

    /** The renderer the app's factory builds is ours, ahead of MediaCodec. */
    @Test
    fun alac_isDecodedByAppleDecoderInTheAppsFactory() {
        val decoders = mutableListOf<String>()
        val result = play("alac16_44k_st.m4a", { NeupodRenderersFactory(context) }) { decoders += it }
        assertNull(result.error, "playback error")
        assertEquals(listOf(AlacDecoder.NAME), decoders)
    }

    /** A damaged ALAC file fails, as other unplayable files do. */
    @Test
    fun alac_damagedPacketsFail() {
        val bytes = testAssets.open("alac24_48k_st.m4a").use { it.readBytes() }
        // The mdat payload follows the 4 KB header (afinfo: audio data file offset 4096); scramble the packets.
        for (i in 4200 until bytes.size step 7) bytes[i] = (bytes[i].toInt() xor 0x5a).toByte()
        val file = File(context.cacheDir, "alac_damaged.m4a").apply { writeBytes(bytes) }
        val result = play(Uri.fromFile(file), alacOnly(float = true))
        val error = assertNotNull(result.error, "a damaged ALAC file must fail")
        Log.i(TAG, "damaged ALAC: ${error.errorCodeName}: ${error.cause}")
    }

    /**
     * FLAC 24/192 through Media3's default path (FlacExtractor and the platform's MediaCodec decoder). With float
     * output on, MediaCodecAudioRenderer asks the codec for float PCM, and the codec's float carries all 24 bits:
     * converted back, it is the source exactly.
     */
    @Test
    fun flac24_192_mediaCodecWithFloatOutput_isLossless() {
        val entry = manifest("flac24_192k_st.flac")
        val capture = Capture()
        val result = play(asset("flac24_192k_st.flac"), mediaCodecOnly(float = true, capture))
        assertNull(result.error, "playback error")
        val format = capture.format!!
        Log.i(TAG, "flac24_192k via MediaCodec, float output: ${format.sampleRate} Hz, encoding ${format.pcmEncoding}")
        assertEquals(192000, format.sampleRate)
        assertEquals(C.ENCODING_PCM_FLOAT, format.pcmEncoding)
        val pcm = toPacked(capture.bytes(), format.pcmEncoding, 24)
        assertEquals(entry.getInt("frames"), pcm.size / 6, "frames")
        assertEquals(entry.getString("pcm_md5"), md5(pcm))
    }

    /** Without float output the platform codec hands over 16-bit PCM: the 24-bit source is truncated. Recorded. */
    @Test
    fun flac24_192_mediaCodecWithoutFloatOutput_is16Bit() {
        val capture = Capture()
        val result = play(asset("flac24_192k_st.flac"), mediaCodecOnly(float = false, capture))
        assertNull(result.error, "playback error")
        val format = capture.format!!
        Log.i(TAG, "flac24_192k via MediaCodec, no float output: ${format.sampleRate} Hz, encoding ${format.pcmEncoding}")
        assertEquals(192000, format.sampleRate)
        assertEquals(C.ENCODING_PCM_16BIT, format.pcmEncoding)
    }

    private fun checkAlac(name: String) {
        val entry = manifest(name)
        val bits = entry.getInt("bits")
        val capture = Capture()
        val decoders = mutableListOf<String>()
        var input: Format? = null
        val result = play(asset(name), alacOnly(float = true, capture), { decoders += it }) { input = it }
        assertNull(result.error, "playback error")
        assertEquals(listOf(AlacDecoder.NAME), decoders)
        val format = capture.format!!
        assertEquals(entry.getInt("rate"), format.sampleRate)
        assertEquals(entry.getInt("channels"), format.channelCount)
        assertEquals(if (bits == 16) C.ENCODING_PCM_16BIT else C.ENCODING_PCM_24BIT, format.pcmEncoding)
        val pcm = capture.bytes()
        val frames = pcm.size / (bits / 8 * format.channelCount)
        assertEquals(entry.getInt("frames"), frames, "frames decoded")
        assertEquals(entry.getString("pcm_md5"), md5(pcm))
        // What plays is what the sink keeps after trimming the delay and padding it was configured with.
        val extracted = input!!
        Log.i(
            TAG,
            "$name: extractor delay ${extracted.encoderDelay} padding ${extracted.encoderPadding}; decoded $frames " +
                "frames; sink trims delay ${format.encoderDelay} padding ${format.encoderPadding}",
        )
        assertEquals(entry.getInt("frames"), frames - format.encoderDelay - format.encoderPadding, "frames played")
        // The fix ran: the extractor's iTunSMPB padding (whole packets) is not what the real sink trims.
        assertEquals(if (bits == 16) 956 else 576, extracted.encoderPadding, "extractor padding")
        assertEquals(0, format.encoderPadding, "sink padding")
    }

    // --- Playback harness -------------------------------------------------------------------------------------

    private class Result(val error: PlaybackException?)

    /** The PCM handed to the sink (the decoder's output, before the sink's own conversion), and its format. */
    private class Capture {
        @Volatile var format: Format? = null
        private val out = ByteArrayOutputStream()
        private var lastBuffer: ByteBuffer? = null
        private var lastTimeUs = Long.MIN_VALUE

        @Synchronized fun add(buffer: ByteBuffer, timeUs: Long) {
            // The renderer offers the same buffer again until the sink has taken all of it: copy it once.
            if (buffer === lastBuffer && timeUs == lastTimeUs) return
            lastBuffer = buffer
            lastTimeUs = timeUs
            val copy = ByteArray(buffer.remaining())
            buffer.duplicate().get(copy)
            out.write(copy)
        }

        @Synchronized fun bytes(): ByteArray = out.toByteArray()
    }

    private fun sink(float: Boolean, capture: Capture?): AudioSink {
        val real = DefaultAudioSink.Builder(context).setEnableFloatOutput(float).build()
        if (capture == null) return real
        return object : ForwardingAudioSink(real) {
            override fun configure(audioSinkConfig: AudioSink.AudioSinkConfig) {
                capture.format = audioSinkConfig.format
                super.configure(audioSinkConfig)
            }

            override fun handleBuffer(buffer: ByteBuffer, presentationTimeUs: Long, encodedAccessUnitCount: Int): Boolean {
                capture.add(buffer, presentationTimeUs)
                return super.handleBuffer(buffer, presentationTimeUs, encodedAccessUnitCount)
            }
        }
    }

    private fun alacOnly(float: Boolean, capture: Capture? = null): () -> RenderersFactory = {
        RenderersFactory { handler, _, audioListener, _, _ ->
            arrayOf<Renderer>(AlacAudioRenderer(handler, audioListener, sink(float, capture)))
        }
    }

    private fun mediaCodecOnly(float: Boolean, capture: Capture): () -> RenderersFactory = {
        RenderersFactory { handler, _, audioListener, _, _ ->
            arrayOf<Renderer>(
                MediaCodecAudioRenderer(context, MediaCodecSelector.DEFAULT, handler, audioListener, sink(float, capture)),
            )
        }
    }

    private fun play(name: String, factory: () -> RenderersFactory, onDecoder: (String) -> Unit = {}): Result =
        play(asset(name), factory, onDecoder)

    /** Plays [uri] to its end (or an error) on a player thread of its own. */
    private fun play(
        uri: Uri,
        factory: () -> RenderersFactory,
        onDecoder: (String) -> Unit = {},
        onInputFormat: (Format) -> Unit = {},
    ): Result {
        val thread = HandlerThread("AlacFlacDecodeTest").apply { start() }
        val handler = Handler(thread.looper)
        val done = CountDownLatch(1)
        var error: PlaybackException? = null
        var player: ExoPlayer? = null
        handler.post {
            val p = ExoPlayer.Builder(context, factory()).setLooper(thread.looper).build()
            player = p
            p.addAnalyticsListener(object : AnalyticsListener {
                override fun onAudioDecoderInitialized(
                    eventTime: AnalyticsListener.EventTime,
                    decoderName: String,
                    initializedTimestampMs: Long,
                    initializationDurationMs: Long,
                ) = onDecoder(decoderName)

                override fun onAudioInputFormatChanged(
                    eventTime: AnalyticsListener.EventTime,
                    format: Format,
                    decoderReuseEvaluation: DecoderReuseEvaluation?,
                ) = onInputFormat(format)
            })
            p.addListener(object : Player.Listener {
                override fun onPlaybackStateChanged(state: Int) {
                    if (state == Player.STATE_ENDED) done.countDown()
                }

                override fun onPlayerError(e: PlaybackException) {
                    error = e
                    done.countDown()
                }
            })
            p.setMediaItem(MediaItem.fromUri(uri))
            p.prepare()
            p.play()
        }
        val finished = done.await(30, TimeUnit.SECONDS)
        val release = CountDownLatch(1)
        handler.post {
            player?.release()
            release.countDown()
        }
        release.await(10, TimeUnit.SECONDS)
        thread.quitSafely()
        assertTrue(finished, "playback did not end within 30 s")
        return Result(error)
    }

    // --- Fixtures ---------------------------------------------------------------------------------------------

    /** Copies a fixture out of the test APK's assets, so the player opens a file:// URI as the app does. */
    private fun asset(name: String): Uri {
        val file = File(context.cacheDir, name)
        testAssets.open(name).use { input -> file.outputStream().use { input.copyTo(it) } }
        return Uri.fromFile(file)
    }

    private fun manifest(name: String): JSONObject {
        val json = JSONObject(testAssets.open("manifest.json").bufferedReader().use { it.readText() })
        val files = json.getJSONArray("files")
        for (i in 0 until files.length()) {
            val f = files.getJSONObject(i)
            if (f.getString("path") == name) return f
        }
        error("$name is not in manifest.json")
    }

    private companion object {
        const val TAG = "AlacFlacDecodeTest"

        fun md5(bytes: ByteArray): String =
            MessageDigest.getInstance("MD5").digest(bytes).joinToString("") { "%02x".format(it) }

        /** PCM in [encoding] as the manifest's convention: packed little-endian integers of [bits]. */
        fun toPacked(pcm: ByteArray, encoding: Int, bits: Int): ByteArray {
            require(bits == 24)
            val src = ByteBuffer.wrap(pcm).order(ByteOrder.LITTLE_ENDIAN)
            val out = ByteArrayOutputStream()
            fun put24(v: Int) {
                out.write(v and 0xff)
                out.write((v shr 8) and 0xff)
                out.write((v shr 16) and 0xff)
            }
            when (encoding) {
                C.ENCODING_PCM_FLOAT -> while (src.remaining() >= 4) {
                    put24((src.float * 8388608f).roundToInt().coerceIn(-8388608, 8388607))
                }
                C.ENCODING_PCM_32BIT -> while (src.remaining() >= 4) put24(src.int shr 8)
                C.ENCODING_PCM_24BIT -> return pcm
                else -> error("encoding $encoding cannot carry 24 bits")
            }
            return out.toByteArray()
        }
    }
}
