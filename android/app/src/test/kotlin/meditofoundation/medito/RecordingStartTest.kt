package meditofoundation.medito

import meditofoundation.medito.pigeon.PlaybackState
import meditofoundation.medito.pigeon.Speed
import meditofoundation.medito.pigeon.Track
import org.junit.Assert.assertEquals
import org.junit.Test

class RecordingStartTest {
    private fun sample(id: Long, voice: Boolean, at: Long) = PlaybackState(
        isPlaying = true, isRecordingPlaying = voice, isBuffering = false,
        isSeeking = false, isCompleted = false, position = at, duration = 3600000,
        speed = Speed(1.0), volume = 1, track = Track(
            id = "talk", fileId = "file", title = "", description = "", imageUrl = "", playbackId = id,
        ),
    )

    @Test fun skipCountdownThenCloseBeforeTheNextPoll() {
        val start = RecordingStart()
        val sent = mutableListOf<PlaybackState>()
        start.pending = 2
        start.onPlaying(sample(2, false, 0)) { sent.add(it) }
        start.onPlaying(sample(1, true, 754000)) { sent.add(it) }
        assertEquals(0, sent.size)
        val first = sample(2, true, 350)
        start.onPlaying(first) { sent.add(it) }
        // Already sent when the listener returns, without another poll.
        assertEquals(listOf(first), sent)
        start.onPlaying(sample(2, true, 400)) { sent.add(it) }
        assertEquals(1, sent.size)
    }
}
