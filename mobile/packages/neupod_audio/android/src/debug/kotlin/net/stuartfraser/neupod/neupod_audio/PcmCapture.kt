// SPDX-License-Identifier: MPL-2.0

package net.stuartfraser.neupod.neupod_audio

import androidx.annotation.OptIn
import androidx.media3.common.C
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
 * decoded PCM the engine hands to the audio sink (after Media3's trimming of encoder delay and
 * padding, before the system mixer), and where each entry's audio starts in it.
 *
 * [DebugTools] (this debug source set only) puts [bufferSink] in the audio sink through a
 * TeeAudioProcessor and wraps the sink with [wrap]. A release build has none of this.
 *
 * **Where the PCM is taken.** 16-bit PCM goes through the sink's audio processors, so the tee
 * sees it after the trimming, as the AudioTrack gets it. High-resolution PCM (24-bit, 32-bit,
 * float: the sink has float output on) goes through Media3's own trimming and then straight to
 * the float conversion, past the processors added to the sink, so the tee never sees it; it is
 * taken from the sink's input instead ([wrap]): the decoder's output, before the sink turns
 * integer PCM into float for the AudioTrack (no processor of ours can see after that). 24-bit
 * integers are exact in float, so for them the two are the same samples; 32-bit integer PCM
 * loses its low bits in that conversion, which this capture does not show (a known limit,
 * README "Phase 4 contract"). Taken there, the PCM still holds the codec delay and padding the
 * stream's Format declares, which the sink's TrimmingAudioProcessor drops; the capture drops the
 * same frames by the same rules ([DirectTrim]), so that a lossy decoder that hands over float
 * (as the platform decoders do on CI's x86_64 emulator) is captured as the AudioTrack gets it.
 *
 * **Marks.** Where a stream starts is found in the sink, not from the player's events (which come
 * when the sound is heard, long after the sink took it):
 * - Media3's audio renderers configure the sink for each stream as its first output comes (the
 *   MediaCodec renderer and the decoder renderers alike; the stream offset call is not a guide,
 *   since a decoder renderer that reads ahead makes it early). Through the processors, the sink
 *   then drains the previous stream and flushes them: the new stream starts at the tee's next
 *   flush. Taken from the input, it starts with the next buffer.
 * - A seek, a stop or a new queue flushes the sink: what follows starts at that frame.
 * Starts with no frame between them are one. Which entry each start is comes from the player, in
 * the same order ([entryStarted]: every media item transition, and a seek within an entry): the
 * n-th start in the sink is the n-th entry. (The sink's configuration names a period too, but a
 * decoder renderer that reads ahead, as the ALAC one does, can name the next one.)
 *
 * **What is heard, at a queue edit's re-seek.** The capture is taken as the sink takes the PCM,
 * ahead of the AudioTrack by what it buffers. A flush drops what the AudioTrack has not played yet,
 * and Media3 then goes on from its own playback position (the renderer clock it last read from
 * the sink). So at an edit's re-seek (below) the capture is cut back to that position: the
 * renderer time of the first buffer after the flush, placed in the file by the renderer times of
 * the frames written ([anchors]: each write's first frame, from the input buffers' times in the
 * order the tee gives them out). Starts after that point (a next entry the sink had taken but
 * nobody heard) go too. (The sink's own reported position at the flush is no guide: on a CI
 * emulator it still gave the stream's start 0.1 s in.) What Media3 does between its clock's last
 * reading and the flush, a few milliseconds, the capture cannot see.
 * Without this, a flush mid-entry would show the unplayed stretch twice.
 *
 * **A queue edit's re-seek.** When an edit changes the entry after the current one once the
 * renderer has begun reading it, Media3 seeks to the current position by itself (no seek event,
 * so no [entryStarted]): the sink is flushed and the current entry starts again from where it was
 * heard. [queueEdited] tells the capture the entry playing at each edit; a flush that follows
 * within [EDIT_FLUSH_MS], with no entry started meanwhile, is that entry's.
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

    private val trim = DirectTrim()

    private var frames = 0L
    private var boundary = Boundary.NONE
    private val starts = mutableListOf<Long>()
    private val entries = mutableListOf<String>()

    /**
     * The sink's input not written to the capture yet, oldest first: each part's renderer time
     * (µs) and frames. The tee gives the frames out in the same order.
     */
    private val inputTimes = ArrayDeque<LongArray>()

    /** The renderer time and start position of the input buffer last seen (it may come in parts). */
    private var lastInputPts = C.TIME_UNSET
    private var lastInputFrom = 0

    /** Where renderer times fall in the file: (capture frame, renderer time µs), oldest first. */
    private val anchors = ArrayDeque<LongArray>()

    /** How far the capture was cut back at each edit's re-seek, in frames ([PcmCapture.cutBacks]). */
    private val cutBacks = mutableListOf<Long>()

    /** Media3's position at the last queue edit, in the entry playing (ms). */
    private var editedPositionMs = 0L
    private var reseekPositionMs = 0L

    /**
     * Where each edit's re-seek went on in the entry minus Media3's position at the edit, in ms
     * ([PcmCapture.reseekLeads]): a re-seek goes on from where it is, never back (a restart of the
     * entry would be about minus its position).
     */
    private val reseekLeads = mutableListOf<Long>()

    /** The entry of a queue edit's re-seek whose first buffer is still to come. */
    private var reseekEntry: String? = null

    /** The renderer time of the frames the direct path is about to write. */
    private var directPts = C.TIME_UNSET

    /** The channel of the file under [out], to cut it back at a flush. */
    private var file: java.nio.channels.FileChannel? = null

    /** The entry playing at the last queue edit, and when ([queueEdited]). */
    private var editedEntry: String? = null
    private var editedAt = 0L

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
        override fun configure(config: AudioSink.AudioSinkConfig) {
            synchronized(lock) {
                val format = config.format
                inputRate = format.sampleRate
                inputChannels = format.channelCount
                inputEncoding = format.pcmEncoding
                // The sink's float output takes high-resolution PCM past every processor.
                direct = Util.isEncodingHighResolutionPcm(format.pcmEncoding)
                trim.configure(
                    if (direct) format.encoderDelay else 0,
                    if (direct) format.encoderPadding else 0,
                    Util.getPcmFrameSize(format.pcmEncoding, format.channelCount),
                )
                // A stream starts: through the processors once the sink has drained the previous
                // one and flushed them, from the input with the next buffer.
                boundary = if (direct) Boundary.AT_NEXT_BUFFER else Boundary.AT_NEXT_FLUSH
            }
            super.configure(config)
        }

        override fun handleBuffer(buffer: ByteBuffer, presentationTimeUs: Long, encodedAccessUnitCount: Int): Boolean {
            val from = buffer.position()
            synchronized(lock) {
                reseekEntry?.let { entry ->
                    reseekEntry = null
                    // One lead and one cut back per re-seek, always: a position
                    // not worked out is Long.MIN_VALUE, which the test fails.
                    reseekLeads.add(
                        positionInEntryUs(presentationTimeUs)?.let { it / 1000 - reseekPositionMs }
                            ?: Long.MIN_VALUE,
                    )
                    cutBacks.add(cutBackTo(presentationTimeUs))
                    val before = starts.size
                    mark()
                    if (starts.size > before) entries.add(entry)
                }
                if (boundary == Boundary.AT_NEXT_BUFFER) {
                    boundary = Boundary.NONE
                    mark()
                }
            }
            val handled = super.handleBuffer(buffer, presentationTimeUs, encodedAccessUnitCount)
            synchronized(lock) {
                val frameSize = Util.getPcmFrameSize(inputEncoding, inputChannels)
                if (buffer.position() > from && frameSize > 0 && inputRate > 0) {
                    // The renderer time of the part taken: a buffer taken in parts keeps its time.
                    if (presentationTimeUs != lastInputPts) {
                        lastInputPts = presentationTimeUs
                        lastInputFrom = from
                    }
                    val partPts = presentationTimeUs +
                        (from - lastInputFrom).toLong() / frameSize * 1_000_000 / inputRate
                    if (direct) {
                        directPts = partPts
                    } else {
                        inputTimes.addLast(longArrayOf(partPts, ((buffer.position() - from) / frameSize).toLong()))
                    }
                }
                if (direct && buffer.position() > from) {
                    // What the sink took, read in place (no copy and no duplicate on every buffer,
                    // capture or not: the trim must follow the stream either way), then the
                    // buffer's position and limit as the sink left them.
                    val end = buffer.position()
                    val limit = buffer.limit()
                    buffer.limit(end)
                    buffer.position(from)
                    try {
                        trim.take(buffer)?.let { write(it, inputRate, inputChannels, inputEncoding) }
                    } finally {
                        buffer.limit(limit)
                        buffer.position(end)
                    }
                }
            }
            return handled
        }

        override fun flush() {
            synchronized(lock) {
                // A queue edit's re-seek: cut back where Media3 goes on, at its first buffer.
                if (editReseek()) {
                    reseekEntry = editedEntry
                    reseekPositionMs = editedPositionMs
                    editedEntry = null
                }
            }
            sinkFlushed()
            super.flush()
        }

        override fun reset() {
            sinkFlushed()
            super.reset()
        }
    }

    private fun sinkFlushed() = synchronized(lock) {
        trim.flushed()
        // What the processors held is dropped with the flush.
        inputTimes.clear()
        lastInputPts = C.TIME_UNSET
        if (armed) {
            armed = false
            running = true
        }
        boundary = Boundary.NONE
        // A queue edit's re-seek is marked at its first buffer, once cut back ([reseekEntry]).
        if (reseekEntry == null) mark()
    }

    /**
     * A flush now is a queue edit's re-seek ([queueEdited], within [EDIT_FLUSH_MS]). Only those are
     * cut back: a seek's capture is started after its flush, and at the end of the queue (a stop,
     * a clear) the sink has played what it took, while its reported position may trail it.
     * Lock held.
     */
    private fun editReseek(): Boolean =
        editedEntry != null && android.os.SystemClock.elapsedRealtime() - editedAt < EDIT_FLUSH_MS

    /**
     * Renderer time [pts] as a position in the entry it falls in (µs): from the renderer time of that
     * entry's first frame written, found through [anchors]; null when not known. Lock held.
     */
    private fun positionInEntryUs(pts: Long): Long? {
        if (rate == 0) return null
        val at = anchors.lastOrNull { it[1] <= pts } ?: return null
        val frame = at[0] + (pts - at[1]) * rate / 1_000_000
        val entryStart = starts.lastOrNull { it <= frame } ?: return null
        val first = anchors.firstOrNull { it[0] >= entryStart } ?: return null
        val startPts = first[1] - (first[0] - entryStart) * 1_000_000 / rate
        return pts - startPts
    }

    /**
     * Cuts the capture back to renderer time [heardUs] (what the AudioTrack played), dropping the
     * starts after it, and returns the frames cut (0 when nothing was). Lock held.
     */
    private fun cutBackTo(heardUs: Long): Long {
        // [heardUs]: Media3's position, where it goes on after the flush.
        if (!running || rate == 0) return 0
        val anchor = anchors.lastOrNull { it[1] <= heardUs } ?: return 0
        val heardFrame = anchor[0] + ((heardUs - anchor[1]) * rate + 500_000) / 1_000_000
        if (heardFrame < anchor[0] || heardFrame >= frames) return 0
        val frameSize = Util.getPcmFrameSize(encoding, channels)
        try {
            out?.flush()
            file?.let {
                it.truncate(WAV_HEADER + heardFrame * frameSize)
                it.position(WAV_HEADER + heardFrame * frameSize)
            } ?: return 0
        } catch (_: IOException) {
            running = false
            return 0
        }
        val cut = frames - heardFrame
        frames = heardFrame
        while (anchors.isNotEmpty() && anchors.last()[0] >= heardFrame) anchors.removeLast()
        while (starts.isNotEmpty() && starts.last() > heardFrame) starts.removeAt(starts.size - 1)
        return cut
    }

    /**
     * Starts a capture to [file] (replacing one running). With [afterFlush] it begins at the
     * sink's next flush: the caller seeks, so that audio the sink already holds is not captured.
     */
    fun start(file: String, maxMs: Long, afterFlush: Boolean) = synchronized(lock) {
        finish()
        val fileOut = java.io.FileOutputStream(file)
        val stream = BufferedOutputStream(fileOut, 1 shl 16)
        stream.write(ByteArray(WAV_HEADER))
        out = stream
        this.file = fileOut.channel
        path = file
        maxDurationMs = maxMs
        rate = 0
        channels = 0
        encoding = C.ENCODING_INVALID
        frames = 0
        boundary = Boundary.NONE
        starts.clear()
        entries.clear()
        cutBacks.clear()
        reseekLeads.clear()
        inputTimes.clear()
        anchors.clear()
        lastInputPts = C.TIME_UNSET
        directPts = C.TIME_UNSET
        editedEntry = null
        reseekEntry = null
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
            marks = starts.zip(entries) { frame, id -> PcmCaptureMark(itemId = id, frame = frame) },
            // The capture is taken before the AudioTrack, so an output underrun (the AudioTrack
            // starved) never takes frames out of it: there is no dropout to report here.
            dropouts = emptyList(),
            cutBacks = cutBacks.toList(),
            reseekLeads = reseekLeads.toList(),
        )
    }

    /** Closes the file and writes its WAV header. Lock held. */
    private fun finish() {
        val stream = out ?: return
        val file = path ?: return
        out = null
        path = null
        this.file = null
        armed = false
        running = false
        try {
            stream.close()
            RandomAccessFile(file, "rw").use { it.write(header()) }
        } catch (_: IOException) {
            // The test reads the file and fails on what is missing.
        }
    }

    /** An entry started (main thread): the next start found in the sink is its. */
    fun entryStarted(id: String) = synchronized(lock) {
        editedEntry = null
        if (out != null) entries.add(id)
    }

    /**
     * A queue edit was made while entry [id] played, at Media3's position [positionMs] in it (main
     * thread; see the class comment).
     */
    fun queueEdited(id: String?, positionMs: Long) = synchronized(lock) {
        if (out == null || id == null) return@synchronized
        editedEntry = id
        editedAt = android.os.SystemClock.elapsedRealtime()
        editedPositionMs = positionMs
    }

    /** A stream starts at the current frame. Lock held. */
    private fun mark() {
        if (running && starts.lastOrNull() != frames) starts.add(frames)
    }

    /**
     * How soon after a queue edit a flush is taken for its re-seek: Media3 makes it as it takes the
     * playlist change in, within milliseconds. A later flush is something else (at an entry's end, the
     * next entry's start, paired by its own transition).
     */
    private const val EDIT_FLUSH_MS = 300L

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
        if (starts.isEmpty()) mark()
        val frameSize = Util.getPcmFrameSize(encoding, channels)
        val maxFrames = rate.toLong() * maxDurationMs / 1000
        val take = minOf(buffer.remaining() / frameSize.toLong(), maxFrames - frames).toInt()
        if (take <= 0) {
            running = false
            return
        }
        val bytes = ByteArray(take * frameSize)
        buffer.duplicate().get(bytes)
        noteTimes(take)
        try {
            stream.write(bytes)
            frames += take
        } catch (_: IOException) {
            running = false
        }
    }

    /** Notes the renderer time of the [count] frames about to be written at [frames]. Lock held. */
    private fun noteTimes(count: Int) {
        val pts = if (direct) {
            directPts
        } else {
            val front = inputTimes.firstOrNull() ?: return
            front[0]
        }
        if (pts != C.TIME_UNSET) {
            anchors.addLast(longArrayOf(frames, pts))
            if (anchors.size > MAX_ANCHORS) anchors.removeFirst()
        }
        if (direct) return
        var left = count.toLong()
        while (left > 0) {
            val front = inputTimes.firstOrNull() ?: return
            if (front[1] <= left) {
                left -= front[1]
                inputTimes.removeFirst()
            } else {
                front[0] += left * 1_000_000 / rate
                front[1] -= left
                left = 0
            }
        }
    }

    private const val MAX_ANCHORS = 512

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

