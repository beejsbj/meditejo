package meditofoundation.medito

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class TerminalRecoveryTest {
    private val recovery = TerminalRecovery()

    private fun prepare(id: String, track: String = "talk", file: String = "file") {
        recovery.configure(mapOf("endScreenId" to id, "trackId" to track, "fileId" to file))
    }

    private fun start(id: String, trackId: String = "talk", fileId: String = "file") {
        if (recovery.alreadyAccepted(trackId, fileId, id)) return
        val accept = checkNotNull(recovery.beginAttempt(trackId, fileId, id))
        accept()
    }

    @Test fun aLostSuccessReplyAcknowledgesTheRunningQueueOnce() {
        prepare("first")
        start("first")
        assertTrue(recovery.alreadyAccepted("talk", "file", "first"))
        start("first") // playAudio retried after losing the success reply
        assertNull(recovery.finish("talk", "file", 60_000L, "other"))
        assertEquals("first", recovery.finish("talk", "file", 60_000L, "first"))
        assertFalse(recovery.alreadyAccepted("talk", "file", "first"))
        assertNull(recovery.beginAttempt("talk", "file", "first"))
    }

    @Test fun cancelledAndDelayedSameFileRetriesCannotTakeANewPlay() {
        prepare("first")
        start("first")
        recovery.stop()
        assertFalse(recovery.alreadyAccepted("talk", "file", "first"))
        prepare("next")
        assertNull(recovery.beginAttempt("talk", "file", "first"))
        start("next")
        assertNull(recovery.beginAttempt("talk", "file", "first"))
        assertNull(recovery.finish("talk", "file", 60_000L, "first"))
        assertEquals("next", recovery.finish("talk", "file", 60_000L, "next"))
    }

    @Test fun aRejectedPrepareKeepsTheIdForASuccessfulRetry() {
        prepare("previous")
        start("previous")
        prepare("next")
        recovery.beginAttempt("talk", "file", "next") // prepare throws before accepting
        assertNull(recovery.finish("talk", "file", 60_000L, "next"))
        start("next")
        assertEquals("next", recovery.finish("talk", "file", 60_000L, "next"))
        assertNull(recovery.finish("talk", "file", 60_000L, "next"))
    }

    @Test fun aSupersededAttemptCannotAcceptTheNextConfiguration() {
        prepare("old")
        val stale = checkNotNull(recovery.beginAttempt("talk", "file", "old"))
        prepare("next")
        stale()
        assertNull(recovery.finish("talk", "file", 60_000L, "old"))
        start("next")
        assertEquals("next", recovery.finish("talk", "file", 60_000L, "next"))
    }

    @Test fun aPreparedSameFileRetryCannotClaimThePreviousEnd() {
        prepare("first")
        start("first")
        prepare("next")
        assertEquals("first", recovery.finish("talk", "file", 100_000L, "first"))
        assertNull(recovery.finish("talk", "file", 100_000L, "first"))
        start("next")
        assertEquals("next", recovery.finish("talk", "file", 100_000L, "next"))
    }

    @Test fun lateCueEditsLeaveTheActiveSessionAlone() {
        prepare("original")
        start("original")
        recovery.configure(mapOf("update" to true, "extendMinutes" to 5))
        assertNull(recovery.finish("other", "file", 100_000L, "original"))
        assertNull(recovery.finish("talk", "other", 100_000L, "original"))
        assertEquals("original", recovery.finish("talk", "file", 400_000L, "original"))
    }

    @Test fun shortClipsKeepTheirTransportIdWithoutSavingAnEndScreen() {
        val saved = mutableListOf<String>()
        for (duration in listOf(4_000L, 5_000L, 5_001L)) {
            val id = "play-$duration"
            prepare(id)
            start(id)
            val transportId = recovery.finish("talk", "file", duration, id) { saved.add(it) }
            assertEquals(id, transportId)
            assertFalse(recovery.alreadyAccepted("talk", "file", id))
        }
        assertEquals(listOf("play-5001"), saved)
    }

    @Test fun aCancelledOrUnmatchedPlayNeverRestores() {
        prepare("first")
        assertNull(recovery.beginAttempt("talk", "wrong", "first"))
        assertNull(recovery.finish("talk", "file", 100_000L, "first"))
        prepare("second")
        start("second")
        recovery.stop()
        assertNull(recovery.finish("talk", "file", 100_000L, "second"))
        assertNull(recovery.beginAttempt("talk", "file", "second"))
        assertNull(recovery.finish("talk", "file", 100_000L, "second"))
    }

    @Test fun aTimerCanFinishWithoutAnyListeningOrFlutterCallback() {
        prepare("timer", "timer-60", "timer-countdown-60000")
        start("timer", "timer-60", "timer-countdown-60000")
        assertEquals("timer", recovery.finish("timer-60", "timer-countdown-60000", 60_000L, "timer"))
    }
}
