package meditofoundation.medito

import kotlin.math.ceil
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min
import kotlin.math.sqrt

/**
 * What the Customize sheet asked for. Plain values only, so the same map
 * crosses the `meditejo/cues` channel on both platforms.
 */
internal data class CueConfig(
    val countdownSeconds: Int = 0,
    val startSound: String? = null,
    val endSound: String? = null,
    val intervalSound: String? = null,
    val intervalMinutes: Int = 0,
    val randomWindowMinutes: Int = 0,
    val pulseSound: String? = null,
    val pulseBpm: Double = 60.0,
    val pulseEndBpm: Double = 60.0,
    val pulseRampMinutes: Int = 0,
    val pulseVolume: Double = 1.0,
    val bellVolume: Double = 1.0,
    /**
     * All the silence a guided session adds: after the recording and in its
     * pauses (each up to 60 minutes in the app, so up to 120 here).
     */
    val extendMinutes: Int = 0,
    val isTimer: Boolean = false,
    val durationMs: Long = 0,
    val randomSeed: Long = 0,
    /** Autoplay is on: the session end holds the service for the interlude. */
    val autoplay: Boolean = false,
    val interludeSeconds: Int = 0,
    /** The interval bell is "Halfway": one bell at the midpoint, not every N minutes. */
    val intervalHalfway: Boolean = false,
    /**
     * Where Extend takes its silence mid-recording: the voice pauses at each
     * position for its length. What these do not use of [extendMinutes] is
     * held after the recording, as ever.
     */
    val holds: List<PauseHold> = emptyList(),
    /**
     * Voice (#153): a voice pack's clips, as paths in the order this sit plays
     * them, one at each interval. Dart sends them for a timer sit only.
     */
    val spokenLines: List<String> = emptyList(),
    val spokenVolume: Double = 0.6,
) {
    val countdownMs: Long get() = countdownSeconds.coerceIn(0, 10) * 1000L
    val interludeMs: Long get() = interludeSeconds.coerceIn(0, 30) * 1000L
    val extensionMs: Long get() = extendMinutes.coerceIn(0, MAX_EXTEND_MINUTES) * 60_000L
    /** A voice pack speaks at the intervals: a timer sit only. */
    val hasSpoken: Boolean get() = isTimer && spokenLines.isNotEmpty()
    /** The interval has something to do: a bell to ring, a line to speak, or both. */
    private val fillsInterval: Boolean get() = intervalSound != null || hasSpoken
    /** Every-N-minutes intervals; never alongside the halfway one. */
    val hasInterval: Boolean get() = !intervalHalfway && intervalMinutes > 0 && fillsInterval
    val hasHalfway: Boolean get() = intervalHalfway && fillsInterval
    val hasPulse: Boolean get() = pulseSound != null

    /** A live edit may keep the pack selected with Every set to Off. */
    fun keepsPendingVoice(previous: CueConfig?): Boolean =
        hasSpoken && previous != null && previous.hasSpoken &&
            spokenLines.toSet() == previous.spokenLines.toSet() &&
            ((hasHalfway && previous.hasHalfway) ||
                (hasInterval && previous.hasInterval && intervalMinutes == previous.intervalMinutes &&
                    randomWindowMinutes == previous.randomWindowMinutes && randomSeed == previous.randomSeed))


    companion object {
        /** Silence after the recording plus rest in its pauses, 60 minutes each. */
        const val MAX_EXTEND_MINUTES = 120

        private fun str(v: Any?): String? = (v as? String)?.takeIf { it.isNotBlank() }
        private fun int(v: Any?): Int = (v as? Number)?.toInt() ?: 0
        private fun long(v: Any?): Long = (v as? Number)?.toLong() ?: 0L
        private fun dbl(v: Any?, d: Double): Double = (v as? Number)?.toDouble() ?: d

        fun fromMap(m: Map<*, *>): CueConfig = CueConfig(
            countdownSeconds = int(m["countdownSeconds"]),
            startSound = str(m["startSound"]),
            endSound = str(m["endSound"]),
            intervalSound = str(m["intervalSound"]),
            intervalMinutes = int(m["intervalMinutes"]).coerceIn(0, 60),
            randomWindowMinutes = int(m["randomWindowMinutes"]).coerceIn(0, 60),
            pulseSound = str(m["pulseSound"]),
            pulseBpm = dbl(m["pulseBpm"], 60.0),
            pulseEndBpm = dbl(m["pulseEndBpm"], dbl(m["pulseBpm"], 60.0)),
            pulseRampMinutes = int(m["pulseRampMinutes"]).coerceIn(0, 60),
            pulseVolume = dbl(m["pulseVolume"], 1.0).coerceIn(0.0, 1.0),
            bellVolume = dbl(m["bellVolume"], 1.0).coerceIn(0.0, 1.0),
            extendMinutes = int(m["extendMinutes"]).coerceIn(0, MAX_EXTEND_MINUTES),
            isTimer = m["isTimer"] as? Boolean ?: false,
            durationMs = long(m["durationMs"]),
            randomSeed = long(m["randomSeed"]),
            autoplay = m["autoplay"] as? Boolean ?: false,
            interludeSeconds = int(m["interludeSeconds"]).coerceIn(0, 30),
            intervalHalfway = m["intervalHalfway"] as? Boolean ?: false,
            holds = PauseHold.listFrom(m["holds"]),
            spokenLines = (m["spokenLines"] as? List<*>).orEmpty().mapNotNull { (it as? String)?.takeIf(String::isNotBlank) },
            spokenVolume = dbl(m["spokenVolume"], 0.6).coerceIn(0.0, 1.0),
        )
    }
}

