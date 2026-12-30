package meditofoundation.medito

/** Main-thread service ownership between registration and playAudio. */
internal class PlaybackLaunch {
    private var latestId = 0
    var registered = false
        private set
    private var configuring: Any? = null
    private var retired = false
    private var resumeMs = 0L
    private var started = false
    private var resumed = false
    private var onReady: (() -> Unit)? = null

    // Notification actions are service starts too, even when they return early.
    fun delivered(id: Int) { latestId = id }

    // Android can assign an ID before dispatching its notification action.
    // Keep retiring those deliveries until a new playback request arrives.
    fun retireAction(requested: Boolean) = retired && !requested

    fun register(): Any {
        resumeMs = 0L
        resumed = false
        started = false
        onReady = null
        retired = false
        registered = true
        return Any().also { configuring = it }
    }

    // A posted watchdog can be behind an overdue Play on the same looper.
    fun canAccept(nowMs: Long, deadlineMs: Long) =
        registered && configuring != null && nowMs < deadlineMs

    // Configuration already carries the position Dart will seek to after
    // playAudio replies. Keep the watchdog and the sample/transport guard
    // until that seek is applied, even when READY wins the race.
    fun expectResume(positionMs: Long) {
        if (configuring != null && onReady == null) resumeMs = positionMs.coerceAtLeast(0L)
    }

    // Only the current player's length can map a bookmark to the
    // recording or its tail. A catalog estimate cannot authorize a seek.
    fun resumeReady(ready: Boolean, durationMs: Long, seekable: Boolean) =
        registered && onReady != null && resumeMs > 0L && ready && durationMs > 0L && seekable

    fun canResume(positionMs: Long, pending: Boolean) =
        !pending && onReady != null && resumeMs > 0L && resumeMs == positionMs

    fun resumeApplied() {
        resumed = resumeMs > 0L
        resumeMs = 0L
        configuring = null
    }

    fun beginPlayback(start: (() -> Unit)? = null) {
        if (resumeMs == 0L) configuring = null
        onReady = start
    }

    // Only the first READY may choose between narration and countdown.
    // A transient IDLE (for example rebuilding Repeat) is not a new start.
    fun playerReady(pending: Boolean) {
        if (!canUseQueue(pending)) return
        val start = onReady ?: return
        onReady = null
        start()
    }

    // READY, a countdown and a successful seek alone are insufficient.
    // Remember actual narration (or Resume into silence) through a pause
    // or a seek that re-enters BUFFERING before the next position poll.
    fun playbackStarted(pending: Boolean, silence: Boolean = false) {
        if ((!silence || resumed) && canControl(pending)) started = true
    }

    fun canSavePosition(pending: Boolean) = started && canControl(pending)

    fun stopPlayback() {
        resumed = false
        started = false
        onReady = null
    }

    fun canControl(pending: Boolean) = registered && canUseQueue(pending) && onReady == null

    // READY may still have no duration. An estimate cannot turn a saved
    // listening range into credit for a longer recording.
    fun canCredit(pending: Boolean, durationMs: Long) = canControl(pending) && durationMs > 0L

    fun canUseQueue(pending: Boolean) = !pending && configuring == null

    // A notification tap can be delivered after registration or even after
    // a replacement starts. The start ID orders deliveries, not playbacks.
    fun acceptsAction(pending: Boolean, owner: String?, deliveredOwner: String?) =
        canControl(pending) && owner != null && owner == deliveredOwner

    fun shouldExpire(owner: Any, pending: Boolean) = !pending && configuring === owner

    fun abort(): Int? {
        if (!registered) return null
        registered = false
        onReady = null
        retired = true
        configuring = null
        return latestId
    }
}
