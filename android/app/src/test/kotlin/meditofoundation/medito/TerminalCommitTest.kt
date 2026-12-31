package meditofoundation.medito

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class TerminalCommitTest {
    @Test fun aRejectedOrThrowingCommitRetriesDespiteTheOptimisticCache() {
        for (throws in listOf(false, true)) {
            var calls = 0
            var disk: String? = null
            val saved = SharedPreferencesManager.commitTerminal {
                if (++calls == 1) {
                    if (throws) error("storage unavailable")
                    false
                } else {
                    disk = "play"
                    true
                }
            }
            assertTrue(saved)
            assertEquals("play", disk)
            assertEquals(2, calls)
        }
    }

    @Test fun persistentFailureReturnsControlAfterOneRetry() {
        var calls = 0
        assertFalse(SharedPreferencesManager.commitTerminal {
            calls++
            error("storage unavailable")
        })
        assertEquals(2, calls)
    }

    @Test fun aReentrantEndCannotBeOverwrittenByTheOlderRetry() {
        val attempts = mutableListOf<String>()
        assertFalse(SharedPreferencesManager.commitTerminal {
            attempts.add("old")
            SharedPreferencesManager.commitTerminal { attempts.add("new") }
            false
        })
        assertEquals(listOf("old", "new"), attempts)
    }
}
