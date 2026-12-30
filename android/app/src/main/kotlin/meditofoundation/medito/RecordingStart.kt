package meditofoundation.medito

import meditofoundation.medito.pigeon.PlaybackState

/** One immediate voice sample per launch, even if the same file is retried. */
internal class RecordingStart {
    var pending: Long? = null

    fun onPlaying(state: PlaybackState, send: (PlaybackState) -> Unit) {
        if (pending == null || pending != state.track.playbackId || state.isRecordingPlaying != true) return
        pending = null
        send(state)
    }
}
