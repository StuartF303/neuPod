// SPDX-License-Identifier: MPL-2.0

package net.stuartfraser.neupod.neupod_audio

import androidx.annotation.OptIn
import androidx.media3.common.C
import androidx.media3.common.Timeline
import androidx.media3.common.util.UnstableApi
import androidx.media3.common.util.Util
import androidx.media3.exoplayer.audio.AudioSink
import androidx.media3.exoplayer.audio.ForwardingAudioSink
import androidx.media3.exoplayer.audio.TeeAudioProcessor
import java.io.BufferedOutputStream
import java.io.IOException
import java.io.OutputStream
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.nio.ByteOrder

/**
 * The debug-only PCM capture ([AudioHostApi.startPcmCapture], decision 0014): a WAV file of the
 * PCM the engine hands to the AudioTrack (decoded, after Media3's trimming of encoder delay and
 * padding, before the system mixer), and where each entry's audio starts in it.
 *
 * [NeupodRenderersFactory] puts [bufferSink] in the audio sink through a TeeAudioProcessor and
 * wraps the sink with [wrap], only in a debuggable app; in a release build nothing here is built
 * and the plugin refuses the calls.
 *
 * **Where the PCM is taken.** 16-bit PCM goes through the sink's audio processors, so the tee
 * sees it after the trimming. High-resolution PCM (24-bit, 32-bit, float: the sink has float
 * output on) goes to the AudioTrack with no processor at all, so the tee never sees it; it is
 * taken from the sink's input instead ([wrap]), which is then exactly what the AudioTrack gets.
 *
 * **Marks.** Found in the sink, not from the player's events (which come when the sound is heard,
 * long after the sink took it). Each stream's configuration names its period, and so its entry.
 * - Media3 tells the sink of a new stream (`setOutputStreamOffsetUs`) after the previous one's
 *   last buffer was handed over, then configures the sink for it. Through the processors, the
 *   sink first drains the previous stream and flushes them: the new stream starts at the tee's
 *   next flush. Taken from the input, it starts with the next buffer.
 * - A seek, a stop or a new queue flushes the sink: what follows starts at that frame.
 * Two marks at the same frame are one, the later naming the entry.
 *
 * The sink's calls run on the playback thread, the others on the main thread: all under [lock].
 */
@OptIn(UnstableApi::class)
object PcmRecorder {
    private val lock = Any()

    private enum class Boundary { NONE, AT_NEXT_BUFFER, AT_NEXT_FLUSH }

    private var path: String? = null
    private var out: OutputStream? = null

    /** Waiting for the sink's next flush (a seek the plugin made) before writing. */
    private var armed = false

    /** Writing. */
    private var running = false
    private var maxDurationMs = 0L

    /** The file's format: the first format written. */
    private var rate = 0
    private var channels = 0
    private var encoding = C.ENCODING_INVALID

    /** The tee's current input format (from its flushes). */
    private var teeRate = 0
    private var teeChannels = 0
    private var teeEncoding = C.ENCODING_INVALID

    /** The sink's current input format, and whether it bypasses the processors. */
    private var inputRate = 0
    private var inputChannels = 0
    private var inputEncoding = C.ENCODING_INVALID
    private var direct = false

    /** The entry of the stream the sink is configured for. */
    private var entry: String? = null

    private var frames = 0L
    private var boundary = Boundary.NONE
    private val marks = mutableListOf<Pair<Long, String?>>()

    /** The tee's sink: 16-bit PCM going to the AudioTrack. */
    val bufferSink = object : TeeAudioProcessor.AudioBufferSink {
        override fun flush(sampleRateHz: Int, channelCount: Int, encoding: Int) = synchronized(lock) {
            teeRate = sampleRateHz
            teeChannels = channelCount
            teeEncoding = encoding
            if (boundary == Boundary.AT_NEXT_FLUSH) {
                boundary = Boundary.NONE
                mark()
            }
        }

        override fun handleBuffer(buffer: ByteBuffer) = synchronized(lock) {
            if (!direct) write(buffer, teeRate, teeChannels, teeEncoding)
        }
    }

    /** The audio sink as the renderer sees it, telling the capture where streams start. */
    fun wrap(sink: AudioSink): AudioSink = object : ForwardingAudioSink(sink) {
        override fun setOutputStreamOffsetUs(outputStreamOffsetUs: Long) {
            synchronized(lock) { boundary = Boundary.AT_NEXT_BUFFER }
            super.setOutputStreamOffsetUs(outputStreamOffsetUs)
        }

        override fun configure(config: AudioSink.AudioSinkConfig) {
            synchronized(lock) {
                val format = config.format
                entry = entryOf(config) ?: entry
                // Configured at a mark with nothing after it yet (the first stream, a seek to
                // another entry): the mark is this entry's.
                if (running && marks.lastOrNull()?.first == frames) marks[marks.size - 1] = frames to entry
                inputRate = format.sampleRate
                inputChannels = format.channelCount
                inputEncoding = format.pcmEncoding
                // The sink's float output takes high-resolution PCM past every processor.
                val bypass = Util.isEncodingHighResolutionPcm(format.pcmEncoding)
                if (boundary == Boundary.AT_NEXT_BUFFER && !bypass && !direct) boundary = Boundary.AT_NEXT_FLUSH
                direct = bypass
            }
            super.configure(config)
        }

        override fun handleBuffer(buffer: ByteBuffer, presentationTimeUs: Long, encodedAccessUnitCount: Int): Boolean {
            val from = buffer.position()
            synchronized(lock) {
                if (boundary == Boundary.AT_NEXT_BUFFER) {
                    boundary = Boundary.NONE
                    mark()
                }
            }
            val handled = super.handleBuffer(buffer, presentationTimeUs, encodedAccessUnitCount)
            synchronized(lock) {
                if (direct && buffer.position() > from) {
                    val taken = buffer.duplicate()
                    taken.position(from)
                    taken.limit(buffer.position())
                    write(taken, inputRate, inputChannels, inputEncoding)
                }
            }
            return handled
        }

        override fun flush() {
            sinkFlushed()
            super.flush()
        }

        override fun reset() {
            sinkFlushed()
            super.reset()
        }
    }

