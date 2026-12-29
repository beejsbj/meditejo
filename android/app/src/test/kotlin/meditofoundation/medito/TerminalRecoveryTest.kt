package meditofoundation.medito

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class TerminalRecoveryTest {
    private val recovery = TerminalRecovery()

    private fun prepare(id: String, track: String = "talk", file: String = "file") {
        recovery.configure(mapOf("endScreenId" to id, "trackId" to track, "fileId" to file))
    }

    private fun start(trackId: String, fileId: String) {
        val accept = recovery.beginAttempt(trackId, fileId)
        accept()
    }

    @Test fun aRejectedPrepareKeepsTheIdForASuccessfulRetry() {
        prepare("previous")
        start("talk", "file")
        prepare("next")
        recovery.beginAttempt("talk", "file") // prepare throws before accepting
        assertNull(recovery.finish("talk", "file", 60_000L))
        start("talk", "file")
        assertEquals("next", recovery.finish("talk", "file", 60_000L))
        assertNull(recovery.finish("talk", "file", 60_000L))
    }

    @Test fun aSupersededAttemptCannotAcceptTheNextConfiguration() {
        prepare("old")
        val stale = recovery.beginAttempt("talk", "file")
        prepare("next")
        stale()
        assertNull(recovery.finish("talk", "file", 60_000L))
        start("talk", "file")
        assertEquals("next", recovery.finish("talk", "file", 60_000L))
    }

    @Test fun aPreparedSameFileRetryCannotClaimThePreviousEnd() {
        prepare("first")
        start("talk", "file")
        prepare("next")
        assertEquals("first", recovery.finish("talk", "file", 100_000L))
        assertNull(recovery.finish("talk", "file", 100_000L))
        start("talk", "file")
        assertEquals("next", recovery.finish("talk", "file", 100_000L))
    }

    @Test fun lateCueEditsLeaveTheActiveSessionAlone() {
        prepare("original")
        start("talk", "file")
        recovery.configure(mapOf("update" to true, "extendMinutes" to 5))
        assertNull(recovery.finish("other", "file", 100_000L))
        assertNull(recovery.finish("talk", "other", 100_000L))
        assertNull(recovery.finish("talk", "file", 5_000L))
        assertEquals("original", recovery.finish("talk", "file", 400_000L))
    }

    @Test fun aCancelledOrUnmatchedPlayNeverRestores() {
        prepare("first")
        start("talk", "wrong")
        assertNull(recovery.finish("talk", "file", 100_000L))
        prepare("second")
        start("talk", "file")
        recovery.stop()
        assertNull(recovery.finish("talk", "file", 100_000L))
        start("talk", "file")
        assertNull(recovery.finish("talk", "file", 100_000L))
    }

    @Test fun aTimerCanFinishWithoutAnyListeningOrFlutterCallback() {
        prepare("timer", "timer-60", "timer-countdown-60000")
        start("timer-60", "timer-countdown-60000")
        assertEquals("timer", recovery.finish("timer-60", "timer-countdown-60000", 60_000L))
    }
}
