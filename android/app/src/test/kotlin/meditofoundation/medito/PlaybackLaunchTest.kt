package meditofoundation.medito

import org.junit.Assert.*
import org.junit.Test

class PlaybackLaunchTest {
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

    @Test fun oldBellTailCannotFinishAPendingOrConfiguringReplacement() {
        val launch = PlaybackLaunch()
        launch.delivered(1)
        launch.register()
        launch.beginPlayback()
        assertTrue(launch.canFinish(pending = false))
        assertFalse(launch.canFinish(pending = true))
        launch.delivered(2)
        launch.register()
        assertFalse(launch.canFinish(pending = false))
        assertTrue(launch.registered)
        launch.beginPlayback()
        assertTrue(launch.canFinish(pending = false))
    }
}