/**
 * Media3's TrimmingAudioProcessor's rules (media3-exoplayer 1.11.1), for the PCM the capture takes
 * from the sink's input: a stream's [configure] drops what the previous stream still holds back
 * (its end padding, trimmed at a gapless join) and sets the new trim; the stream's first `delay`
 * frames are dropped; its last `padding` frames are always held back. A flush (a seek) drops what
 * is held, and starts the start trim again only if it is the first since a [configure]. Frames
 * still held when the capture stops are not written (Media3 plays them only after the last entry
 * of the queue).
 *
 * The rules, and the held-back end buffer that carries them out, follow Media3's
 * `androidx.media3.exoplayer.audio.TrimmingAudioProcessor` (Copyright The Android Open Source
 * Project, Apache License 2.0); this is a reimplementation for the capture, not a copy of its code.
 */
internal class DirectTrim {
    private var startBytes = 0
    private var pendingStart = 0
    private var holdBytes = 0
    private var held = ByteArray(0)
    private var heldSize = 0
    private var configured = false

    fun configure(delayFrames: Int, paddingFrames: Int, frameSize: Int) {
        heldSize = 0
        startBytes = delayFrames * frameSize
        pendingStart = startBytes
        holdBytes = paddingFrames * frameSize
        if (held.size < holdBytes) held = ByteArray(holdBytes)
        configured = true
    }

    fun flushed() {
        heldSize = 0
        if (configured) pendingStart = startBytes
    }

    /** What of [input] reaches the AudioTrack now, or null for nothing. */
    fun take(input: ByteBuffer): ByteBuffer? {
        configured = false
        val skip = minOf(pendingStart, input.remaining())
        pendingStart -= skip
        input.position(input.position() + skip)
        if (holdBytes == 0) return if (input.hasRemaining()) input else null
        // Out goes what no longer fits in the held-back tail: the oldest held bytes first.
        val outSize = maxOf(0, heldSize + input.remaining() - holdBytes)
        val out = if (outSize > 0) ByteBuffer.allocate(outSize).order(input.order()) else null
        if (out != null) {
            val fromHeld = minOf(outSize, heldSize)
            out.put(held, 0, fromHeld)
            System.arraycopy(held, fromHeld, held, 0, heldSize - fromHeld)
            heldSize -= fromHeld
            val limit = input.limit()
            input.limit(input.position() + (outSize - fromHeld))
            out.put(input)
            input.limit(limit)
            out.flip()
        }
        val rest = input.remaining()
        input.get(held, heldSize, rest)
        heldSize += rest
        return out
    }
}
