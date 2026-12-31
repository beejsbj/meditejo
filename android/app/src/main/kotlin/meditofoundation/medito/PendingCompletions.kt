package meditofoundation.medito

import meditofoundation.medito.pigeon.CompletionData
import org.json.JSONException
import org.json.JSONObject

/** One preferences entry per ordinary listening receipt. Independent keys let
 * service and activity callbacks acknowledge in either order, without a
 * read-modify-write of a shared list. Repeat playthroughs use a separate path.
 */
internal object PendingCompletions {
    private const val PREFIX = "pendingCompletion:"

    // Same identity as stats_updater.dart's _completionId for a normal play.
    fun key(data: CompletionData) = "$PREFIX${data.timestamp}:${data.trackId}"

    // A keyed normal play is its own first credit. Leave this absent on
    // lastCompletedTrack: only that old writer could already have recorded
    // a session without a receipt. The key carries the time on disk.
    fun keyedPlay(data: CompletionData) = data.copy(firstCreditMs = data.timestamp)

    fun encode(data: CompletionData): String = JSONObject().apply {
        put("trackId", data.trackId)
        put("duration", data.duration)
        put("fileId", data.fileId)
        put("guideId", data.guideId)
        put("timestamp", data.timestamp)
        data.realDuration?.let { put("realDuration", it) }
    }.toString()

    private fun decode(raw: Any?): CompletionData? {
        if (raw !is String) return null
        return try {
            val json = JSONObject(raw)
            CompletionData(
                trackId = json.getString("trackId"),
                duration = json.getLong("duration"),
                fileId = json.getString("fileId"),
                guideId = json.optString("guideId", "None"),
                timestamp = json.getLong("timestamp"),
                realDuration = if (json.has("realDuration")) json.getLong("realDuration") else null,
            )
        } catch (_: JSONException) {
            // A damaged entry must not prevent other sessions from replaying.
            null
        }
    }

    fun read(entries: Map<String, *>, legacyKey: String): List<CompletionData> {
        val pending = mutableMapOf<String, CompletionData>()
        decode(entries[legacyKey])?.let { pending[key(it)] = it }
        for ((name, raw) in entries) {
            if (!name.startsWith(PREFIX)) continue
            val receipt = decode(raw) ?: continue
            if (name != key(receipt)) continue
            // Coalesce duplicate keys using the richer data but retain
            // the legacy origin for Dart's history repair.
            pending[name] = if (name in pending) receipt else keyedPlay(receipt)
        }
        return pending.values.sortedBy { it.timestamp }
    }

    // An older version may have left one receipt under the original key.
    // Never clear it in response to an unrelated acknowledgement.
    fun matchesLegacy(raw: Any?, receipt: CompletionData): Boolean =
        decode(raw)?.let { key(it) == key(receipt) } == true
}

/** Activity callbacks run on the main thread. Resume can precede Dart setup. */
internal class CompletionReplay(private val drain: () -> Unit) {
    private var ready = false

    fun firstFrame() {
        if (ready) return
        ready = true
        drain()
    }

    fun resume() {
        if (ready) drain()
    }
}
