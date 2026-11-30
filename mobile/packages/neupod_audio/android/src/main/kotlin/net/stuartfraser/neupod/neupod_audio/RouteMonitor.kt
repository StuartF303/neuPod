// SPDX-License-Identifier: MPL-2.0

package net.stuartfraser.neupod.neupod_audio

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioMixerAttributes
import android.os.Build
import android.os.Handler
import android.os.Looper
import androidx.annotation.OptIn
import androidx.annotation.RequiresApi
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.analytics.AnalyticsListener
import androidx.media3.exoplayer.audio.AudioSink

/**
 * Where the sound goes ([EngineOutput]): the route, the device's name, and the rate and depth
 * the platform reports (decision 0002; never a claim of bit-perfect output).
 *
 * - **Route.** API 33 and later: the device `AudioManager.getAudioDevicesForAttributes` gives for
 *   the media usage. API 29 to 32 have no public API for the media route, so it is inferred from
 *   the connected outputs, in the order Android routes media (a documented approximation: a
 *   Bluetooth headset that is connected but not in use still shows). Refreshed when a device comes
 *   or goes and when the audio track is set up.
 * - **Rate and depth.** The AudioTrack's, as Media3 sets it up (`onAudioTrackInitialized`). On
 *   Android 14 and later with a USB device, the engine asks the mixer to run at the track's
 *   format (`setPreferredMixerAttributes`, bit-perfect where the device offers it) and reports
 *   what the mixer was given. Elsewhere the system mixer may resample: Android 10 to 13 always do.
 */
@OptIn(UnstableApi::class)
class RouteMonitor(context: Context, private val exo: ExoPlayer, private val onChange: () -> Unit) {
    private val audioManager = context.getSystemService(AudioManager::class.java)
    private val handler = Handler(Looper.getMainLooper())
    private val media: AudioAttributes = AudioAttributes.Builder()
        .setUsage(AudioAttributes.USAGE_MEDIA)
        .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
        .build()

    /** The AudioTrack's format, once Media3 has set one up. */
    private var track: AudioSink.AudioTrackConfig? = null

    /** The USB device a preferred mixer format was set for (API 34+), to clear it later. */
    private var mixerDevice: AudioDeviceInfo? = null

    /** The mixer's format the platform reports for [mixerDevice]. */
    private var mixerFormat: AudioFormat? = null

    var output = EngineOutput(route = EngineRoute.UNKNOWN)
        private set

    private val devices = object : AudioDeviceCallback() {
        override fun onAudioDevicesAdded(addedDevices: Array<out AudioDeviceInfo>) = refresh()

        override fun onAudioDevicesRemoved(removedDevices: Array<out AudioDeviceInfo>) = refresh()
    }

    private val analytics = object : AnalyticsListener {
        override fun onAudioTrackInitialized(eventTime: AnalyticsListener.EventTime, config: AudioSink.AudioTrackConfig) {
            track = config
            refresh()
        }
    }

    init {
        audioManager.registerAudioDeviceCallback(devices, handler)
        exo.addAnalyticsListener(analytics)
        refresh()
    }

    fun release() {
        audioManager.unregisterAudioDeviceCallback(devices)
        exo.removeAnalyticsListener(analytics)
        clearMixer()
    }

    /** Reads the route again and reports it if it changed. */
    fun refresh() {
        val device = mediaDevice()
        if (Build.VERSION.SDK_INT >= 34) applyMixer(device)
        val config = track
        val mixer = mixerFormat
        val next = EngineOutput(
            route = device?.let { routeOf(it.type) } ?: EngineRoute.UNKNOWN,
            name = device?.productName?.toString()?.takeIf { it.isNotBlank() },
            sampleRate = (mixer?.sampleRate ?: config?.sampleRate)?.takeIf { it > 0 }?.toLong(),
            bitDepth = bitsOf(mixer?.encoding ?: config?.encoding),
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
        // API 29 to 32: the output media would take, inferred from what is connected.
        val outputs = audioManager.getDevices(AudioManager.GET_DEVICES_OUTPUTS)
        for (types in LEGACY_PRIORITY) {
            outputs.firstOrNull { it.type in types }?.let { return it }
        }
        return outputs.firstOrNull { it.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER }
    }

    /**
     * Android 14+: on a USB device, ask the mixer for the track's own rate and encoding
     * (bit-perfect if offered, else the same format, else the same rate), so the file's rate
     * reaches the DAC. Cleared when the route leaves the device.
     */
    @RequiresApi(34)
    private fun applyMixer(device: AudioDeviceInfo?) {
        val config = track
        val usb = device?.takeIf { it.type in USB_TYPES }
        if (usb == null || config == null) {
            clearMixer()
            return
        }
        try {
            val supported = audioManager.getSupportedMixerAttributes(usb)
            fun matches(m: AudioMixerAttributes) = m.format.sampleRate == config.sampleRate
            val choice = supported.firstOrNull {
                matches(it) && it.format.encoding == config.encoding &&
                    it.mixerBehavior == AudioMixerAttributes.MIXER_BEHAVIOR_BIT_PERFECT
            } ?: supported.firstOrNull { matches(it) && it.format.encoding == config.encoding }
                ?: supported.firstOrNull(::matches)
            val current = audioManager.getPreferredMixerAttributes(media, usb)
            if (choice != null && choice != current) {
                audioManager.setPreferredMixerAttributes(media, usb, choice)
            }
            mixerDevice = usb
            mixerFormat = audioManager.getPreferredMixerAttributes(media, usb)?.format
        } catch (e: RuntimeException) {
            // A device that refuses (or a vendor HAL without support): the track's format is reported.
            mixerFormat = null
        }
    }

    private fun clearMixer() {
        val device = mixerDevice ?: return
        mixerDevice = null
        mixerFormat = null
        if (Build.VERSION.SDK_INT >= 34) {
            try {
                audioManager.clearPreferredMixerAttributes(media, device)
            } catch (_: RuntimeException) {
                // The device is gone: nothing to clear.
            }
        }
    }

    companion object {
        private val USB_TYPES = setOf(
            AudioDeviceInfo.TYPE_USB_DEVICE,
            AudioDeviceInfo.TYPE_USB_HEADSET,
            AudioDeviceInfo.TYPE_USB_ACCESSORY,
        )

        /** API 29 to 32: the order the platform's media routing prefers outputs in. */
        private val LEGACY_PRIORITY = listOf(
            setOf(AudioDeviceInfo.TYPE_BLUETOOTH_A2DP, 26 /* TYPE_BLE_HEADSET */, 27 /* TYPE_BLE_SPEAKER */),
            setOf(AudioDeviceInfo.TYPE_HEARING_AID),
            USB_TYPES,
            setOf(AudioDeviceInfo.TYPE_WIRED_HEADSET, AudioDeviceInfo.TYPE_WIRED_HEADPHONES),
            setOf(AudioDeviceInfo.TYPE_LINE_ANALOG, AudioDeviceInfo.TYPE_LINE_DIGITAL, AudioDeviceInfo.TYPE_AUX_LINE),
            setOf(AudioDeviceInfo.TYPE_HDMI, AudioDeviceInfo.TYPE_HDMI_ARC),
            setOf(AudioDeviceInfo.TYPE_DOCK),
        )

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
