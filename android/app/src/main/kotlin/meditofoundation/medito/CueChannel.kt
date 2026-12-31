package meditofoundation.medito

import android.content.Context
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * `meditejo/cues`: the Dart side of the cue system. Execution lives in
 * [AudioPlayerService]; this only forwards.
 *
 *  - `configure(map)`  arm the cues for the next playAudio (or re-arm a live session)
 *  - `terminalTime(sessionId)`  true end time, available after service teardown
 *  - `skipCountdown`   end the countdown now
 *  - `holdInterlude`   wait out the autoplay interlude (the rest of it, when it began at the end)
 *  - `endInterlude`    no autoplay after all: finish once the end bell has rung out
 *  - `stop`            cancel every timer, sound and the configuration
 *  - `state`           map: phase (idle, countdown, playing, hold, extension, ended), countdownRemainingMs,
 *                      extensionRemainingMs, holdRemainingMs, extensionLeftMs, sessionMs, paused, heardMs
 *  - `countdownRemainingMs`  int
 *  - `sampleListening` bool: 90% really heard (the service samples the player itself)
 *  - `resetListening`  start a fresh listening record
 *  - `sleep(ms)`       pause the session in ms, fading out over its last 10 s
 *  - `cancelSleep`     no sleep timer
 *  - `sleepRemainingMs` int, 0 when none is set
 */
internal object CueChannel {
    const val NAME = "meditejo/cues"

    fun attach(context: Context, messenger: BinaryMessenger): () -> Unit {
        val channel = MethodChannel(messenger, NAME)
        channel.setMethodCallHandler { call, result ->
            val service = AudioPlayerService.instance
            if (call.method == "terminalTime") {
                val id = call.arguments as? String
                result.success(id?.let { SharedPreferencesManager.terminalTime(context, it) })
                return@setMethodCallHandler
            }
            if (service == null) {
                when (call.method) {
                    // Nothing is playing, so there is nothing to cancel or report.
                    "stop", "skipCountdown", "resetListening", "endInterlude", "cancelSleep" -> result.success(null)
                    "sleepRemainingMs" -> result.success(0L)
                    "state" -> result.success(mapOf("phase" to "idle"))
                    "countdownRemainingMs" -> result.success(0L)
                    "sampleListening" -> result.success(false)
                    else -> result.error("SERVICE_NOT_READY", "The audio service is not running", null)
                }
                return@setMethodCallHandler
            }
            try {
                when (call.method) {
                    "configure" -> {
                        service.configureCues(call.arguments as? Map<*, *> ?: emptyMap<String, Any?>())
                        result.success(null)
                    }
                    "holdInterlude" -> {
                        val args = call.arguments as? Map<*, *>
                        service.holdInterlude((args?.get("seconds") as? Number)?.toInt() ?: 0) { result.success(null) }
                    }
                    "endInterlude" -> { service.endInterlude(); result.success(null) }
                    "skipCountdown" -> { service.skipCountdown(); result.success(null) }
                    "stop" -> { service.stopCues(); result.success(null) }
                    "state" -> result.success(service.cueState())
                    "countdownRemainingMs" -> result.success(service.cueState()["countdownRemainingMs"] ?: 0L)
                    "sampleListening" -> result.success(service.sampleListening())
                    "resetListening" -> { service.resetListening(); result.success(null) }
                    "sleep" -> {
                        val args = call.arguments as? Map<*, *>
                        service.setSleepTimer((args?.get("ms") as? Number)?.toLong() ?: 0L)
                        result.success(null)
                    }
                    "cancelSleep" -> { service.cancelSleepTimer(); result.success(null) }
                    "sleepRemainingMs" -> result.success(service.sleepRemainingMs())
                    else -> result.notImplemented()
                }
            } catch (e: Exception) {
                result.error("CUES_FAILED", e.message, null)
            }
        }
        return SharedPreferencesManager.observeTerminal(context) {
            // A hint only. On launch/resume Dart also reads the persisted ID.
            channel.invokeMethod("terminalChanged", null)
        }
    }
}
