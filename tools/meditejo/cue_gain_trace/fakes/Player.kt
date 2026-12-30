package androidx.media3.common

import android.os.SystemClock

object C { const val TIME_UNSET = Long.MIN_VALUE + 1 }
class PlaybackParameters(val speed: Float)

class Player(initialVolume: Float) {
    companion object {
        const val STATE_IDLE = 1
        const val STATE_BUFFERING = 2
        const val STATE_ENDED = 4
        const val REPEAT_MODE_OFF = 0
        const val REPEAT_MODE_ONE = 1
        const val DISCONTINUITY_REASON_AUTO_TRANSITION = 0
        const val DISCONTINUITY_REASON_SEEK = 1
        const val DISCONTINUITY_REASON_SEEK_ADJUSTMENT = 2
    }

    class PositionInfo(val positionMs: Long)
    interface Listener {
        fun onPlayWhenReadyChanged(playWhenReady: Boolean, reason: Int)
        fun onIsPlayingChanged(isPlaying: Boolean)
        fun onPlaybackParametersChanged(playbackParameters: PlaybackParameters)
        fun onPositionDiscontinuity(oldPosition: PositionInfo, newPosition: PositionInfo, reason: Int)
    }

    val writes = mutableListOf<Float>()
    var volume = initialVolume
        set(value) { writes.add(value); field = value }
    val currentPosition get() = SystemClock.now
    val duration = 90_000L
    val currentMediaItemIndex = 0
    val mediaItemCount = 1
    val repeatMode = REPEAT_MODE_OFF
    val playbackParameters = PlaybackParameters(1f)
    val playbackState = 3
    val isPlaying = true
    val playWhenReady = true

    fun addListener(listener: Listener) {}
    fun removeListener(listener: Listener) {}
    fun play() { error("Unexpected play") }
    fun pause() { error("Unexpected pause") }
    fun seekTo(position: Long) { error("Unexpected seek") }
}
