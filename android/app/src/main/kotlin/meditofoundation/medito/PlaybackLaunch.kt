package meditofoundation.medito

/** Main-thread service ownership between registration and playAudio. */
internal class PlaybackLaunch {
    private var latestId = 0
    var registered = false
        private set
    private var configuring: Any? = null
    private var retired = false

    // Notification actions are service starts too, even when they return early.
    fun delivered(id: Int) { latestId = id }

    // Android can assign an ID before dispatching its notification action.
    // Keep retiring those deliveries until a new playback request arrives.
    fun retireAction(requested: Boolean) = retired && !requested

    fun register(): Any {
        retired = false
        registered = true
        return Any().also { configuring = it }
    }

    // A posted watchdog can be behind an overdue Play on the same looper.
    fun canAccept(nowMs: Long, deadlineMs: Long) =
        registered && configuring != null && nowMs < deadlineMs

    fun beginPlayback() { configuring = null }

    fun canUseQueue(pending: Boolean) = !pending && configuring == null

    // A notification tap can be delivered after registration or even after
    // a replacement starts. The start ID orders deliveries, not playbacks.
    fun acceptsAction(pending: Boolean, owner: String?, deliveredOwner: String?) =
        registered && canUseQueue(pending) && owner != null && owner == deliveredOwner

    fun shouldExpire(owner: Any, pending: Boolean) = !pending && configuring === owner

    fun abort(): Int? {
        if (!registered) return null
        registered = false
        retired = true
        configuring = null
        return latestId
    }
}
