package meditofoundation.medito

import org.junit.Assert.*
import org.junit.Test

class PlaybackLaunchTest {
    @Test fun stopOnlySavesAfterPlaybackAndNeverReusesThePreviousStart() {
        val launch = PlaybackLaunch()
        launch.register()
        launch.beginPlayback {}
        launch.playbackStarted(false) // callback while still preparing
        launch.playerReady(false)
        launch.playbackStarted(false, silence = true)
        assertFalse(launch.canSavePosition(false)) // no voice on Restart
        launch.playbackStarted(false)
        assertTrue(launch.canSavePosition(false))
        assertFalse(launch.canSavePosition(true))
        launch.register()
        launch.beginPlayback {}
        launch.playerReady(false)
        assertFalse(launch.canSavePosition(false))
        launch.playbackStarted(false)
        launch.stopPlayback() // terminal or previous Stop
        assertFalse(launch.canSavePosition(false))
    }

    @Test fun resumeSeekIsNotPlaybackAndAnAbortCannotFlushIt() {
        val launch = PlaybackLaunch()
        launch.register()
        launch.expectResume(754_000L)
        launch.beginPlayback {}
        launch.playbackStarted(false)
        assertFalse(launch.canSavePosition(false))
        launch.resumeApplied()
        launch.playerReady(false)
        assertFalse(launch.canSavePosition(false))
        launch.playbackStarted(false, silence = true) // a running silent Resume
        assertTrue(launch.canSavePosition(false))
        launch.abort()
        assertFalse(launch.canSavePosition(false))
    }

    @Test fun notificationActionAdvancesTheIdUsedToRetireAFailedSeek() {
        val launch = PlaybackLaunch()
        assertNull(launch.abort())
        launch.delivered(1)
        launch.register()
        launch.beginPlayback()
        launch.delivered(2)
        assertEquals(2, launch.abort())
        assertFalse(launch.registered)
        assertNull(launch.abort())
    }

    @Test fun actionQueuedBeforeAbortRetiresInsteadOfRevivingTheService() {
        val launch = PlaybackLaunch()
        launch.delivered(1)
        launch.register()
        assertEquals(1, launch.abort())
        launch.delivered(2)
        assertTrue(launch.retireAction(requested = false))
        launch.delivered(3)
        assertFalse(launch.retireAction(requested = true))
        launch.register()
        launch.beginPlayback()
        launch.delivered(4)
        assertFalse(launch.retireAction(requested = false))
        assertTrue(launch.canUseQueue(pending = false))
    }

    @Test fun oldQueueCannotBeRebuiltOrFinishedDuringAReplacement() {
        val launch = PlaybackLaunch()
        launch.delivered(1)
        launch.register()
        launch.beginPlayback()
        assertTrue(launch.canUseQueue(pending = false))
        assertFalse(launch.canUseQueue(pending = true))
        launch.delivered(2)
        launch.register()
        assertFalse(launch.canUseQueue(pending = false))
        assertTrue(launch.registered)
        launch.beginPlayback()
        assertTrue(launch.canUseQueue(pending = false))
    }

    @Test fun notificationActionsBelongToExactlyOnePlayback() {
        val launch = PlaybackLaunch()
        launch.delivered(1)
        launch.register()
        launch.beginPlayback()
        assertTrue(launch.acceptsAction(false, "A", "A"))
        assertFalse(launch.acceptsAction(true, "A", "A"))
        launch.delivered(2)
        launch.register()
        launch.delivered(3)
        assertFalse(launch.acceptsAction(false, "A", "A"))
        assertFalse(launch.acceptsAction(false, null, "A"))
        launch.beginPlayback()
        launch.delivered(4)
        assertFalse(launch.acceptsAction(false, "B", "A"))
        assertFalse(launch.acceptsAction(false, "B", null))
        assertTrue(launch.acceptsAction(false, "B", "B"))
        assertEquals(4, launch.abort())
        assertFalse(launch.acceptsAction(false, "B", "B"))
        assertFalse(PlaybackLaunch().acceptsAction(false, null, null))
    }

    @Test fun playDuringBufferingCannotArmTheVoiceBeforeTheCountdown() {
        val launch = PlaybackLaunch()
        launch.register()
        var countdown = false
        var playing = false
        var starts = 0
        launch.beginPlayback { starts++; countdown = true }
        assertTrue(launch.canUseQueue(false))
        if (launch.canControl(false)) playing = true
        assertFalse(launch.acceptsAction(false, "A", "A"))
        launch.playerReady(false)
        assertTrue(countdown)
        assertFalse(playing)
        assertTrue(launch.acceptsAction(false, "A", "A"))
        launch.playerReady(false)
        assertEquals(1, starts)
    }