/** A hold the voice takes when playback reaches [atMs] of the recording. */
internal data class PauseHold(val atMs: Long, val holdMs: Long) {
    companion object {
        fun listFrom(v: Any?): List<PauseHold> = (v as? List<*>).orEmpty().mapNotNull { item ->
            val m = item as? Map<*, *> ?: return@mapNotNull null
            val at = (m["atMs"] as? Number)?.toLong() ?: return@mapNotNull null
            val hold = (m["holdMs"] as? Number)?.toLong() ?: return@mapNotNull null
            if (at < 0 || hold <= 0) null else PauseHold(at, hold.coerceAtMost(ExtendedTimeline.MAX_HOLD_MS))
        }
    }
}

/**
 * Pure cue maths. Every time is milliseconds of session time: it starts at
 * zero when the meditation starts (after the countdown), advances with
 * playback in real time (so it is frozen by pause and buffering) and follows
 * a seek by the media distance divided by speed.
 */
internal object CueMath {
    const val MIN_BPM = 20.0
    const val MAX_BPM = 120.0

    /** A beat or bell this late is dropped, never played in a burst. */
    const val PULSE_LATE_TOLERANCE_MS = 400.0
    const val INTERVAL_LATE_TOLERANCE_MS = 1500.0

    /** Heard media this size or smaller between samples counts as listening. */
    const val LISTENING_MAX_STEP_MS = 5000L
    const val LISTENING_THRESHOLD = 0.9

    // ---- Pulse -------------------------------------------------------

    private fun clampBpm(v: Double) = v.coerceIn(MIN_BPM, MAX_BPM)

    /** BPM at session time [tMs]: linear start to end over the ramp, then constant. */
    fun bpmAt(tMs: Double, startBpm: Double, endBpm: Double, rampMinutes: Int): Double {
        val b0 = clampBpm(startBpm)
        val b1 = clampBpm(endBpm)
        val ramp = rampMinutes * 60_000.0
        if (ramp <= 0 || tMs >= ramp) return if (ramp <= 0) b0 else b1
        if (tMs <= 0) return b0
        return b0 + (b1 - b0) * (tMs / ramp)
    }

