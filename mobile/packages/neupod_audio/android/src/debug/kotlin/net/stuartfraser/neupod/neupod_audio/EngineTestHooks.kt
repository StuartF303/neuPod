// SPDX-License-Identifier: MPL-2.0

package net.stuartfraser.neupod.neupod_audio

import android.content.Context
import android.media.AudioManager
import android.view.KeyEvent
import androidx.media3.session.MediaController
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch

/**
 * Debug builds only: what integration_test/playback_android_engine_test.dart drives beyond the
 * contract. [NeupodAudioPlugin] registers it only in a debuggable app.
 *
 * - `transport` (`next`, `previous`, `play`, `pause`, `stop`): a media key, dispatched by the system to
 *   the active media session, the way a headset's or a Bluetooth device's buttons reach it (the
 *   same session commands as the lock screen's buttons).
 * - `controllerRepeat` (a `Player.REPEAT_MODE_*`): set through the plugin's MediaController, the
 *   session path another controller's repeat button takes.
 * - `controller` (`next`, `stop`): the command through the plugin's MediaController, the session
 *   path a car's (Android Auto) or a watch's controller takes.
 * - `reattach`: drops the plugin's controller and engine listener and connects again, as a new
 *   Flutter engine's plugin does.
 */
class EngineTestHooks(
    private val engine: suspend () -> NeupodPlayer,
    private val controller: suspend () -> MediaController,
    private val reconnect: suspend () -> Unit,
    private val scope: CoroutineScope,
    private val context: Context,
) : MethodChannel.MethodCallHandler {
    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        scope.launch {
            try {
                when (call.method) {
                    "transport" -> {
                        engine()
                        val key = when (call.arguments as String) {
                            "next" -> KeyEvent.KEYCODE_MEDIA_NEXT
                            "previous" -> KeyEvent.KEYCODE_MEDIA_PREVIOUS
                            "play" -> KeyEvent.KEYCODE_MEDIA_PLAY
                            "pause" -> KeyEvent.KEYCODE_MEDIA_PAUSE
                            "stop" -> KeyEvent.KEYCODE_MEDIA_STOP
                            else -> {
                                result.notImplemented()
                                return@launch
                            }
                        }
                        // As a headset's or a Bluetooth device's button: to the active media session.
                        val audio = context.getSystemService(AudioManager::class.java)
                        audio.dispatchMediaKeyEvent(KeyEvent(KeyEvent.ACTION_DOWN, key))
                        audio.dispatchMediaKeyEvent(KeyEvent(KeyEvent.ACTION_UP, key))
                    }
                    "controllerRepeat" -> controller().repeatMode = (call.arguments as Number).toInt()
                    "controller" -> when (call.arguments as String) {
                        "next" -> controller().seekToNext()
                        "stop" -> controller().stop()
                        else -> {
                            result.notImplemented()
                            return@launch
                        }
                    }
                    "reattach" -> reconnect()
                    else -> {
                        result.notImplemented()
                        return@launch
                    }
                }
                result.success(null)
            } catch (e: FlutterError) {
                result.error(e.code, e.message, null)
            } catch (e: Exception) {
                // Always answer: a test waiting on a call that never returns hangs to its timeout.
                result.error("failed", e.toString(), null)
            }
        }
    }
}
