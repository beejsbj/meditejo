package meditofoundation.medito

import android.media.AudioManager
import android.media.SoundPool
import android.os.Handler
import android.os.SystemClock

private const val HEARTBEAT = "assets/audio/pulse_heartbeat.wav"
private const val BELL = "assets/audio/session_bell_v2.wav"
private const val SECONDS = 62

private data class Play(val time: Long, val asset: String, val left: Float, val right: Float)

private fun trace(name: String, pulse: Float? = null, bell: Float? = null) {
    Handler.reset()
    val service = TraceService()
    val plays = mutableListOf<Play>()

    fun log(event: String, left: Float? = null, right: Float? = null) {
        println(listOf(
            name, SystemClock.now, event, left ?: "", right ?: "",
            service.primaryPlayer.volume, service.backgroundMusicPlayer.volume,
            service.audio.requests.size, service.audio.changes.size,
        ).joinToString(","))
    }

    SoundPool.onPlay = { asset, left, right ->
        plays.add(Play(SystemClock.now, asset, left, right))
        log(asset.substringAfterLast('/'), left, right)
    }
    service.start(CueConfig.fromMap(mapOf(
        "pulseSound" to pulse?.let { HEARTBEAT },
        "pulseBpm" to 60,
        "pulseVolume" to pulse,
        "startSound" to bell?.let { BELL },
        "intervalSound" to bell?.let { BELL },
        "intervalMinutes" to 1,
        "bellVolume" to bell,
    )))
    log("start")
    // Mimic the service's one-second background updates. Stop before the fade.
    for (second in 0..SECONDS) {
        Handler.advanceTo(second * 1000L)
        service.updateBackground()
    }
    service.cues.release()
    log("stop")

    val expected = buildList {
        if (pulse != null) {
            for (beat in 1..SECONDS) add(Play(beat * 1000L, HEARTBEAT, pulse, pulse))
        }
        if (bell != null) {
            add(Play(5L, BELL, bell, bell)) // pending until the simulated load completes
            add(Play(60_000L, BELL, bell, bell))
        }
    }
    val order = compareBy(Play::time, Play::asset)
    check(plays.sortedWith(order) == expected.sortedWith(order)) { "Unexpected plays for $name: $plays" }
    check(service.audio.requests.size == 1 && service.audio.changes.isEmpty())
    check(service.primaryPlayer.writes.isEmpty())
    val background = service.backgroundMusicPlayer.writes
    check(background.size == SECONDS + 1 && background.all { it == 0.5f })

    // Positive controls, explicitly injected after the baseline. Demonstrate
    // that the probes see the real service's gain writes when these paths run.
    if (pulse == null && bell == null) {
        service.audio.inject(AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK)
        log("injected_can_duck")
        service.audio.inject(AudioManager.AUDIOFOCUS_GAIN)
        log("injected_gain")
        check(service.primaryPlayer.writes == listOf(0.2f, 1f))
        Handler.advanceTo(service.primaryPlayer.duration - 5_000)
        service.updateBackground()
        log("inside_end_fade")
        check(service.backgroundMusicPlayer.volume == 0.25f)
    }
}

fun main() {
    println("scenario,ms,event,left,right,primary,background,focus_requests,focus_changes")
    trace("baseline")
    trace("pulse", pulse = 0.25f)
    trace("bell", bell = 0.5f)
    trace("both", pulse = 0.25f, bell = 0.5f)
    trace("reduced", pulse = 0.125f, bell = 0.25f)
}
