package meditofoundation.medito

/** Main-thread service ownership between registration and playAudio. */
internal class PlaybackLaunch {
    private var latestId = 0
    var registered = false
        private set
    private var configuring = false

    // Notification actions are service starts too, even when they return early.
    fun delivered(id: Int) { latestId = id }

    fun register() {
        registered = true
        configuring = true
    }

    fun beginPlayback() { configuring = false }

    fun canFinish(pending: Boolean) = !pending && !configuring

    fun abort(): Int? {
        if (!registered) return null
        registered = false
        configuring = false
        return latestId
    }
}
