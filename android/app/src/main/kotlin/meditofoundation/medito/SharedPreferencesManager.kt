package meditofoundation.medito

import meditofoundation.medito.pigeon.CompletionData
import android.content.Context
import android.content.SharedPreferences
import android.util.Log
import org.json.JSONArray
import org.json.JSONException
import org.json.JSONObject

object SharedPreferencesManager {
    private const val PREFS_NAME = "MeditoAudioPrefs"
    private const val KEY_LAST_COMPLETED_TRACK = "lastCompletedTrack"
    private const val KEY_PENDING_REPEATS = "pendingRepeatPlaythroughs"
    private const val TAG = "SharedPreferencesManager"
    private const val KEY_TERMINAL_SESSION = "terminalSession"
    private const val KEY_TERMINAL_AT = "terminalAt"

    // One bounded slot, independent of listening receipts and their ACKs.
    // Commit both fields before notifying Dart or stopping the service.
    fun saveTerminal(context: Context, sessionId: String, timestamp: Long) {
        val saved = commitTerminal {
            context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                .edit()
                .putString(KEY_TERMINAL_SESSION, sessionId)
                .putLong(KEY_TERMINAL_AT, timestamp)
                .commit()
        }
        if (!saved) Log.w(TAG, "Could not persist the session end")
    }

    private var terminalGeneration = 0L

    // A failed commit can still update the cache and notify observers.
    // Retry once with a fresh editor unless a newer end took the slot.
    @Synchronized
    internal fun commitTerminal(write: () -> Boolean): Boolean {
        val generation = ++terminalGeneration
        repeat(2) {
            try {
                if (write()) return true
            } catch (_: Exception) {
                // Storage failures must not prevent live teardown.
            }
            if (generation != terminalGeneration) return false
        }
        return false
    }

    // A replacement engine may be on Home before the service finishes.
    // Listen to the committed session slot independently of the service's
    // original playback client. The returned closure retains the weak listener.
    fun observeTerminal(context: Context, changed: () -> Unit): () -> Unit {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val listener = SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
            if (key == KEY_TERMINAL_SESSION) changed()
        }
        prefs.registerOnSharedPreferenceChangeListener(listener)
        return { prefs.unregisterOnSharedPreferenceChangeListener(listener) }
    }

    // The matching Dart record is consumed once. Keep the evidence until
    // overwritten so a lost method-channel reply can be retried safely.
    fun terminalTime(context: Context, sessionId: String): Long? {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        if (prefs.getString(KEY_TERMINAL_SESSION, null) != sessionId) return null
        return prefs.getLong(KEY_TERMINAL_AT, 0L).takeIf { it > 0 }
    }

    fun saveCompletionData(context: Context, completionData: CompletionData): Boolean {
        return try {
            val jsonData = JSONObject().apply {
                put("trackId", completionData.trackId)
                put("duration", completionData.duration)
                put("fileId", completionData.fileId)
                put("guideId", completionData.guideId)
                put("timestamp", completionData.timestamp)
                completionData.realDuration?.let { put("realDuration", it) }
            }

            context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                .edit()
                .putString(KEY_LAST_COMPLETED_TRACK, jsonData.toString())
                .apply()
            true
        } catch (e: JSONException) {
            Log.e(TAG, "Error saving completion data: ${e.message}")
            false
        }
    }

    fun getCompletionData(context: Context): CompletionData? {
        val completionString = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .getString(KEY_LAST_COMPLETED_TRACK, null)

        return try {
            completionString?.let {
                val json = JSONObject(it)
                if (json.has("trackId") && json.has("duration") && json.has("fileId") && json.has("timestamp")) {
                    CompletionData(
                        trackId = json.getString("trackId"),
                        duration = json.getLong("duration"),
                        fileId = json.getString("fileId"),
                        guideId = json.optString("guideId", "None"),
                        timestamp = json.getLong("timestamp"),
                        realDuration = realDurationOf(json),
                    )
                } else {
                    Log.w(TAG, "Missing required fields in stored completion data")
                    null
                }
            }
        } catch (e: JSONException) {
            Log.e(TAG, "Error parsing completion data: ${e.message}")
            null
        }
    }

    fun clearCompletionData(context: Context) {
        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .remove(KEY_LAST_COMPLETED_TRACK)
            .apply()
    }

    // Repeat play-throughs not yet acknowledged by Dart. A list (not a single
    // slot like the completion) because repeat forever can finish several
    // loops while the engine is unavailable. Keyed by timestamp.
    @Synchronized
    fun addPendingRepeat(context: Context, completionData: CompletionData) {
        val pending = readPendingRepeats(context)
        pending.put(JSONObject().apply {
            put("trackId", completionData.trackId)
            put("duration", completionData.duration)
            put("fileId", completionData.fileId)
            put("guideId", completionData.guideId)
            put("timestamp", completionData.timestamp)
            completionData.realDuration?.let { put("realDuration", it) }
        })
        writePendingRepeats(context, pending)
    }

    @Synchronized
    fun getPendingRepeats(context: Context): List<CompletionData> {
        val pending = readPendingRepeats(context)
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
            .getString(KEY_PENDING_REPEATS, null) ?: return JSONArray()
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