// SPDX-License-Identifier: MPL-2.0

package net.stuartfraser.neupod.neupod_audio

import android.media.AudioDeviceInfo
import kotlin.test.Test
import kotlin.test.assertEquals
import net.stuartfraser.neupod.neupod_audio.RouteMonitor.LegacyOutput as Out

class RouteMonitorTest {
    private val speaker = Out(AudioDeviceInfo.TYPE_BUILTIN_SPEAKER, null)

    private fun infer(vararg outputs: Out) = RouteMonitor.inferLegacy(listOf(speaker, *outputs))?.type

    @Test
    fun `nothing connected is the speaker`() {
        assertEquals(AudioDeviceInfo.TYPE_BUILTIN_SPEAKER, infer())
    }

    @Test
    fun `wired plugged in after Bluetooth wins`() {
        val bt = Out(AudioDeviceInfo.TYPE_BLUETOOTH_A2DP, 100)
        val wired = Out(AudioDeviceInfo.TYPE_WIRED_HEADPHONES, 200)
        assertEquals(AudioDeviceInfo.TYPE_WIRED_HEADPHONES, infer(bt, wired))
        assertEquals(AudioDeviceInfo.TYPE_BLUETOOTH_A2DP, infer(Out(AudioDeviceInfo.TYPE_BLUETOOTH_A2DP, 300), wired))
    }

    @Test
    fun `USB plugged in after Bluetooth wins`() {
        val bt = Out(AudioDeviceInfo.TYPE_BLUETOOTH_A2DP, 100)
        val usb = Out(AudioDeviceInfo.TYPE_USB_DEVICE, 200)
        assertEquals(AudioDeviceInfo.TYPE_USB_DEVICE, infer(bt, usb))
    }

    @Test
    fun `a hearing aid comes before A2DP`() {
        val aid = Out(AudioDeviceInfo.TYPE_HEARING_AID, 100)
        val bt = Out(AudioDeviceInfo.TYPE_BLUETOOTH_A2DP, 200)
        assertEquals(AudioDeviceInfo.TYPE_HEARING_AID, infer(aid, bt))
    }

    @Test
    fun `outputs there before the engine go by the usual order, after any connected since`() {
        val bt = Out(AudioDeviceInfo.TYPE_BLUETOOTH_A2DP, null)
        val wired = Out(AudioDeviceInfo.TYPE_WIRED_HEADSET, null)
        assertEquals(AudioDeviceInfo.TYPE_BLUETOOTH_A2DP, infer(wired, bt))
        val usb = Out(AudioDeviceInfo.TYPE_USB_HEADSET, 50)
        assertEquals(AudioDeviceInfo.TYPE_USB_HEADSET, infer(wired, bt, usb))
    }

    @Test
    fun `routes map to the contract's list`() {
        assertEquals(EngineRoute.SPEAKER, RouteMonitor.routeOf(AudioDeviceInfo.TYPE_BUILTIN_SPEAKER))
        assertEquals(EngineRoute.BLUETOOTH, RouteMonitor.routeOf(AudioDeviceInfo.TYPE_BLUETOOTH_A2DP))
        assertEquals(EngineRoute.USB, RouteMonitor.routeOf(AudioDeviceInfo.TYPE_USB_HEADSET))
        assertEquals(EngineRoute.HEARING_AID, RouteMonitor.routeOf(AudioDeviceInfo.TYPE_HEARING_AID))
        assertEquals(EngineRoute.OTHER, RouteMonitor.routeOf(AudioDeviceInfo.TYPE_FM))
    }
}
