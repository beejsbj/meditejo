package meditofoundation.medito

import meditofoundation.medito.pigeon.CompletionData
import org.junit.Assert.*
import org.junit.Test

class PendingCompletionsTest {
    private val legacy = "lastCompletedTrack"
    private val entries = mutableMapOf<String, Any>()
    private val first = CompletionData("talk", 60_000, "file", timestamp = 100, realDuration = 50_000)
    private val second = first.copy(timestamp = 200)

    private fun save(data: CompletionData) {
        entries[PendingCompletions.key(data)] = PendingCompletions.encode(data)
    }

    private fun acknowledge(data: CompletionData) {
        entries.remove(PendingCompletions.key(data))
        if (PendingCompletions.matchesLegacy(entries[legacy], data)) entries.remove(legacy)
    }

    private fun replay() = PendingCompletions.read(entries.toMap(), legacy)

    @Test fun coldResumeWaitsForTheListenerBeforeDeliveringMultipleReceipts() {
        save(first)
        save(second)
        val delivered = mutableListOf<Long>()
        val gate = CompletionReplay { delivered.addAll(replay().map { it.timestamp }) }
        gate.resume()
        assertTrue(delivered.isEmpty())
        gate.firstFrame()
        gate.firstFrame()
        assertEquals(listOf(100L, 200L), delivered)
        acknowledge(first)
        gate.resume()
        assertEquals(listOf(100L, 200L, 200L), delivered)
    }

    @Test fun aDelayedOrDuplicateReplyCannotEraseAnotherPlayOfTheSameTrack() {
        save(first)
        save(second)
        acknowledge(first)
        acknowledge(first)
        assertEquals(listOf(200L), replay().map { it.timestamp })
        acknowledge(second)
        assertTrue(replay().isEmpty())
    }

    @Test fun unansweredReceiptsSurviveRecreationAndReplayOldestFirst() {
        save(second)
        save(first)
        save(first)
        assertEquals(listOf(100L, 200L), replay().map { it.timestamp })
        assertEquals(listOf(100L, 200L), replay().map { it.timestamp })
        assertEquals(50_000L, replay().first().realDuration)
        acknowledge(second)
        assertEquals(100L, replay().single().timestamp)
    }

    @Test fun aSharedTimestampDoesNotJoinDifferentTracks() {
        val other = first.copy(trackId = "other")
        save(first)
        save(other)
        acknowledge(first)
        assertEquals("other", replay().single().trackId)
    }

    @Test fun keyedPlaysCarryTheirOwnFirstCreditOnLiveAndColdDelivery() {
        entries[legacy] = PendingCompletions.encode(first)
        save(second)
        assertEquals(second.timestamp, PendingCompletions.keyedPlay(second).firstCreditMs)
        assertEquals(listOf(null, second.timestamp), replay().map { it.firstCreditMs })
        acknowledge(first)
        acknowledge(first)
        repeat(2) {
            assertEquals(second.timestamp, replay().single().firstCreditMs)
        }
    }

    @Test fun legacyReceiptSurvivesAnotherAckAndCoalescesWithItsOwnCopy() {
        entries[legacy] = """{"trackId":"talk","duration":60000,"fileId":"file","timestamp":100}"""
        save(second)
        acknowledge(second)
        assertNull(replay().single().realDuration)
        save(first)
        assertEquals(50_000L, replay().single().realDuration)
        assertNull(replay().single().firstCreditMs)
        acknowledge(first)
        assertTrue(entries.isEmpty())
    }

    @Test fun aNonStringLegacyValueDoesNotMatchAValidReceipt() {
        entries[legacy] = 123L
        save(first)
        assertEquals(100L, replay().single().timestamp)
        acknowledge(first)
        assertTrue(replay().isEmpty())
        assertEquals(123L, entries[legacy])
    }

    @Test fun malformedEntriesAreIsolatedAndNoUserTokenIsStored() {
        entries[legacy] = "{"
        entries[PendingCompletions.key(first)] = "{}"
        entries["pendingRepeatPlaythroughs"] = "[]"
        entries["terminalAt"] = 125L
        save(second.copy(userToken = "test-only"))
        assertEquals(200L, replay().single().timestamp)
        assertFalse(entries.values.any { it.toString().contains("test-only") })
        acknowledge(second)
        assertEquals(125L, entries["terminalAt"])
        assertEquals("[]", entries["pendingRepeatPlaythroughs"])
    }
}
