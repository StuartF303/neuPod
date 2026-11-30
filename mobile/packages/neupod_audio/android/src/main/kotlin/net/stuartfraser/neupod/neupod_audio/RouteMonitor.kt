// SPDX-License-Identifier: MPL-2.0

package net.stuartfraser.neupod.neupod_audio

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioManager
import android.media.MediaRouter
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import androidx.annotation.OptIn
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.analytics.AnalyticsListener
import androidx.media3.exoplayer.audio.AudioSink

/**
 * Where the sound goes ([EngineOutput]): the route, the device's name, and the rate and depth of
 * the AudioTrack (decision 0002; never a claim of bit-perfect output).
 *
 * - **Route.** API 33 and later: the device `AudioManager.getAudioDevicesForAttributes` gives for
 *   the media usage. API 29 to 32 have no public API for the media route, so it is inferred (a
 *   documented approximation): the most recently connected external output wins, as Android
 *   routes media to the newest device (wired or USB plugged in after Bluetooth takes over); a
 *   hearing aid comes before A2DP; outputs that were already there when the engine started go in
 *   the platform's usual order; with none, the speaker. Read again when a device comes or goes,
 *   when the system's output switcher changes the route (MediaRouter's live-audio callback), and
 *   when the audio track is set up.
 * - **Rate and depth.** The AudioTrack's, as Media3 sets it up (`onAudioTrackInitialized`): what
 *   the engine hands the platform. The system mixer may resample it (Android 10 to 13 always do).
 *   Asking the mixer for the track's format on a USB DAC (Android 14's preferred mixer
 *   attributes) is deferred to a trial on a real DAC (decision 0001, check 5): with float output a
 *   wrong pick could cut 24-bit to 16, and the preference outlives the app.
 */
@OptIn(UnstableApi::class)
class RouteMonitor(context: Context, private val exo: ExoPlayer, private val onChange: () -> Unit) {
    private val audioManager = context.getSystemService(AudioManager::class.java)
    private val mediaRouter = context.getSystemService(MediaRouter::class.java)
    private val handler = Handler(Looper.getMainLooper())
    private val media: AudioAttributes = AudioAttributes.Builder()
        .setUsage(AudioAttributes.USAGE_MEDIA)
        .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
        .build()

    /** The AudioTrack's format, once Media3 has set one up. */
    private var track: AudioSink.AudioTrackConfig? = null

    /** API 29 to 32: when each output device (by id) was connected, as far as the engine saw. */
    private val connectedAt = mutableMapOf<Int, Long>()

    var output = EngineOutput(route = EngineRoute.UNKNOWN)
        private set

    private val devices = object : AudioDeviceCallback() {
        override fun onAudioDevicesAdded(addedDevices: Array<out AudioDeviceInfo>) {
            // The first call lists what was already there: those keep no time.
            if (registered) {
                val now = SystemClock.elapsedRealtime()
                for (d in addedDevices) if (d.isSink) connectedAt[d.id] = now
            }
            refresh()
        }

        override fun onAudioDevicesRemoved(removedDevices: Array<out AudioDeviceInfo>) {
            for (d in removedDevices) connectedAt.remove(d.id)
            refresh()
        }
    }
    private var registered = false

    private val routes = object : MediaRouter.SimpleCallback() {
        override fun onRouteSelected(router: MediaRouter, type: Int, info: MediaRouter.RouteInfo) = refresh()

        override fun onRouteChanged(router: MediaRouter, info: MediaRouter.RouteInfo) = refresh()
    }

    private val analytics = object : AnalyticsListener {
        override fun onAudioTrackInitialized(eventTime: AnalyticsListener.EventTime, config: AudioSink.AudioTrackConfig) {
            track = config
            refresh()
        }
    }

    init {
        audioManager.registerAudioDeviceCallback(devices, handler)
        // The callback's first call (posted) lists the devices already connected.
        handler.post { registered = true }
        mediaRouter?.addCallback(MediaRouter.ROUTE_TYPE_LIVE_AUDIO, routes)
        exo.addAnalyticsListener(analytics)
        refresh()
    }

    fun release() {
        audioManager.unregisterAudioDeviceCallback(devices)
        mediaRouter?.removeCallback(routes)
        exo.removeAnalyticsListener(analytics)
    }

    /** Reads the route again and reports it if it changed. */
    fun refresh() {
        val device = mediaDevice()
        val config = track
        val next = EngineOutput(
            route = device?.let { routeOf(it.type) } ?: EngineRoute.UNKNOWN,
            name = device?.productName?.toString()?.takeIf { it.isNotBlank() },
            sampleRate = config?.sampleRate?.takeIf { it > 0 }?.toLong(),
            bitDepth = bitsOf(config?.encoding),
        )
        if (next != output) {
            output = next
            onChange()
        }
    }

    private fun mediaDevice(): AudioDeviceInfo? {
        if (Build.VERSION.SDK_INT >= 33) {
            return audioManager.getAudioDevicesForAttributes(media).firstOrNull()
        }
        val outputs = audioManager.getDevices(AudioManager.GET_DEVICES_OUTPUTS)
        return inferLegacy(outputs.map { LegacyOutput(it.type, connectedAt[it.id]) })
            ?.let { pick -> outputs.firstOrNull { it.type == pick.type && connectedAt[it.id] == pick.connectedAt } }
    }