    /** Beats elapsed at session time [tMs], the integral of BPM / 60 over time. */
    fun pulsePhase(tMs: Double, startBpm: Double, endBpm: Double, rampMinutes: Int): Double {
        if (tMs <= 0) return 0.0
        val b0 = clampBpm(startBpm)
        val b1 = clampBpm(endBpm)
        val ramp = rampMinutes * 60_000.0
        if (ramp <= 0) return b0 * tMs / 60_000.0
        val tr = min(tMs, ramp)
        // beats = (b0*t + (b1-b0)*t^2/(2*ramp)) / 60000 for t in ms
        var beats = (b0 * tr + (b1 - b0) * tr * tr / (2 * ramp)) / 60_000.0
        if (tMs > ramp) beats += b1 * (tMs - ramp) / 60_000.0
        return beats
    }

    /** Session time of beat number [n] (beat 0 is at 0), the analytical inverse of [pulsePhase]. */
    fun beatTime(n: Long, startBpm: Double, endBpm: Double, rampMinutes: Int): Double {
        if (n <= 0) return 0.0
        val b0 = clampBpm(startBpm)
        val b1 = clampBpm(endBpm)
        val ramp = rampMinutes * 60_000.0
        if (ramp <= 0) return n * 60_000.0 / b0
        val rampBeats = pulsePhase(ramp, b0, b1, rampMinutes)
        if (n >= rampBeats) return ramp + (n - rampBeats) * 60_000.0 / b1
        // (b1-b0)/(2*ramp) * t^2 + b0 * t = n * 60000; stable root of the quadratic.
        val a = (b1 - b0) / (2 * ramp)
        val c = n * 60_000.0
        if (kotlin.math.abs(a) < 1e-15) return c / b0
        return 2 * c / (b0 + sqrt(b0 * b0 + 4 * a * c))
    }

    /** Number of the first beat strictly after [tMs]. */
    fun firstBeatAfter(tMs: Double, startBpm: Double, endBpm: Double, rampMinutes: Int): Long {
        if (tMs < 0) return 0
        var n = floor(pulsePhase(tMs, startBpm, endBpm, rampMinutes) + 1e-9).toLong() + 1
        // Guard the rounding either side of the analytical inverse.
        while (n > 0 && beatTime(n - 1, startBpm, endBpm, rampMinutes) > tMs) n--
        while (beatTime(n, startBpm, endBpm, rampMinutes) <= tMs) n++
        return n
    }

    // ---- Interval gaps -------------------------------------------------

    private fun mix64(x: Long): Long {
        var z = x + -0x61c8864680b583ebL
        z = (z xor (z ushr 30)) * -0x40a7b892e31b1a47L
        z = (z xor (z ushr 27)) * -0x6b2fb644ecceee15L
        return z xor (z ushr 31)
    }

    /** Uniform in [0, 1), the same for the same seed and index on every call. */
    fun unit(seed: Long, index: Long): Double =
        (mix64(seed * 31 + index * -0x61c8864680b583ebL) ushr 11) / 9007199254740992.0

    /** Gap before cue number [index] (1-based): uniform [max(1, I - W), I + W] minutes. */
    fun gapMs(intervalMinutes: Int, windowMinutes: Int, seed: Long, index: Long): Long {
        val lo = max(1, intervalMinutes - windowMinutes) * 60_000.0
        val hi = (intervalMinutes + windowMinutes) * 60_000.0
        if (windowMinutes <= 0 || hi <= lo) return (intervalMinutes * 60_000.0).toLong()
        return (lo + unit(seed, index) * (hi - lo)).toLong()
    }

    /** Session time of interval cue [index] (1-based); the running sum of the gaps. */
    fun intervalTime(intervalMinutes: Int, windowMinutes: Int, seed: Long, index: Long): Long {
        if (windowMinutes <= 0) return intervalMinutes * 60_000L * index
        var t = 0L
        for (i in 1..index) t += gapMs(intervalMinutes, windowMinutes, seed, i)
        return t
    }

