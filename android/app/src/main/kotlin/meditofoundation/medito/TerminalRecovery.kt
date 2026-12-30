package meditofoundation.medito

/**
 * A cue configuration prepares the next play. Keep it separate from the
 * current one until the player accepts it, even for a same-file retry.
 * Only the service's true end calls [finish], never a credit or a loop.
 */
internal class TerminalRecovery {
    private data class Session(val id: String, val trackId: String, val fileId: String) {
        fun matches(track: String, file: String) = trackId == track && fileId == file
    }

    private var prepared: Session? = null
    private var playing: Session? = null

    fun configure(args: Map<*, *>) {
        if (args["update"] == true) return
        val id = args["endScreenId"] as? String
        val track = args["trackId"] as? String
        val file = args["fileId"] as? String
        prepared = if (id.isNullOrEmpty() || track == null || file == null) null
            else Session(id, track, file)
    }

    // A successful playAudio can lose its reply. A retry of that exact
    // request acknowledges the running queue without preparing it again.
    fun alreadyAccepted(trackId: String, fileId: String, id: String?): Boolean =
        id != null && prepared == null && playing == Session(id, trackId, fileId)

    // A rejected prepare keeps its configuration available. An old call,
    // including a retry for the very same file, cannot claim a new one.
    fun beginAttempt(trackId: String, fileId: String, id: String?): (() -> Unit)? {
        val candidate = prepared
        if (candidate?.id != id || (candidate != null && !candidate.matches(trackId, fileId))) return null
        playing = null
        return {
            if (candidate != null && prepared === candidate) {
                playing = candidate
                prepared = null
            }
        }
    }

    fun stop() {
        prepared = null
        playing = null
    }

    fun finish(
        trackId: String,
        fileId: String,
        positionMs: Long,
        id: String?,
        saveTerminal: (String) -> Unit = {},
    ): String? {
        val session = playing?.takeIf { it.id == id && it.matches(trackId, fileId) } ?: return null
        playing = null
        // Short clips still need an owned transport update. Only recovery
        // shares SessionCompletionGate.minCompletedPositionMs with Dart.
        if (positionMs > 5_000L) saveTerminal(session.id)
        return session.id
    }
}
