// SPDX-License-Identifier: MPL-2.0

package net.stuartfraser.neupod.neupod_audio

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.os.SystemClock
import android.view.KeyEvent
import android.view.ViewConfiguration
import androidx.media3.common.PlaybackParameters
import androidx.media3.common.Player
import androidx.media3.session.MediaController
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.delay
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
 * - `focusVolume`: Media3's audio-focus gain (1.0, or its duck multiplier while it ducks
 *   itself), read from Media3's private fields; only the duck test asks.
 * - `focus` (`loss`, `loss_transient`, `loss_transient_can_duck`, `gain`): another audio-focus
 *   holder, through the real AudioManager. The first three request focus with
 *   AUDIOFOCUS_GAIN, _GAIN_TRANSIENT and _GAIN_TRANSIENT_MAY_DUCK, so the system dispatches the
 *   matching loss to Media3's own focus request (its AudioFocusManager listener); `gain` abandons
 *   that request, so the system gives focus back to the top of its stack, Media3's request if it
 *   still holds one (after a permanent loss Media3 has abandoned its own). The system's focus
 *   stack and Media3's listener run as in real use; the one difference is that the requester is
 *   this app's own uid, so on API 26+ the system dispatches a duckable loss to the app (it ducks
 *   in its mixer only for a winner of another uid, FocusRequester.handleFocusLoss), and Media3
 *   ducks itself.
 * - `noisy`: ACTION_AUDIO_BECOMING_NOISY (headphones unplugged, Bluetooth gone) handed to the
 *   receiver Media3 registered for it (ExoPlayerImpl's AudioBecomingNoisyManager), as the system
 *   delivers it. An app cannot broadcast it: it is a protected broadcast.
 * - `headsethook` (1, 2 or 3): a wired headset's single button pressed that many times, as quickly
 *   as a person does: each press a down then an up [PRESS_MS] later, the next down [GAP_MS] after
 *   that; the ups are checked to fall inside ViewConfiguration.getDoubleTapTimeout(). Through the
 *   system's media key dispatch, which holds a HEADSETHOOK down for its long-press check and sends
 *   the session the down and the up when the key comes up.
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
                    "focus" -> focus(call.arguments as String)
                    "noisy" -> {
                        val exo = engine().wrappedPlayer
                        val noisy = field(exo, "audioBecomingNoisyManager")
                        val receiver = field(noisy, "receiver") as BroadcastReceiver
                        receiver.onReceive(context, Intent(AudioManager.ACTION_AUDIO_BECOMING_NOISY))
                    }
                    "headsethook" -> {
                        engine()
                        val presses = (call.arguments as Number).toInt()
                        val audio = context.getSystemService(AudioManager::class.java)
                        val ups = LongArray(presses)
                        repeat(presses) { i ->
                            if (i > 0) delay(GAP_MS)
                            val down = SystemClock.uptimeMillis()
                            audio.dispatchMediaKeyEvent(
                                KeyEvent(down, down, KeyEvent.ACTION_DOWN, KeyEvent.KEYCODE_HEADSETHOOK, 0),
                            )
                            delay(PRESS_MS)
                            audio.dispatchMediaKeyEvent(
                                KeyEvent(down, SystemClock.uptimeMillis(), KeyEvent.ACTION_UP, KeyEvent.KEYCODE_HEADSETHOOK, 0),
                            )
                            ups[i] = SystemClock.uptimeMillis()
                        }
                        // Media3 counts a double tap from one session ACTION_DOWN to the next, and
                        // the system sends the session a HEADSETHOOK down when the button comes up:
                        // the ups must be inside the double-tap timeout, or the test pressed too slowly.
                        val timeout = ViewConfiguration.getDoubleTapTimeout()
                        for (i in 1 until presses) {
                            val apart = ups[i] - ups[i - 1]
                            check(apart < timeout) {
                                "headset presses ${i - 1} and $i came up $apart ms apart, not within the " +
                                    "double-tap timeout ($timeout ms): the press timing, not the engine"
                            }
                        }
                    }
                    "focusVolume" -> {
                        result.success(focusVolume(engine().wrappedPlayer).toDouble())
                        return@launch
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
                            // The controller learns the entry is seekable a moment after the
                            // engine: wait for the seek command, or the seek is refused.
                            var waited = 0
                            while (!isCommandAvailable(Player.COMMAND_SEEK_IN_CURRENT_MEDIA_ITEM)) {
                                check(waited < 5000) { "the controller is never offered a seek" }
                                delay(20)
                                waited += 20
                            }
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

    /** The other focus holder's request, while it holds focus. */
    private var focusRequest: AudioFocusRequest? = null

    private suspend fun focus(change: String) {
        engine()
        val audio = context.getSystemService(AudioManager::class.java)
        focusRequest?.let(audio::abandonAudioFocusRequest)
        focusRequest = null
        val gain = when (change) {
            "loss" -> AudioManager.AUDIOFOCUS_GAIN
            "loss_transient" -> AudioManager.AUDIOFOCUS_GAIN_TRANSIENT
            "loss_transient_can_duck" -> AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK
            "gain" -> return
            else -> throw IllegalArgumentException("focus: $change")
        }
        val request = AudioFocusRequest.Builder(gain)
            .setAudioAttributes(
                AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_MEDIA)
                    .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
                    .build(),
            )
            .setOnAudioFocusChangeListener {}
            .build()
        val granted = audio.requestAudioFocus(request)
        check(granted == AudioManager.AUDIOFOCUS_REQUEST_GRANTED) { "focus request: $granted" }
        focusRequest = request
    }

    /** Media3's audio-focus gain: ExoPlayerImplInternal's AudioFocusManager.getVolumeMultiplier. */
    private fun focusVolume(exo: Any): Float {
        val manager = field(field(exo, "internalPlayer"), "audioFocusManager")
        return manager.javaClass.getMethod("getVolumeMultiplier").invoke(manager) as Float
    }

    /** A private field of Media3's, by name (debug builds are not minified). */
    private fun field(owner: Any, name: String): Any {
        var type: Class<*>? = owner.javaClass
        while (type != null) {
            try {
                return type.getDeclaredField(name).apply { isAccessible = true }.get(owner)!!
            } catch (_: NoSuchFieldException) {
                type = type.superclass
            }
        }
        throw NoSuchFieldException("${owner.javaClass.name}.$name")
    }

    /** A platform MediaController on the session's platform token, as the system UI holds. */
    private suspend fun platformController(): android.media.session.MediaController {
        engine()
        val token = checkNotNull(PlaybackService.current?.platformToken) { "no session" }
        return android.media.session.MediaController(context, token)
    }

    companion object {
        /** How long a quick press holds the headset button. */
        const val PRESS_MS = 30L

        /** From one press's release to the next press. */
        const val GAP_MS = 50L
    }
}