    private fun entryOf(config: AudioSink.AudioSinkConfig): String? {
        val periodUid = config.mediaPeriodId?.periodUid ?: return null
        val timeline = config.timeline
        val period = timeline.getIndexOfPeriod(periodUid).takeIf { it != C.INDEX_UNSET } ?: return null
        val window = timeline.getPeriod(period, Timeline.Period()).windowIndex
        return timeline.getWindow(window, Timeline.Window()).mediaItem.mediaId
    }

    private fun sinkFlushed() = synchronized(lock) {
        if (armed) {
            armed = false
            running = true
        }
        boundary = Boundary.NONE
        mark()
    }

    /**
     * Starts a capture to [file] (replacing one running). With [afterFlush] it begins at the
     * sink's next flush: the caller seeks, so that audio the sink already holds is not captured.
     */
    fun start(file: String, maxMs: Long, afterFlush: Boolean) = synchronized(lock) {
        finish()
        val stream = BufferedOutputStream(java.io.FileOutputStream(file), 1 shl 16)
        stream.write(ByteArray(WAV_HEADER))
        out = stream
        path = file
        maxDurationMs = maxMs
        rate = 0
        channels = 0
        encoding = C.ENCODING_INVALID
        frames = 0
        boundary = Boundary.NONE
        marks.clear()
        armed = afterFlush
        running = !afterFlush
    }

    /** Ends the capture and describes the file; null if none was running. */
    fun stop(): PcmCapture? = synchronized(lock) {
        val file = path ?: return null
        finish()
        val bits = if (encoding == C.ENCODING_INVALID) 0 else Util.getByteDepth(encoding) * 8
        PcmCapture(
            path = file,
            sampleRate = rate.toLong(),
            channelCount = channels.toLong(),
            bitsPerSample = bits.toLong(),
            isFloat = encoding == C.ENCODING_PCM_FLOAT,
            frameCount = frames,
            marks = marks.mapNotNull { (frame, id) -> id?.let { PcmCaptureMark(itemId = it, frame = frame) } },
        )
    }

    /** Closes the file and writes its WAV header. Lock held. */
    private fun finish() {
        val stream = out ?: return
        val file = path ?: return
        out = null
        path = null
        armed = false
        running = false
        try {
            stream.close()
            RandomAccessFile(file, "rw").use { it.write(header()) }
        } catch (_: IOException) {
            // The test reads the file and fails on what is missing.
        }
    }

    /** The current entry's audio starts at the current frame. Lock held. */
    private fun mark() {
        if (!running) return
        if (marks.lastOrNull()?.first == frames) marks.removeAt(marks.size - 1)
        marks.add(frames to entry)
    }

    /** Appends PCM of the given format. Lock held. */
    private fun write(buffer: ByteBuffer, rateHz: Int, channelCount: Int, pcmEncoding: Int) {
        val stream = out ?: return
        if (!running || !buffer.hasRemaining() || pcmEncoding == C.ENCODING_INVALID || channelCount <= 0) return
        if (encoding == C.ENCODING_INVALID) {
            rate = rateHz
            channels = channelCount
            encoding = pcmEncoding
        } else if (rate != rateHz || channels != channelCount || encoding != pcmEncoding) {
            // The format changed (a mixed-rate queue): one WAV holds one format, so it ends here.
            running = false
            return
        }
        if (marks.isEmpty()) marks.add(frames to entry)
        val frameSize = Util.getPcmFrameSize(encoding, channels)
        val maxFrames = rate.toLong() * maxDurationMs / 1000
        val take = minOf(buffer.remaining() / frameSize.toLong(), maxFrames - frames).toInt()
        if (take <= 0) {
            running = false
            return
        }
        val bytes = ByteArray(take * frameSize)
        buffer.duplicate().get(bytes)
        try {
            stream.write(bytes)
            frames += take
        } catch (_: IOException) {
            running = false
        }
    }

    private fun header(): ByteArray {
        val bits = if (encoding == C.ENCODING_INVALID) 16 else Util.getByteDepth(encoding) * 8
        val ch = maxOf(channels, 1)
        val blockAlign = ch * bits / 8
        val dataBytes = frames * blockAlign
        return ByteBuffer.allocate(WAV_HEADER).order(ByteOrder.LITTLE_ENDIAN).apply {
            put("RIFF".toByteArray(Charsets.US_ASCII))
            putInt((36 + dataBytes).toInt())
            put("WAVE".toByteArray(Charsets.US_ASCII))
            put("fmt ".toByteArray(Charsets.US_ASCII))
            putInt(16)
            putShort((if (encoding == C.ENCODING_PCM_FLOAT) 3 else 1).toShort())
            putShort(ch.toShort())
            putInt(rate)
            putInt(rate * blockAlign)
            putShort(blockAlign.toShort())
            putShort(bits.toShort())
            put("data".toByteArray(Charsets.US_ASCII))
            putInt(dataBytes.toInt())
        }.array()
    }

    private const val WAV_HEADER = 44
}
