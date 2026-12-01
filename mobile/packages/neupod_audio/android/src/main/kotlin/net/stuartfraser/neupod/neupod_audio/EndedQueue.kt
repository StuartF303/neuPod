// SPDX-License-Identifier: MPL-2.0

package net.stuartfraser.neupod.neupod_audio

import android.content.SharedPreferences
import androidx.media3.common.Player
import java.lang.reflect.Method

/**
 * `EngineQueue.endedQueueId` on disk: the queue Next on its last entry ended, so a launch after the
 * process died (a Bluetooth Next with no Dart running, then the process killed) still learns that
 * the saved record's queue was ended. Written with `commit()`, not `apply()`: the process may be
 * killed right after, and the write must be on disk by then. With no [prefs] it is kept in memory.
 */
class EndedQueueMarker(private val prefs: SharedPreferences?) {
    var id: String? = prefs?.getString(KEY, null)
        set(value) {
            if (field == value) return
            field = value
            val edit = prefs?.edit() ?: return
            if (value == null) edit.remove(KEY) else edit.putString(KEY, value)
            edit.commit()
        }

    companion object {
        /** The [SharedPreferences] file the marker lives in. */
        const val PREFS = "net.stuartfraser.neupod.neupod_audio"
        const val KEY = "endedQueueId"
    }
}

/**
 * True for `Player.Listener.onAvailableCommandsChanged`, told apart by its one parameter's type
 * rather than its name, which R8 renames in a release build (consumer-rules.pro keeps the name as
 * well). Exactly one listener method takes a single `Player.Commands` (EndedQueueTest checks it).
 */
fun isAvailableCommandsCallback(method: Method): Boolean =
    method.declaringClass == Player.Listener::class.java &&
        method.parameterTypes.size == 1 &&
        method.parameterTypes[0] == Player.Commands::class.java
