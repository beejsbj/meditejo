package meditofoundation.medito

/** Main-thread service ownership between registration and playAudio. */
internal class PlaybackLaunch {
    private var latestId = 0
    var registered = false
        private set
    private var configuring = false
    private var retired = false

    // Notification actions are service starts too, even when they return early.
    fun delivered(id: Int) { latestId = id }

    // Android can assign an ID before dispatching its notification action.
    // Keep retiring those deliveries until a new playback request arrives.
    fun retireAction(requested: Boolean) = retired && !requested

    fun register() {
        retired = false
        registered = true
        configuring = true
    }

    fun beginPlayback() { configuring = false }

    fun canFinish(pending: Boolean) = !pending && !configuring

    fun abort(): Int? {
        if (!registered) return null
        registered = false
        retired = true
        configuring = false
        return latestId
    }
}
