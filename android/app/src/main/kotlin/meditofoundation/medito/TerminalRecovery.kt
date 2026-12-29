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

    // Replacing the queue retires the previous play. A rejected prepare
    // leaves its configuration available for the next playAudio attempt.
    fun beginAttempt(trackId: String, fileId: String): () -> Unit {
        playing = null
        val candidate = prepared?.takeIf { it.matches(trackId, fileId) }
        prepared = candidate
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

    fun finish(trackId: String, fileId: String, positionMs: Long): String? {
        // Same guard as SessionCompletionGate.minCompletedPositionMs in Dart.
        if (positionMs <= 5_000L) return null
        val session = playing?.takeIf { it.matches(trackId, fileId) } ?: return null
        playing = null
        return session.id
    }
}