    /** Index of the first interval cue strictly after [tMs]. */
    fun firstIntervalAfter(tMs: Double, intervalMinutes: Int, windowMinutes: Int, seed: Long): Long {
        if (intervalMinutes <= 0) return Long.MAX_VALUE
        if (windowMinutes <= 0) return floor(max(tMs, 0.0) / (intervalMinutes * 60_000.0)).toLong() + 1
        var t = 0L
        var i = 0L
        while (t <= tMs) { i++; t += gapMs(intervalMinutes, windowMinutes, seed, i) }
        return i
    }

    // ---- End rules -----------------------------------------------------

    /**
     * A cue at [deadlineMs] rings only when it falls inside the session. The
     * end boundary itself is excluded, and an unknown end ([endMs] null) never
     * excludes anything.
     */
    fun insideSession(deadlineMs: Double, endMs: Double?): Boolean = endMs == null || deadlineMs < endMs

    // ---- Voice (#153) ----------------------------------------------------
    // Dart's reference: CueSchedule (spokenLead, spokenQuietBeforeEnd).

    /** A line comes this long after its interval bell, as the bell fades. */
    const val SPOKEN_LEAD_MS = 4000.0

    /** No line starts this close to the end: the last minute is quiet. */
    const val SPOKEN_QUIET_END_MS = 60_000.0

    /** A line this late (the phone was slow to wake) is dropped, never bunched with the next. */
    const val SPOKEN_LATE_TOLERANCE_MS = 3000.0

    /** Session time of the line that follows an interval at [intervalMs]: after the bell when it rang. */
    fun spokenAt(intervalMs: Double, bellRang: Boolean): Double =
        intervalMs + if (bellRang) SPOKEN_LEAD_MS else 0.0

    /** Without a bell there is no new lead time from a delayed Halfway tick. */
    fun halfwayVoiceBase(now: Double, end: Double?, rang: Boolean): Double =
        if (rang) now else halfwayMs(end) ?: now

    /** A bell exactly one minute from the end has no room for its line. */
    fun lastSpokenSlot(nextIntervalMs: Double, bell: Boolean, endMs: Double?): Boolean =
        endMs != null && spokenAt(nextIntervalMs, bell) > endMs - SPOKEN_QUIET_END_MS

    /** A pending Voice wake is relative to the live playhead, even when
     * an earlier beat, hold or bell was armed on the tick-entry clock. */
    fun nextCueWait(next: Double, tick: Double, voice: Double, now: Double): Double =
        minOf(next - tick, voice - now)

    /** Never sleep through the final eligible instant of a loading line. */
    fun nextSpokenPoll(due: Double, now: Double, end: Double?): Double {
        val cutoff = end?.minus(SPOKEN_QUIET_END_MS) ?: Double.MAX_VALUE
        val deadline = minOf(due + SPOKEN_LATE_TOLERANCE_MS, cutoff)
        return if (now < deadline) minOf(now + 100.0, deadline) else Double.MAX_VALUE
    }

    /** A late tick may still start a line if the full quiet minute remains at playback time. */
    fun spokenAllowed(dueMs: Double, sessionMs: Double, endMs: Double?): Boolean =
        sessionMs - dueMs in 0.0..SPOKEN_LATE_TOLERANCE_MS &&
            (endMs == null || sessionMs <= endMs - SPOKEN_QUIET_END_MS)

    /**
     * Index of the next line to speak: the first at or after [from] in [lines]
     * not yet [played] this sit, or -1 when every line has been spoken. A
     * reshuffled list (a mid-sit edit) still repeats nothing.
     */
    fun nextSpoken(lines: List<String>, played: Set<String>, from: Int): Int {
        for (i in from.coerceAtLeast(0) until lines.size) if (lines[i] !in played) return i
        return -1
    }

    /**
     * Session time of the halfway bell: half of the session end, which already
     * includes the extension and follows speed. Null when the end is unknown.
     */
    fun halfwayMs(endMs: Double?): Double? = endMs?.takeIf { it > 0 }?.let { it / 2 }

