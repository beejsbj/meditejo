package meditofoundation.medito

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class TerminalRecoveryTest {
    private val recovery = TerminalRecovery()

    private fun prepare(id: String, track: String = "talk", file: String = "file") {
        recovery.configure(mapOf("endScreenId" to id, "trackId" to track, "fileId" to file))
    }

    @Test fun aPreparedSameFileRetryCannotClaimThePreviousEnd() {
        prepare("first")
        recovery.start("talk", "file")
        prepare("next")
        assertEquals("first", recovery.finish("talk", "file", 100_000L))
        assertNull(recovery.finish("talk", "file", 100_000L))
        recovery.start("talk", "file")
        assertEquals("next", recovery.finish("talk", "file", 100_000L))
    }

    @Test fun lateCueEditsLeaveTheActiveSessionAlone() {
        prepare("original")
        recovery.start("talk", "file")
        recovery.configure(mapOf("update" to true, "extendMinutes" to 5))
        assertNull(recovery.finish("other", "file", 100_000L))
        assertNull(recovery.finish("talk", "other", 100_000L))
        assertNull(recovery.finish("talk", "file", 5_000L))
        assertEquals("original", recovery.finish("talk", "file", 400_000L))
    }

    @Test fun aCancelledOrUnmatchedPlayNeverRestores() {
        prepare("first")
        recovery.start("talk", "wrong")
        assertNull(recovery.finish("talk", "file", 100_000L))
        prepare("second")
        recovery.start("talk", "file")
        recovery.stop()
        assertNull(recovery.finish("talk", "file", 100_000L))
        recovery.start("talk", "file")
        assertNull(recovery.finish("talk", "file", 100_000L))
    }

    @Test fun aTimerCanFinishWithoutAnyListeningOrFlutterCallback() {
        prepare("timer", "timer-60", "timer-countdown-60000")
        recovery.start("timer-60", "timer-countdown-60000")
        assertEquals("timer", recovery.finish("timer-60", "timer-countdown-60000", 60_000L))
    }
}
