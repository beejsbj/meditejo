package meditofoundation.medito

import java.io.IOException
import org.junit.Assert.assertEquals
import org.junit.Test

class PauseMapFailureTest {
    @Test fun extractorDetailsStayOutOfTheLogAndChannelMessage() {
        for (detail in listOf("https://example.test/audio?token=fixture", "failed at ?token=fixture")) {
            assertEquals("Analysis failed: IOException", analysisFailure(IOException(detail)))
        }
    }
}