    /** Session time at which a session ends once its extension is under way. */
    fun extensionEndMs(extensionStartSessionMs: Double, extensionMs: Long): Double =
        extensionStartSessionMs + extensionMs

    /**
     * Session time left in the voice, from media position and speed. Null for
     * an endless or unknown-length track. Later items in a repeat playlist add
     * their full length.
     */
    fun remainingSessionMs(
        positionMs: Long,
        durationMs: Long,
        speed: Double,
        itemsAfterCurrent: Int,
        endless: Boolean,
        extensionMs: Long,
    ): Double? {
        if (endless || durationMs <= 0) return null
        val media = max(0L, durationMs - positionMs) + durationMs * itemsAfterCurrent
        return media / max(speed, 0.05) + extensionMs
    }

    /** Session time after a media-position change, at the speed in force. */
    fun advance(sessionMs: Double, fromPositionMs: Long, toPositionMs: Long, speed: Double): Double =
        sessionMs + (toPositionMs - fromPositionMs) / max(speed, 0.05)

    /** Whether a position jump is a seek rather than playback, given real time passed. */
    fun isSeek(deltaPositionMs: Long, realElapsedMs: Long, speed: Double): Boolean =
        deltaPositionMs < -50 || deltaPositionMs > realElapsedMs * max(speed, 0.05) + 1500

    fun shouldRingStart(positionMs: Long): Boolean = positionMs < 2000

    /**
     * Whether a session that reached its end counts in the stats. A timer
     * counts at its natural end. A recording counts only when 90% of it was
     * really heard: opening or seeking never completes a session, so a
     * finished extension does not either: [extensionFinished] is taken so the
     * rule visibly ignores it.
     */
    @Suppress("UNUSED_PARAMETER")
    fun earnsCompletion(isTimer: Boolean, heardEnough: Boolean, extensionFinished: Boolean): Boolean =
        isTimer || heardEnough

    /**
     * Whether a further pass of a looped recording, after the session was
     * earned, adds its minutes. Each pass must be 90% heard on its own (the
     * listening record starts fresh with every pass), so seeking to the end
     * of the loop does not count a full repeat. A timer's pass counts at its
     * natural end, as its first one did.
     */
    fun earnsRepeat(isTimer: Boolean, heardPassEnough: Boolean): Boolean =
        isTimer || heardPassEnough

    /**
     * Real time for the stats: the recording length at the speeds it was
     * heard at. Not a clock reading: the [durationMs] length is scaled by the
     * mix of speeds playback used ([playedRealMs] over [playedMediaMs]), so a
     * 60-minute talk heard at 2x is 30 minutes. Pauses and seeks are not
     * playback and do not change the mix. Nothing played yet (a completion
     * straight after a resume) takes the [speed] in force. A timer is never
     * sped up: its real time is its length.
     */
    fun realDurationMs(
        durationMs: Long,
        playedMediaMs: Double,
        playedRealMs: Double,
        speed: Double,
        isTimer: Boolean = false,
    ): Long {
        if (durationMs <= 0 || isTimer) return max(0L, durationMs)
        val ratio = if (playedMediaMs > 0.0 && playedRealMs > 0.0) playedRealMs / playedMediaMs
        else 1.0 / max(speed, 0.05)
        return Math.round(durationMs * ratio)
    }

    /**
     * Real time a whole session took, for "your time": the recording at the
     * speeds it was heard at ([recordingRealMs], see [realDurationMs]), plus
     * what no speed shortens: the silence sat in ([silenceMs]: Extend and
     * the ending bell's own) and the countdown before the start.
     */
    fun sessionRealMs(recordingRealMs: Long, silenceMs: Long, countdownMs: Long): Long =
        max(0L, recordingRealMs) + max(0L, silenceMs) + max(0L, countdownMs)
}