    @Test fun freshStartExposesControlsOnceAtReadyAndCreditOnlyAtKnownLength() {
        val launch = PlaybackLaunch()
        launch.register()
        var controllers = 0
        launch.beginPlayback { controllers++ }
        assertEquals(0, controllers)
        assertFalse(launch.canCredit(false, 120_000L))
        launch.playerReady(false)
        assertEquals(1, controllers)
        assertFalse(launch.canCredit(false, Long.MIN_VALUE + 1L))
        assertFalse(launch.canCredit(false, 0L))
        launch.playerReady(false)
        assertEquals(1, controllers)
        assertTrue(launch.canCredit(false, 300_000L))
        assertFalse(launch.canCredit(true, 300_000L))
    }

    @Test fun firstReadyCannotExposeZeroWhileTheResumeSeekIsInFlight() {
        val launch = PlaybackLaunch()
        val owner = launch.register()
        launch.expectResume(320_000L)
        var starts = 0
        launch.beginPlayback { starts++ }
        launch.playerReady(false)
        assertEquals(0, starts)
        assertFalse(launch.canUseQueue(false))
        assertFalse(launch.acceptsAction(false, "A", "A"))
        assertTrue(launch.shouldExpire(owner, false))
        assertFalse(launch.canResume(0L, false))
        assertFalse(launch.canResume(320_000L, true))
        assertTrue(launch.canResume(320_000L, false))
        launch.resumeApplied()
        launch.playerReady(false)
        assertEquals(1, starts)
        assertTrue(launch.acceptsAction(false, "A", "A"))
        assertFalse(launch.shouldExpire(owner, false))
    }

    @Test fun resumeRequiresAReadySeekableRecordingWithAKnownLength() {
        val launch = PlaybackLaunch()
        launch.register()
        launch.expectResume(180_000L)
        launch.beginPlayback { fail("unplaced bookmark") }
        launch.playerReady(false)
        assertFalse(launch.resumeReady(false, 300_000L, true))
        assertFalse(launch.resumeReady(true, 300_000L, false))
        assertFalse(launch.resumeReady(true, 0L, true))
        assertFalse(launch.canUseQueue(false))
        assertTrue(launch.resumeReady(true, 300_000L, true))
        launch.abort()
        assertFalse(launch.resumeReady(true, 300_000L, true))
    }

    @Test fun missingSeekExpiresAndCannotReleaseTheNextCountdown() {
        val launch = PlaybackLaunch()
        launch.register()
        launch.expectResume(123L)
        launch.beginPlayback { fail("overdue") }
        launch.abort()
        launch.register()
        launch.expectResume(456L)
        launch.beginPlayback { fail("wrong seek") }
        assertFalse(launch.canResume(123L, false))
        launch.playerReady(false)
        assertTrue(launch.canResume(456L, false))
    }

    @Test fun lateReadyCannotStartStoppedOrReplacedPlayback() {
        val launch = PlaybackLaunch()
        launch.register()
        launch.beginPlayback { fail("stopped") }
        launch.stopPlayback()
        launch.playerReady(false)
        launch.register()
        launch.beginPlayback { fail("replaced") }
        launch.playerReady(true)
        launch.register()
        launch.playerReady(false)
    }

    @Test fun overduePlayCannotDisarmTheQueuedWatchdog() {
        val launch = PlaybackLaunch()
        val owner = launch.register()
        assertTrue(launch.canAccept(9_000L, 10_000L))
        assertFalse(launch.canAccept(10_000L, 10_000L))
        assertFalse(launch.canAccept(12_000L, 10_000L))
        assertTrue(launch.shouldExpire(owner, false))
        launch.abort()
        assertFalse(launch.canAccept(12_000L, 22_000L))
        launch.register()
        assertTrue(launch.canAccept(12_000L, 22_000L))
        launch.beginPlayback()
        assertFalse(launch.canAccept(12_000L, 22_000L))
    }

    @Test fun expiryOnlyRetiresAnAbandonedConfiguration() {
        val launch = PlaybackLaunch()
        launch.delivered(1)
        val abandoned = launch.register()
        assertTrue(launch.shouldExpire(abandoned, pending = false))
        assertFalse(launch.shouldExpire(abandoned, pending = true))
        assertEquals(1, launch.abort())
        assertFalse(launch.shouldExpire(abandoned, pending = false))
        launch.delivered(2)
        val old = launch.register()
        launch.delivered(3)
        val current = launch.register()
        assertFalse(launch.shouldExpire(old, pending = false))
        assertTrue(launch.shouldExpire(current, pending = false))
        launch.beginPlayback()
        assertFalse(launch.shouldExpire(current, pending = false))
        assertTrue(launch.registered)
    }
}
