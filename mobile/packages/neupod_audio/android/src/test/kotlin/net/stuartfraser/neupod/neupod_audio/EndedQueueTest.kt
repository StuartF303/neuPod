// SPDX-License-Identifier: MPL-2.0

package net.stuartfraser.neupod.neupod_audio

import android.content.SharedPreferences
import androidx.media3.common.Player
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull
import kotlin.test.assertTrue

class EndedQueueTest {
    /**
     * The listener proxy in NeupodPlayer finds `onAvailableCommandsChanged` by its parameter type
     * (R8 renames it in release builds): that only works while it is the one listener method that
     * takes a single `Player.Commands`.
     */
    @Test
    fun `exactly one listener method takes a single Player Commands`() {
        val matches = Player.Listener::class.java.methods.filter(::isAvailableCommandsCallback)
        assertEquals(1, matches.size, matches.joinToString())
        assertEquals("onAvailableCommandsChanged", matches.single().name)
    }

    @Test
    fun `the ended queue id survives a new marker on the same preferences`() {
        val prefs = MemoryPrefs()
        EndedQueueMarker(prefs).id = "q7"
        assertTrue(prefs.commits > 0, "written with commit()")
        assertEquals("q7", EndedQueueMarker(prefs).id, "read back as after a restart")
        EndedQueueMarker(prefs).id = null
        assertNull(EndedQueueMarker(prefs).id)
        assertNull(EndedQueueMarker(null).id)
    }

    /** SharedPreferences in memory; only what the marker uses. */
    private class MemoryPrefs : SharedPreferences {
        val values = HashMap<String, String>()
        var commits = 0

        override fun getString(key: String, defValue: String?): String? = values[key] ?: defValue

        override fun edit(): SharedPreferences.Editor = object : SharedPreferences.Editor {
            val puts = HashMap<String, String?>()
            override fun putString(key: String, value: String?): SharedPreferences.Editor {
                puts[key] = value
                return this
            }
            override fun remove(key: String): SharedPreferences.Editor {
                puts[key] = null
                return this
            }
            override fun commit(): Boolean {
                commits++
                for ((k, v) in puts) if (v == null) values.remove(k) else values[k] = v
                return true
            }
            override fun apply(): Unit = throw AssertionError("apply() used instead of commit()")
            override fun putStringSet(key: String, values: MutableSet<String>?) = unused()
            override fun putInt(key: String, value: Int) = unused()
            override fun putLong(key: String, value: Long) = unused()
            override fun putFloat(key: String, value: Float) = unused()
            override fun putBoolean(key: String, value: Boolean) = unused()
            override fun clear() = unused()
        }

        override fun getAll(): MutableMap<String, *> = values
        override fun getStringSet(key: String, defValues: MutableSet<String>?) = unused()
        override fun getInt(key: String, defValue: Int) = unused()
        override fun getLong(key: String, defValue: Long) = unused()
        override fun getFloat(key: String, defValue: Float) = unused()
        override fun getBoolean(key: String, defValue: Boolean) = unused()
        override fun contains(key: String) = values.containsKey(key)
        override fun registerOnSharedPreferenceChangeListener(l: SharedPreferences.OnSharedPreferenceChangeListener) = unused()
        override fun unregisterOnSharedPreferenceChangeListener(l: SharedPreferences.OnSharedPreferenceChangeListener) = unused()

        private fun unused(): Nothing = throw AssertionError("not used by the marker")
    }
}