/**
 * The one halfway bell: pending until crossed, re-armed by a seek. The
 * midpoint is read from the session end on every poll, so a speed change moves it.
 */
internal class HalfwayCue {
    var pending = false
        private set

    fun arm() { pending = true }
    fun disarm() { pending = false }

    /** Session time it is due at, or null (not pending, or end unknown). For scheduling the next tick. */
    fun dueAt(endMs: Double?): Double? = if (pending) CueMath.halfwayMs(endMs) else null

    /**
     * True when it should ring now. Once the midpoint is crossed it is consumed,
     * and rings only if it is on time and inside the session. An unknown end
     * leaves it pending.
     */
    fun poll(sessionMs: Double, endMs: Double?): Boolean {
        val due = dueAt(endMs) ?: return false
        if (sessionMs < due) return false
        pending = false
        return sessionMs - due <= CueMath.INTERVAL_LATE_TOLERANCE_MS && CueMath.insideSession(due, endMs)
    }
}

/**
 * What the engine does around [HalfwayCue]: re-arm when the cues are re-armed
 * (a seek, a settings change, the extension starting), and say when to look
 * again. Kept out of the engine so it can be tested without a player.
 */
internal class HalfwayBell {
    private val cue = HalfwayCue()
    val pending: Boolean get() = cue.pending

    fun disarm() = cue.disarm()

    /**
     * Arms the bell for a session now at [sessionMs] with [endMs] to go. A bell
     * that is still pending stays pending, so a re-arm between ticks cannot use
     * up a bell that has not rung yet ([fire] still consumes a late one
     * silently). A bell that has rung rings again only if the session is back
     * before the midpoint (a seek back, or a longer extension that moves it
     * ahead): re-arming within the late tolerance after it rang must not ring
     * it twice. An unknown end arms it, to be judged once the end is known.
     */
    fun rearm(enabled: Boolean, sessionMs: Double, endMs: Double?) {
        if (!enabled) { cue.disarm(); return }
        if (cue.pending) return
        val due = CueMath.halfwayMs(endMs)
        if (due == null || sessionMs < due) cue.arm()
    }

    /** True when the bell should ring now. */
    fun fire(sessionMs: Double, endMs: Double?): Boolean = cue.poll(sessionMs, endMs)

    /**
     * Session time to look again at: the midpoint while pending, a second on
     * while pending with no known end yet (a stream whose length arrives late),
     * and never ([Double.MAX_VALUE]) when nothing is pending.
     */
    fun nextCheckMs(sessionMs: Double, endMs: Double?): Double =
        if (!cue.pending) Double.MAX_VALUE else cue.dueAt(endMs) ?: (sessionMs + 1000.0)
}

/**
 * Real listening. Counts each stretch of the media once, only when playback
 * walked through it in small steps: a seek (forward or back) is never listening,
 * and hearing a stretch again adds nothing.
 */
internal class ListeningTracker(private val maxStepMs: Long = CueMath.LISTENING_MAX_STEP_MS) {
    private val ranges = ArrayList<LongArray>() // merged, sorted [start, end)
    private var last = -1L

    // The mix of speeds this pass was heard at: media walked through by
    // playback, and that media over the speed each step played at. Only their
    // ratio is used, to give the recording length at the speeds it was heard
    // at; a stretch heard again just weighs its speed in again.
    var playedMediaMs = 0.0
        private set
    var playedRealMs = 0.0
        private set

    fun reset() { ranges.clear(); last = -1L; playedMediaMs = 0.0; playedRealMs = 0.0 }

    fun snapshot(): List<List<Long>> = ranges.map { listOf(it[0], it[1]) }

    fun restore(saved: List<List<Long>>, playedMediaMs: Double = 0.0, playedRealMs: Double = 0.0) {
        reset()
        saved.forEach { if (it.size == 2 && it[0] >= 0 && it[1] > it[0]) add(it[0], it[1]) }
        // Both or neither: a ratio from one alone would be nonsense.
        if (playedMediaMs > 0.0 && playedRealMs > 0.0 && playedMediaMs.isFinite() && playedRealMs.isFinite()) {
            this.playedMediaMs = playedMediaMs
            this.playedRealMs = playedRealMs
        }
    }

