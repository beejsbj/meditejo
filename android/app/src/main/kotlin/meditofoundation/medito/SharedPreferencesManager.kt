package meditofoundation.medito

import meditofoundation.medito.pigeon.CompletionData
import android.content.Context
import android.util.Log
import org.json.JSONArray
import org.json.JSONException
import org.json.JSONObject

object SharedPreferencesManager {
    private const val PREFS_NAME = "MeditoAudioPrefs"
    private const val KEY_LAST_COMPLETED_TRACK = "lastCompletedTrack"
    private const val KEY_PENDING_REPEATS = "pendingRepeatPlaythroughs"
    private const val TAG = "SharedPreferencesManager"

    fun saveCompletionData(context: Context, completionData: CompletionData): Boolean {
        return try {
            context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                .edit()
                .putString(PendingCompletions.key(completionData), PendingCompletions.encode(completionData))
                .apply()
            true
        } catch (e: JSONException) {
            Log.e(TAG, "Could not encode completion")
            false
        }
    }

    // Snapshot once. A repeat saved while the normal batch is being
    // dispatched belongs to the next replay, along with its normal credit.
    fun pendingPlayback(context: Context): Pair<List<CompletionData>, List<CompletionData>> {
        val entries = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE).all
        val normal = PendingCompletions.read(entries, KEY_LAST_COMPLETED_TRACK)
        return normal to repeats(parseRepeats(entries[KEY_PENDING_REPEATS] as? String))
    }

    fun acknowledgeCompletion(context: Context, receipt: CompletionData) {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val change = prefs.edit().remove(PendingCompletions.key(receipt))
        // Android throws on a type mismatch. A damaged legacy entry must
        // not block a valid receipt's acknowledgement.
        val legacy = try {
            prefs.getString(KEY_LAST_COMPLETED_TRACK, null)
        } catch (_: ClassCastException) {
            null
        }
        if (PendingCompletions.matchesLegacy(legacy, receipt)) change.remove(KEY_LAST_COMPLETED_TRACK)
        change.apply()
    }

    // Repeat play-throughs not yet acknowledged by Dart, keyed by timestamp.
    @Synchronized
    fun addPendingRepeat(context: Context, completionData: CompletionData) {
        val pending = readPendingRepeats(context)
        pending.put(JSONObject().apply {
            put("trackId", completionData.trackId)
            put("duration", completionData.duration)
            put("fileId", completionData.fileId)
            put("guideId", completionData.guideId)
            put("timestamp", completionData.timestamp)
            completionData.firstCreditMs?.let { put("firstCreditMs", it) }
            completionData.realDuration?.let { put("realDuration", it) }
        })
        writePendingRepeats(context, pending)
    }

    private fun repeats(pending: JSONArray): List<CompletionData> {
        return (0 until pending.length()).mapNotNull { i ->
            try {
                val json = pending.getJSONObject(i)
                CompletionData(
                    trackId = json.getString("trackId"),
                    duration = json.getLong("duration"),
                    fileId = json.getString("fileId"),
                    guideId = json.optString("guideId", "None"),
                    timestamp = json.getLong("timestamp"),
                    realDuration = realDurationOf(json),
                    firstCreditMs = if (json.has("firstCreditMs")) json.getLong("firstCreditMs") else null,
                )
            } catch (e: JSONException) {
                Log.e(TAG, "Error parsing pending repeat: ${e.message}")
                null
            }
        }
    }

    @Synchronized
    fun removePendingRepeat(context: Context, completionData: CompletionData) {
        val pending = readPendingRepeats(context)
        val remaining = JSONArray()
        for (i in 0 until pending.length()) {
            val json = pending.optJSONObject(i) ?: continue
            if (json.optLong("timestamp") != completionData.timestamp) remaining.put(json)
        }
        writePendingRepeats(context, remaining)
    }

    // Absent from a completion saved before real time was recorded: Dart then
    // takes the recording's length.
    private fun realDurationOf(json: JSONObject): Long? =
        if (json.has("realDuration")) json.optLong("realDuration") else null

    private fun readPendingRepeats(context: Context): JSONArray {
        val raw = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .getString(KEY_PENDING_REPEATS, null)
        return parseRepeats(raw)
    }

    private fun parseRepeats(raw: String?): JSONArray {
        if (raw == null) return JSONArray()
        return try {
            JSONArray(raw)
        } catch (e: JSONException) {
            Log.e(TAG, "Error parsing pending repeats: ${e.message}")
            JSONArray()
        }
    }

    private fun writePendingRepeats(context: Context, pending: JSONArray) {
        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .putString(KEY_PENDING_REPEATS, pending.toString())
            .apply()
    }
}