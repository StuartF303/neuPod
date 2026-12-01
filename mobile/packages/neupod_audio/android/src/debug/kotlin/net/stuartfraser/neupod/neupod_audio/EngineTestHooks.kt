// SPDX-License-Identifier: MPL-2.0

package net.stuartfraser.neupod.neupod_audio

import android.content.Context
import android.media.AudioManager
import android.view.KeyEvent
import androidx.media3.common.PlaybackParameters
import androidx.media3.common.Player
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
 * - `tryProcessing` (`controller`, `platform`, `engine`): asks for speed 2 and, through the
 *   MediaController or the engine, player volume 0.5, then a seek to 3 s by the same path. The
 *   seek comes after the requests on that path, so once it is seen, the requests were handled
 *   (or refused). `platform` is the platform session's transport controls, the system UI's and
 *   Bluetooth's path; `engine` calls NeupodPlayer's setters directly (speed, parameters, volume,
 *   mute), past both command checks, so only its no-op setters keep the levels at 1.
 * - `levels`: what the ExoPlayer itself runs at (`speed`, `pitch`, `volume`), whether the
 *   plugin's MediaController is offered speed or volume (`controllerSpeed`, `controllerVolume`),
 *   and the platform session's playback type (`playbackType`: 1 local, where the volume keys
 *   adjust the system's stream).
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
                    "tryProcessing" -> when (call.arguments as String) {
                        "controller" -> controller().run {
                            setPlaybackSpeed(2f)
                            volume = 0.5f
                            seekTo(3000)
                        }
                        "platform" -> platformController().transportControls.run {
                            setPlaybackSpeed(2f)
                            seekTo(3000)
                        }
                        // Past both command checks, straight to the engine: its no-op setters.
                        "engine" -> engine().run {
                            setPlaybackSpeed(2f)
                            setPlaybackParameters(PlaybackParameters(2f, 2f))
                            volume = 0.5f
                            mute()
                            seekTo(3000)
                        }
                        else -> {
                            result.notImplemented()
                            return@launch
                        }
                    }
                    "levels" -> {
                        val exo = engine().wrappedPlayer
                        val offered = controller().availableCommands
                        result.success(
                            mapOf(
                                "speed" to exo.playbackParameters.speed.toDouble(),
                                "pitch" to exo.playbackParameters.pitch.toDouble(),
                                "volume" to exo.volume.toDouble(),
                                "controllerSpeed" to offered.contains(Player.COMMAND_SET_SPEED_AND_PITCH),
                                "controllerVolume" to offered.contains(Player.COMMAND_SET_VOLUME),
                                "playbackType" to platformController().playbackInfo?.playbackType,
                            ),
                        )
                        return@launch
                    }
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

    /** A platform MediaController on the session's platform token, as the system UI holds. */
    private suspend fun platformController(): android.media.session.MediaController {
        engine()
        val token = checkNotNull(PlaybackService.current?.platformToken) { "no session" }
        return android.media.session.MediaController(context, token)
    }
}