    /** Rebase after a seek or a pause: the next step starts here. */
    fun rebase(positionMs: Long) { last = positionMs }

    fun markNotPlaying() { last = -1L }

    /** A new pass of a looped recording: nothing heard yet, playback at the start. */
    fun startPass() { ranges.clear(); last = 0L; playedMediaMs = 0.0; playedRealMs = 0.0 }

    /**
     * [speed] widens the largest step in proportion, so a sped-up talk keeps
     * the same margin for a late or skipped sample as one at 1x. Slower
     * playback keeps the 1x limit.
     *
     * A step through silence (an Extend hold or the tail, [voice] false)
     * counts as heard but stays out of the speed mix, which is the voice's:
     * silence is added to the real time whole, see [CueMath.sessionRealMs].
     */
    fun sample(positionMs: Long, playing: Boolean, speed: Double = 1.0, voice: Boolean = true) {
        if (!playing || positionMs < 0) { last = -1L; return }
        val from = last
        last = positionMs
        if (from < 0) return
        val step = positionMs - from
        if (step <= 0 || step > (maxStepMs * max(speed, 1.0)).toLong()) return
        add(from, positionMs)
        if (!voice) return
        playedMediaMs += step
        playedRealMs += step / max(speed, 0.05)
    }

    /** Real time a [durationMs] play-through takes at the speeds heard so far. See [CueMath.realDurationMs]. */
    fun realMs(durationMs: Long, speed: Double, isTimer: Boolean = false): Long =
        CueMath.realDurationMs(durationMs, playedMediaMs, playedRealMs, speed, isTimer)

    private fun add(start: Long, end: Long) {
        var s = start
        var e = end
        val it = ranges.iterator()
        val merged = ArrayList<LongArray>()
        var placed = false
        while (it.hasNext()) {
            val r = it.next()
            if (r[1] < s) merged.add(r)
            else if (r[0] > e) {
                if (!placed) { merged.add(longArrayOf(s, e)); placed = true }
                merged.add(r)
            } else { s = min(s, r[0]); e = max(e, r[1]) }
        }
        if (!placed) merged.add(longArrayOf(s, e))
        ranges.clear()
        ranges.addAll(merged)
    }

    fun heardMs(): Long = ranges.sumOf { it[1] - it[0] }

    fun completed(durationMs: Long): Boolean =
        durationMs > 0 && heardMs() >= ceil(durationMs * CueMath.LISTENING_THRESHOLD).toLong()
}

/**
 * Unfinished tracks leave a listening receipt (a finished one is removed).
 * Only recent receipts are kept, so they cannot pile up for ever.
 */
internal object ListeningReceipts {
    const val MAX_AGE_MS = 180L * 24 * 60 * 60 * 1000
    const val MAX_COUNT = 200

    /** Receipts to drop, from each one's last save time; an unknown time (0) counts as now. */
    fun stale(savedAt: Map<String, Long>, nowMs: Long, maxAgeMs: Long = MAX_AGE_MS, maxCount: Int = MAX_COUNT): Set<String> {
        val known = savedAt.mapValues { if (it.value > 0L) it.value else nowMs }
        val old = known.filterValues { nowMs - it > maxAgeMs }.keys
        val excess = known.entries.sortedByDescending { it.value }.drop(maxCount).map { it.key }
        return old + excess
    }
}

/** At most one more interval for a still decoding Voice clip, even if
 * SoundPool never calls back. A failed or missing clip yields immediately. */
internal class SpokenRetry {
    // Configure can reshuffle the pack between intervals.
    private val retried = HashSet<String>()

    fun waitFor(line: String, loading: Boolean) = loading && retried.add(line)

    fun clear() = retried.clear()
}