    /** An output as the API 29 to 32 inference sees it. */
    data class LegacyOutput(val type: Int, val connectedAt: Long?)

    companion object {
        private val USB_TYPES = setOf(
            AudioDeviceInfo.TYPE_USB_DEVICE,
            AudioDeviceInfo.TYPE_USB_HEADSET,
            AudioDeviceInfo.TYPE_USB_ACCESSORY,
        )

        /** The outputs that take media from the speaker, in the platform's usual order. */
        private val LEGACY_PRIORITY = listOf(
            setOf(AudioDeviceInfo.TYPE_HEARING_AID),
            setOf(AudioDeviceInfo.TYPE_BLUETOOTH_A2DP, 26 /* TYPE_BLE_HEADSET */, 27 /* TYPE_BLE_SPEAKER */),
            USB_TYPES,
            setOf(AudioDeviceInfo.TYPE_WIRED_HEADSET, AudioDeviceInfo.TYPE_WIRED_HEADPHONES),
            setOf(AudioDeviceInfo.TYPE_LINE_ANALOG, AudioDeviceInfo.TYPE_LINE_DIGITAL, AudioDeviceInfo.TYPE_AUX_LINE),
            setOf(AudioDeviceInfo.TYPE_HDMI, AudioDeviceInfo.TYPE_HDMI_ARC),
            setOf(AudioDeviceInfo.TYPE_DOCK),
        )

        private fun rank(type: Int): Int = LEGACY_PRIORITY.indexOfFirst { type in it }

        /**
         * API 29 to 32: the output media most likely goes to. The most recently connected
         * external output wins; a hearing aid beats A2DP whatever the order; outputs with no
         * connection time (there before the engine started) go by [LEGACY_PRIORITY], after any
         * connected since; with none, the built-in speaker.
         */
        fun inferLegacy(outputs: List<LegacyOutput>): LegacyOutput? {
            val external = outputs.filter { rank(it.type) >= 0 }
            if (external.isEmpty()) return outputs.firstOrNull { it.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER }
            val hearingAid = external.firstOrNull { it.type == AudioDeviceInfo.TYPE_HEARING_AID }
            val newest = external.filter { it.connectedAt != null }.maxByOrNull { it.connectedAt!! }
            val pick = newest ?: external.minByOrNull { rank(it.type) }!!
            val a2dp = rank(pick.type) == rank(AudioDeviceInfo.TYPE_BLUETOOTH_A2DP)
            return if (hearingAid != null && a2dp) hearingAid else pick
        }

        /** An `AudioDeviceInfo.TYPE_*` as an [EngineRoute] (decision 0014's list). */
        fun routeOf(type: Int): EngineRoute = when (type) {
            AudioDeviceInfo.TYPE_BUILTIN_SPEAKER,
            AudioDeviceInfo.TYPE_BUILTIN_EARPIECE,
            AudioDeviceInfo.TYPE_BUILTIN_SPEAKER_SAFE,
            -> EngineRoute.SPEAKER
            AudioDeviceInfo.TYPE_WIRED_HEADSET,
            AudioDeviceInfo.TYPE_WIRED_HEADPHONES,
            -> EngineRoute.WIRED_HEADPHONES
            AudioDeviceInfo.TYPE_LINE_ANALOG,
            AudioDeviceInfo.TYPE_LINE_DIGITAL,
            AudioDeviceInfo.TYPE_AUX_LINE,
            AudioDeviceInfo.TYPE_DOCK,
            31, // TYPE_DOCK_ANALOG (API 34)
            -> EngineRoute.LINE_OUT
            AudioDeviceInfo.TYPE_USB_DEVICE,
            AudioDeviceInfo.TYPE_USB_ACCESSORY,
            AudioDeviceInfo.TYPE_USB_HEADSET,
            -> EngineRoute.USB
            AudioDeviceInfo.TYPE_HDMI,
            AudioDeviceInfo.TYPE_HDMI_ARC,
            29, // TYPE_HDMI_EARC (API 31)
            -> EngineRoute.HDMI
            AudioDeviceInfo.TYPE_BLUETOOTH_A2DP,
            AudioDeviceInfo.TYPE_BLUETOOTH_SCO,
            26, // TYPE_BLE_HEADSET (API 31)
            27, // TYPE_BLE_SPEAKER (API 31)
            30, // TYPE_BLE_BROADCAST (API 33)
            -> EngineRoute.BLUETOOTH
            AudioDeviceInfo.TYPE_IP,
            AudioDeviceInfo.TYPE_REMOTE_SUBMIX,
            -> EngineRoute.WIRELESS
            AudioDeviceInfo.TYPE_BUS -> EngineRoute.CAR
            AudioDeviceInfo.TYPE_HEARING_AID -> EngineRoute.HEARING_AID
            AudioDeviceInfo.TYPE_UNKNOWN -> EngineRoute.UNKNOWN
            else -> EngineRoute.OTHER
        }

        /** The bits per sample of an `AudioFormat.ENCODING_PCM_*`, null for anything else. */
        fun bitsOf(encoding: Int?): Long? = when (encoding) {
            AudioFormat.ENCODING_PCM_8BIT -> 8
            AudioFormat.ENCODING_PCM_16BIT -> 16
            AudioFormat.ENCODING_PCM_24BIT_PACKED -> 24
            AudioFormat.ENCODING_PCM_32BIT, AudioFormat.ENCODING_PCM_FLOAT -> 32
            else -> null
        }
    }
}
