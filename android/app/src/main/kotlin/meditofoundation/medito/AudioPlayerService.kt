@file:UnstableApi

package meditofoundation.medito

import android.app.Notification
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import org.json.JSONArray
import org.json.JSONObject
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.MediaMetadata
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.util.NotificationUtil
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DefaultDataSource
import androidx.media3.datasource.DefaultHttpDataSource
import androidx.media3.exoplayer.DefaultLoadControl
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import androidx.media3.session.MediaSession
import androidx.media3.session.MediaSessionService
import androidx.media3.session.MediaStyleNotificationHelper
import io.flutter.embedding.engine.FlutterEngineCache
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.SupervisorJob
import android.media.AudioManager
import android.media.AudioFocusRequest
import android.content.Context
import android.content.BroadcastReceiver
import android.content.IntentFilter
import android.content.pm.ServiceInfo
import android.os.Build
import android.app.ForegroundServiceStartNotAllowedException
import android.app.PendingIntent
import android.view.KeyEvent
import meditofoundation.medito.pigeon.*

@UnstableApi
class AudioPlayerService : MediaSessionService(), Player.Listener, MeditoAudioServiceApi {

    private lateinit var notification: Notification
    private var backgroundMusicVolume: Float = 0.0F
    private var backgroundSoundUri: String? = null
    private lateinit var primaryPlayer: ExoPlayer
    private lateinit var backgroundMusicPlayer: ExoPlayer
    private lateinit var sessionBells: SessionBellPlayer
    private lateinit var cues: CueEngine

    // Real listening of the current track, and whether its completion has been
    // recorded. The playthrough index is how many passes had finished when it was.
    private val listening = ListeningTracker()
    private val listeningPrefs by lazy { getSharedPreferences("meditejo_cue_listening", MODE_PRIVATE) }
    private var listeningKey: String? = null
    private var lastListeningSaveMs = 0L
    private var completionSent = false
    private val pendingFinish = Runnable { finishPlayback() }

    // Headphones unplugged during the countdown or extension: hold their
    // clock like a pause, so no cue or voice rings from the speaker. ExoPlayer
    // reports an unplug only as a playWhenReady change, which the countdown
    // never has, so the service listens for it itself.
    private var noisyReceiverRegistered = false
    private val noisyReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            if (intent?.action != AudioManager.ACTION_AUDIO_BECOMING_NOISY) return
            if (!::cues.isInitialized || !cues.isHoldRunning()) return
            cues.toggleHold()
            if (::backgroundMusicPlayer.isInitialized) backgroundMusicPlayer.pause()
            noteSessionRunningChanged()
            updateNotification()
            sessionPlayer?.invalidate()
        }
    }
    private var completionPlaythroughIndex = 0
    private var primaryMediaSession: MediaSession? = null
    private var sessionPlayer: SessionPlayer? = null
    private var meditoAudioApi: MeditoAudioServiceCallbackApi? = null
    private var isCompletionHandled = false
    private var hasAudioFocus = false
    private var isServiceFullyInitialized = false
    private var flutterEngine: io.flutter.embedding.engine.FlutterEngine? = null
    private lateinit var audioManager: AudioManager
    private var currentRepeatMode: RepeatMode = RepeatMode.NONE

    // Full play-throughs of the current track, counting repeats. The first is
    // recorded as the session; each later one only adds its listening time.
    private var completedPlaythroughs = 0

    private val serviceJob = SupervisorJob()
    private val serviceScope = CoroutineScope(Dispatchers.Main + serviceJob)
    private var positionUpdateJob: Job? = null
    private val fadeOutDurationMillis = 10000
    private val handler = Handler(Looper.myLooper() ?: Looper.getMainLooper())

    private fun startPositionUpdates() {
        positionUpdateJob?.cancel()
        positionUpdateJob = serviceScope.launch {
            while (isActive) {
                updatePlaybackState()
                delay(1000) // 1 second interval
            }
        }
    }

    private fun stopPositionUpdates() {
        positionUpdateJob?.cancel()
    }

    // Sample and send on main in one turn. A handler post could deliver the
    // old position after Stop, registration or even a same-timer restart.
    private fun updatePlaybackState() {
        if (notificationOwner == null || !launch.canUseQueue(startPending)) return
        if (!::primaryPlayer.isInitialized) return
        try {
            sampleListeningFromPlayer()
            // The countdown and the silence are part of the session: report it as running.
            val sessionRunning = primaryPlayer.isPlaying || (::cues.isInitialized && cues.isHoldRunning())
            // A guided session reads as if the recording were longer by Extend.
            val state = PlaybackState(
                isPlaying = sessionRunning,
                position = sessionPositionMs(),
                volume = primaryPlayer.volume.toLong(),
                speed = Speed(primaryPlayer.playbackParameters.speed.toDouble()),
                isBuffering = primaryPlayer.playbackState == Player.STATE_BUFFERING,
                duration = sessionDurationMs(),
                isSeeking = primaryPlayer.playbackState == Player.STATE_BUFFERING,
                isCompleted = false, // Completion is emitted by the native listener.
                track = trackFromCurrentMediaItem()
            )
            applyBackgroundSoundVolume(state.duration, state.position)
            // Keep the buffering update, but a catalog estimate can be
            // shorter than the recording whose listening ranges we loaded.
            if (launch.canCredit(startPending, primaryPlayer.duration)) recordThresholdCompletionIfEarned()
            meditoAudioApi?.updatePlaybackState(state) { /* no reply needed */ }
        } catch (e: Exception) {
            Log.e(TAG, "❌ Error updating playback state: ${e.message}")
        }
    }

    private fun trackFromCurrentMediaItem(): Track {
        return primaryPlayer.currentMediaItem?.let { mediaItem ->
            Track(
                id = mediaItem.mediaId,
                title = mediaItem.mediaMetadata.title?.toString() ?: "",
                fileId = mediaItem.mediaMetadata.extras?.getString(KEY_FILE_ID) ?: "",
                description = mediaItem.mediaMetadata.description?.toString() ?: "",
                imageUrl = mediaItem.mediaMetadata.artworkUri?.toString() ?: "",
                artist = mediaItem.mediaMetadata.artist?.toString() ?: "",
                artistUrl = mediaItem.mediaMetadata.extras?.getString(KEY_ARTIST_URL),
            )
        } ?: Track(id = "", title = "", fileId = "", description = "", imageUrl = "", artist = null, artistUrl = null)
    }

    // Sends the terminal isCompleted=true PlaybackState to Dart. Called from the
    // native STATE_ENDED handler on the main thread, before finishPlayback()
    // cancels the position poll — the poll would otherwise be the only sender of
    // isCompleted and it never gets to run once the track ends.
    private fun pushCompletedStateToDart() {
        if (!::primaryPlayer.isInitialized) return
        val api = meditoAudioApi ?: return

        // Fall back to the playhead if ExoPlayer never resolved a duration —
        // position must stay > 5s or PlayerView's end-screen guard rejects it.
        val duration = sessionDurationMs().takeIf { it != C.TIME_UNSET && it > 0 }
            ?: sessionPositionMs()
        val state = PlaybackState(
            isPlaying = false,
            position = duration,
            volume = primaryPlayer.volume.toLong(),
            speed = Speed(primaryPlayer.playbackParameters.speed.toDouble()),
            isBuffering = false,
            duration = duration,
            isSeeking = false,
            isCompleted = true,
            track = trackFromCurrentMediaItem()
        )

        api.updatePlaybackState(state) { /* fire-and-forget */ }
    }

    // The real time this pass took, beside the recording's length: the
    // recording at the speeds it was heard at (a 60-minute talk heard at 2x
    // took 30; a timer is never sped up), plus the session's silence (Extend
    // and the ending bell's) and its countdown, which are sitting time too.
    private fun realDurationOf(durationMs: Long): Long {
        val recording = listening.realMs(
            durationMs,
            playbackSpeed(),
            isTimer = ::cues.isInitialized && cues.isTimer,
        )
        return recording + if (::cues.isInitialized) cues.addedRealMs() else 0L
    }

    // 90% of the track really heard, or a timer at its end, earns the
    // completion. Seeking to the end does not, even past a finished extension.
    private fun completionEarned(extensionFinished: Boolean): Boolean = completionSent || CueMath.earnsCompletion(
        isTimer = ::cues.isInitialized && cues.isTimer,
        heardEnough = listening.completed(currentDurationMs()),
        extensionFinished = extensionFinished,
    )

    private fun currentDurationMs(): Long {
        if (extendsTimeline()) return cues.durationMs()
        val fromPlayer = if (::primaryPlayer.isInitialized) primaryPlayer.duration else C.TIME_UNSET
        val fallback = if (::cues.isInitialized) cues.config?.durationMs ?: 0L else 0L
        return fromPlayer.takeIf { it != C.TIME_UNSET && it > 0 } ?: fallback
    }

    /**
     * A guided session reads as if the recording were longer by Extend (see
     * [ExtendedTimeline]): its position and length, for Dart, the lock screen
     * and completion. Anything else reads as the player.
     */
    private fun extendsTimeline(): Boolean = ::cues.isInitialized && cues.extendsTimeline

    private fun sessionPositionMs(): Long =
        if (extendsTimeline()) cues.positionMs() else primaryPlayer.currentPosition

    private fun sessionDurationMs(): Long =
        if (extendsTimeline()) cues.durationMs() else primaryPlayer.duration

    private fun sessionRunning(): Boolean =
        primaryPlayer.isPlaying || (::cues.isInitialized && cues.isHoldRunning())

    /** Listening follows the session: a hold or the tail walked through counts like the voice. */
    private fun noteSessionRunningChanged(voice: Boolean = !sessionInSilence()) {
        listening.sample(sessionPositionMs(), true, playbackSpeed(), voice)
        if (!sessionRunning()) {
            listening.markNotPlaying()
            persistListening(force = true)
        }
    }

    // Records one finished play-through. The first one that earns it is the
    // session; each later one only adds its listening time. A pass whose
    // completion went out mid-play (at 90%) is not counted again at its end.
    private fun recordPlaythroughFromPlayer(extensionFinished: Boolean = false) {
        completedPlaythroughs++
        val completionData = createCompletionDataFromPlayer()
        if (!completionSent) {
            if (completionEarned(extensionFinished)) {
                completionSent = true
                completionPlaythroughIndex = completedPlaythroughs - 1
                saveAndSendCompletionData(completionData, finish = false)
            }
        } else if (completedPlaythroughs > completionPlaythroughIndex + 1 &&
            CueMath.earnsRepeat(
                isTimer = ::cues.isInitialized && cues.isTimer,
                heardPassEnough = listening.completed(currentDurationMs()),
            )
        ) {
            saveAndSendRepeatPlaythrough(completionData)
        }
        // Once earned, every pass is judged on its own: the next starts fresh.
        if (completionSent) listening.startPass()
    }

    // Persists the completion as soon as 90% has been heard, without the
    // terminal isCompleted state: the end screen waits for the true end.
    private fun recordThresholdCompletionIfEarned() {
        if (completionSent || !::cues.isInitialized || cues.isTimer || !::primaryPlayer.isInitialized) return
        if (!listening.completed(currentDurationMs())) return
        completionSent = true
        persistListening(force = true)
        completionPlaythroughIndex = completedPlaythroughs
        saveAndSendCompletionData(createCompletionDataFromPlayer(), finish = false)
    }

    /** The voice's speed, for the listening step limit; 1x before the player exists. */
    private fun playbackSpeed(): Double =
        if (::primaryPlayer.isInitialized) primaryPlayer.playbackParameters.speed.toDouble() else 1.0

    /**
     * The session position is moving through silence (an Extend hold or the
     * tail), not the voice: heard, but no part of the voice's speed mix.
     */
    private fun sessionInSilence(): Boolean = extendsTimeline() && cues.isSilent

    private fun sampleListeningFromPlayer() {
        if (!::primaryPlayer.isInitialized) return
        listening.sample(sessionPositionMs(), sessionRunning(), playbackSpeed(), !sessionInSilence())
        persistListening()
    }

    private fun persistListening(force: Boolean = false) {
        val key = listeningKey ?: return
        val now = SystemClock.elapsedRealtime()
        if (!force && !completionSent && now - lastListeningSaveMs < 5000L) return
        lastListeningSaveMs = now
        if (completionSent) listeningPrefs.edit().remove(key).apply()
        else listeningPrefs.edit().putString(
            key,
            JSONObject()
                .put("at", System.currentTimeMillis())
                .put("ranges", JSONArray(listening.snapshot()))
                // Played media and the real time it took, so a resumed
                // session keeps the speeds it was heard at.
                .put("media", listening.playedMediaMs)
                .put("real", listening.playedRealMs)
                .toString(),
        ).apply()
    }

    // Drops listening receipts of tracks left unfinished long ago (or beyond
    // the most recent ones), so they cannot pile up for ever.
    private fun pruneListening() {
        val stored = listeningPrefs.all.filterKeys { it != listeningKey }
        val savedAt = stored.mapValues { (_, value) ->
            try { JSONObject(value as String).optLong("at", 0L) } catch (_: Exception) { 0L }
        }
        val now = System.currentTimeMillis()
        val stale = ListeningReceipts.stale(savedAt, now)
        val unstamped = savedAt.filter { it.value <= 0L && it.key !in stale }.keys
        if (stale.isEmpty() && unstamped.isEmpty()) return
        val edit = listeningPrefs.edit()
        stale.forEach { edit.remove(it) }
        // A receipt saved before save times were kept is stamped now, so it is
        // kept and can still age out.
        unstamped.forEach { key ->
            val stamped = try {
                val text = stored[key] as String
                if (text.trimStart().startsWith("{")) JSONObject(text).put("at", now)
                else JSONObject().put("at", now).put("ranges", JSONArray(text))
            } catch (_: Exception) { null }
            if (stamped != null) edit.putString(key, stamped.toString()) else edit.remove(key)
        }
        edit.apply()
    }

    private fun restoreListening(trackId: String, fileId: String) {
        listeningKey = JSONArray(listOf(trackId, fileId)).toString()
        listening.reset()
        try {
            // {"at": savedAtMs, "ranges": [[start, end], ...], "media": ms, "real": ms};
            // a bare array, or an object without media and real, is read too.
            val raw = listeningPrefs.getString(listeningKey, null) ?: "[]"
            val receipt = if (raw.trimStart().startsWith("{")) JSONObject(raw) else null
            val array = if (receipt != null) {
                receipt.optJSONArray("ranges") ?: JSONArray()
            } else JSONArray(raw)
            val saved = (0 until array.length()).mapNotNull { i ->
                val range = array.optJSONArray(i)
                if (range != null && range.length() == 2) listOf(range.getLong(0), range.getLong(1)) else null
            }
            listening.restore(
                saved,
                playedMediaMs = receipt?.optDouble("media", 0.0) ?: 0.0,
                playedRealMs = receipt?.optDouble("real", 0.0) ?: 0.0,
            )
        } catch (_: Exception) { /* A corrupt resume receipt is ignored. */ }
        lastListeningSaveMs = SystemClock.elapsedRealtime()
        try { pruneListening() } catch (e: Exception) { Log.w(TAG, "Could not prune listening receipts: ${e.message}") }
    }

    // The session reached its true end: the voice, plus the extension if there
    // was one. The end bell is already ringing; the service lives until it is done.
    private fun finalizeSession(extensionFinished: Boolean, tailMs: Long) {
        // The terminal state clears the bookmark even if the interlude
        // keeps this queue alive until a later Stop.
        launch.stopPlayback()
        stopPositionUpdates()
        // The last step was the tail's silence when there was one, not the voice.
        listening.sample(currentDurationMs(), true, playbackSpeed(), voice = !(extensionFinished && extendsTimeline()))
        recordPlaythroughFromPlayer(extensionFinished)
        persistListening(force = true)
        // The true end is always terminal for the player, whether or not the
        // session earned its stats above: the end screen and autoplay need it.
        pushCompletedStateToDart()
        if (::backgroundMusicPlayer.isInitialized) backgroundMusicPlayer.stop()
        // With autoplay the service stays through the interlude so the next
        // session can start with the screen locked; endInterlude lets it go.
        val keepMs = maxOf(tailMs, if (::cues.isInitialized) cues.interludeHoldMs() else 0L)
        if (keepMs > 0) handler.postDelayed(pendingFinish, keepMs) else finishPlayback()
    }

    private fun saveAndSendRepeatPlaythrough(completionData: CompletionData) {
        // Persisted like a completion so MainActivity replays it if Dart
        // doesn't acknowledge (engine frozen or killed).
        SharedPreferencesManager.addPendingRepeat(this@AudioPlayerService, completionData)
        CoroutineScope(Dispatchers.Main).launch {
            meditoAudioApi?.handleRepeatPlaythrough(completionData) { result ->
                if (result.getOrNull() == true) {
                    SharedPreferencesManager.removePendingRepeat(this@AudioPlayerService, completionData)
                }
            }
        }
    }

    // Builds completion data directly from the player. Used by the native
    // STATE_ENDED handler, which must not depend on a Dart-provided PlaybackState.
    private fun createCompletionDataFromPlayer(): CompletionData {
        val mediaItem = primaryPlayer.currentMediaItem
        val metadata = mediaItem?.mediaMetadata
        val duration = primaryPlayer.duration.takeIf { it != C.TIME_UNSET } ?: 0L
        return CompletionData(
            trackId = mediaItem?.mediaId ?: "",
            // The recording's own length; Extend is in the real time beside it.
            duration = duration,
            fileId = metadata?.extras?.getString(KEY_FILE_ID) ?: "",
            guideId = metadata?.artist?.toString(),
            timestamp = System.currentTimeMillis(),
            realDuration = realDurationOf(duration),
        )
    }

    private fun saveAndSendCompletionData(completionData: CompletionData, finish: Boolean = true) {
        // Persist first: completion is replayed by MainActivity on next launch if
        // the app is killed before Dart records it, so nothing is lost.
        SharedPreferencesManager.saveCompletionData(this@AudioPlayerService, completionData)
        // Its real time carried the session's silence and countdown: once only.
        if (::cues.isInitialized) cues.markAddedRealCounted()

        // Tear down the foreground service + notification immediately and natively.
        // Teardown must NOT depend on the Dart reply below — on devices that freeze
        // the app in the background (e.g. MIUI/Xiaomi) the reply may never arrive,
        // which previously left the player notification stuck until reboot.
        if (finish) finishPlayback()

        // Send without delaying teardown. Clear only when Dart confirms the stats
        // were saved; false replies and transport failures remain for replay.
        CoroutineScope(Dispatchers.Main).launch {
            meditoAudioApi?.handleCompletedTrack(completionData) { result ->
                if (result.getOrNull() == true) {
                    SharedPreferencesManager.clearCompletionData(this@AudioPlayerService)
                }
            }
        }
    }

    private fun finishPlayback() {
        if (!launch.canUseQueue(startPending)) return
        stopPositionUpdates()
        clearNotification()
        stopSelf()
    }

    private fun applyBackgroundSoundVolume(trackDuration: Long, currentPosition: Long) {
        try {
            // Only apply fade if background sound is set, initialized, and volume is set
            if (backgroundSoundUri == null || 
                !::backgroundMusicPlayer.isInitialized || 
                backgroundMusicVolume <= 0.0F) {
                return
            }

            // With an extension the ambient plays on past the voice and fades at the very end.
            if (::cues.isInitialized && cues.hasExtension()) {
                val left = cues.extensionRemainingMs()
                backgroundMusicPlayer.volume =
                    if (cues.phase == CueEngine.Phase.EXTENSION && left < fadeOutDurationMillis)
                        backgroundMusicVolume * (left.toFloat() / fadeOutDurationMillis).coerceIn(0f, 1f)
                    else backgroundMusicVolume
                return
            }

            if (trackDuration != C.TIME_UNSET &&
                trackDuration - currentPosition <= fadeOutDurationMillis &&
                trackDuration > fadeOutDurationMillis
            ) {
                val volumeFraction =
                    (trackDuration - currentPosition).toFloat() / fadeOutDurationMillis
                backgroundMusicPlayer.volume =
                    backgroundMusicVolume * volumeFraction
            } else {
                backgroundMusicPlayer.volume = backgroundMusicVolume
            }
        } catch (e: Exception) {
            e.printStackTrace()
            // Default to the set volume if there's an error
            if (::backgroundMusicPlayer.isInitialized) {
                backgroundMusicPlayer.volume = backgroundMusicVolume
            }
        }
    }

    private var playbackState: PlaybackState? = null

    private fun createMeditationAudioAttributes(): AudioAttributes {
        return AudioAttributes.Builder()
            .setContentType(C.AUDIO_CONTENT_TYPE_SPEECH)
            .setUsage(C.USAGE_MEDIA)
            .build()
    }

    private fun createBackgroundAudioAttributes(): AudioAttributes {
        return AudioAttributes.Builder()
            .setContentType(C.AUDIO_CONTENT_TYPE_MUSIC)
            .setUsage(C.USAGE_GAME)
            .build()
    }

    private fun createLoadControl(): DefaultLoadControl {
        return DefaultLoadControl.Builder()
            .setBufferDurationsMs(
                DefaultLoadControl.DEFAULT_MIN_BUFFER_MS,
                DefaultLoadControl.DEFAULT_MAX_BUFFER_MS,
                DefaultLoadControl.DEFAULT_BUFFER_FOR_PLAYBACK_MS,
                DefaultLoadControl.DEFAULT_BUFFER_FOR_PLAYBACK_AFTER_REBUFFER_MS
            )
            .setPrioritizeTimeOverSizeThresholds(true)
            .build()
    }

    private fun createPrimaryMediaSourceFactory(): DefaultMediaSourceFactory {
        val httpDataSourceFactory = DefaultHttpDataSource.Factory()
            .setUserAgent("Meditejo-Android")
            .setConnectTimeoutMs(15_000)
            .setReadTimeoutMs(30_000)
            .setAllowCrossProtocolRedirects(true)

        return DefaultMediaSourceFactory(this)
            .setDataSourceFactory(DefaultDataSource.Factory(this, httpDataSourceFactory))
    }

    // Closing the session disconnects the old controllers and drops their
    // queued callbacks. The underlying ExoPlayer still belongs to the service.
    private fun retireMediaSession() {
        val previous = primaryMediaSession ?: return
        primaryMediaSession = null
        sessionPlayer = null
        previous.release()
    }

    private fun createMediaSession(owner: String): MediaSession {
        // The lock screen, notification and headset see the session as Dart
        // does: as if the recording were longer by Extend, playing through its silence.
        val player = SessionPlayer(primaryPlayer, object : SessionPlayer.Session {
            override fun canControl(): Boolean = launch.acceptsAction(startPending, notificationOwner, owner)
            override fun extends(): Boolean = extendsTimeline()
            override fun positionMs(): Long = cues.positionMs()
            override fun durationMs(): Long = cues.durationMs()
            override fun running(): Boolean = sessionRunning()
            // The countdown, like silence, runs while the voice waits.
            override fun silent(): Boolean = cues.isSilent || cues.phase == CueEngine.Phase.COUNTDOWN
            override fun setRunning(run: Boolean) { if (run != sessionRunning()) playPauseAudio() }
            override fun seekTo(positionMs: Long) = seekSession(positionMs)
            override fun seekBy(deltaMs: Long) = this@AudioPlayerService.seekBy(deltaMs)
        })
        return MediaSession.Builder(this, player)
            .setId(owner)
            .build()
            .also { sessionPlayer = player }
    }

    override fun onCreate() {
        super.onCreate()
        // Media3 logs failed requests with their address; keep signed stream
        // addresses out of logcat.
        androidx.media3.common.util.Log.setLogger(meditofoundation.medito.youtube.RedactingMedia3Logger)
        println("🔊 [AudioPlayerService] onCreate called")
        Log.d(TAG, "🔊 Service onCreate called")
        audioManager = getSystemService(Context.AUDIO_SERVICE) as AudioManager

        // Flutter Engine and API setup is handled in onStartCommand
        // flutterEngine = FlutterEngineCache.getInstance().get(MainActivity.ENGINE_ID) ?: run { ... }

        try {
            primaryPlayer = ExoPlayer.Builder(this)
                .setAudioAttributes(
                    createMeditationAudioAttributes(),
                    false
                )  // Don't handle focus automatically
                .setHandleAudioBecomingNoisy(true)
                .setWakeMode(C.WAKE_MODE_NETWORK)
                .setLoadControl(createLoadControl())
                .setMediaSourceFactory(createPrimaryMediaSourceFactory())
                .build().apply {
                    addListener(object : Player.Listener {
                        override fun onPlayWhenReadyChanged(playWhenReady: Boolean, reason: Int) {
                            if (playWhenReady) {
                                Log.d(
                                    TAG,
                                    "🔊 Player set to playWhenReady=true, requesting audio focus"
                                )
                                requestAudioFocus()

                                // 👉 Sync background to resume
                                if (backgroundSoundUri != null && !backgroundMusicPlayer.isPlaying) {
                                    Log.d(
                                        TAG,
                                        "🔊 Resuming background sound from playWhenReadyChanged"
                                    )
                                    playBackgroundSound()
                                }
                            } else if (::cues.isInitialized && cues.isSilent) {
                                // A hold or the tail stops the voice, not the session: the
                                // focus and the background sound stay.
                                Log.d(TAG, "🔊 Voice held for a pause: keeping focus and background")
                            } else {
                                Log.d(
                                    TAG,
                                    "🔊 Player set to playWhenReady=false, abandoning audio focus"
                                )
                                abandonAudioFocus()

                                // 👉 Sync background to pause
                                if (backgroundMusicPlayer.isPlaying) {
                                    Log.d(
                                        TAG,
                                        "🔊 Pausing background sound from playWhenReadyChanged"
                                    )
                                    backgroundMusicPlayer.pause()
                                }
                            }
                        }
                    })
                }
            Log.d(TAG, "🔊 Primary player initialized successfully")

            backgroundMusicPlayer = ExoPlayer.Builder(this)
                .setAudioAttributes(
                    createBackgroundAudioAttributes(),
                    false
                )  // Don't handle focus automatically
                .setHandleAudioBecomingNoisy(false)  // Don't respond to headphones disconnection
                .setWakeMode(C.WAKE_MODE_LOCAL)
                .setLoadControl(createLoadControl())
                .build()
            Log.d(TAG, "🔊 Background music player initialized successfully")

            sessionBells = SessionBellPlayer(this, primaryPlayer)
            cues = CueEngine(this, primaryPlayer, object : CueEngine.Host {
                override fun startNarration() {
                    primaryPlayer.play()
                    updateNotification()
                }

                override fun startSilence() {
                    launch.playbackStarted(startPending, silence = true)
                    // The countdown can pause an already prepared ambient
                    // track. A silent Resume never starts the voice to wake it.
                    if (backgroundSoundUri != null && !backgroundMusicPlayer.playWhenReady &&
                        backgroundMusicPlayer.playbackState != Player.STATE_IDLE
                    ) backgroundMusicPlayer.play()
                    updateNotification()
                }

                override fun onSessionEnded(extensionFinished: Boolean, tailMs: Long) {
                    isCompletionHandled = true
                    finalizeSession(extensionFinished, tailMs)
                    // The tail ran out with the voice already ended: no player event says so.
                    sessionPlayer?.invalidate()
                }

                override fun holdNarration() {
                    persistListening(force = true)
                    primaryPlayer.pause()
                    updateNotification()
                }

                override fun resumeNarration() {
                    primaryPlayer.play()
                    updateNotification()
                }
            })
            instance = this
            primaryPlayer.addListener(this)
            try {
                ContextCompat.registerReceiver(
                    this,
                    noisyReceiver,
                    IntentFilter(AudioManager.ACTION_AUDIO_BECOMING_NOISY),
                    ContextCompat.RECEIVER_NOT_EXPORTED,
                )
                noisyReceiverRegistered = true
            } catch (e: Exception) {
                Log.w(TAG, "No unplug receiver: ${e.message}")
            }

            isServiceFullyInitialized = true
        } catch (e: Exception) {
            Log.e(TAG, "❌ Error initializing players: ${e.message}")
            e.printStackTrace()
        }
        println("🔊 [AudioPlayerService] onCreate finished")
    }

    override fun onDestroy() {
        Log.d(TAG, "🔊 Service onDestroy called")

        // The sleep fade runs on the Handler, outside serviceJob. Cancel it
        // while the player can still restore its volume.
        cancelSleepTimer()

        // Always remove the foreground notification on teardown, even when the
        // service dies via a path that didn't call finishPlayback()/stopAudio()
        // (e.g. the OS killing a background-frozen service). Without this an
        // orphaned, un-dismissable media notification could linger until reboot.
        try {
            clearNotification()
        } catch (e: Exception) {
            Log.e(TAG, "❌ Error clearing notification in onDestroy: ${e.message}")
        }

        // First, ensure we've released audio focus
        if (hasAudioFocus) {
            Log.d(TAG, "🔊 Abandoning audio focus on destroy")
            abandonAudioFocus()
        }

        isServiceFullyInitialized = false
        if (instance === this) instance = null
        if (noisyReceiverRegistered) {
            try { unregisterReceiver(noisyReceiver) } catch (_: Exception) {}
            noisyReceiverRegistered = false
        }

        // Cancel any pending coroutines
        serviceJob.cancel()
        stopPositionUpdates()

        // Clean up on the main thread to avoid threading issues
        handler.post {
            try {
                Log.d(TAG, "🔊 Removing callbacks and stopping players")
                
                retireMediaSession()
                if (::sessionBells.isInitialized) sessionBells.release()
                if (::cues.isInitialized) cues.release()
                if (::primaryPlayer.isInitialized) {
                    primaryPlayer.stop()
                    primaryPlayer.removeListener(this@AudioPlayerService)
                    primaryPlayer.release()
                }

                if (::backgroundMusicPlayer.isInitialized) {
                    backgroundMusicPlayer.stop()
                    backgroundMusicPlayer.release()
                }

                Log.d(TAG, "🔊 Service cleanup completed")
            } catch (e: Exception) {
                Log.e(TAG, "❌ Error during service cleanup: ${e.message}")
                e.printStackTrace()
            }
        }

        super.onDestroy()
    }

    override fun onPlayerStateChanged(isPlaying: Boolean, playbackState: Int) {
        Log.d(TAG, "🔊 Player state changed: isPlaying=$isPlaying, state=$playbackState")

        // Update notification to reflect current state
        updateNotification()
    }

    override fun onPlayerError(error: PlaybackException) {
        Log.e(
            TAG,
            meditofoundation.medito.youtube.SignedUrlRedaction.redact(
                "❌ Player error: ${error.errorCodeName} — ${error.message}\n${Log.getStackTraceString(error)}",
            ),
        )
        if (!::primaryPlayer.isInitialized) return
        val resumePos = primaryPlayer.currentPosition.takeIf { it > 0 } ?: 0L
        val duration = primaryPlayer.duration.takeIf { it != C.TIME_UNSET } ?: -1L
        val api = meditoAudioApi
        if (api != null) {
            handler.post {
                api.reportPlayerError(
                    error.errorCodeName,
                    error.message ?: "unknown",
                    resumePos,
                    duration,
                ) { /* fire-and-forget */ }
            }
        }
        primaryPlayer.prepare()
        if (resumePos > 0) primaryPlayer.seekTo(resumePos)
    }

    override fun onPlaybackStateChanged(playbackState: Int) {
        Log.d(TAG, "🔊 Playback state changed: $playbackState")

        if (playbackState == Player.STATE_ENDED) {
            // Drive completion + notification teardown natively and immediately.
            // This fires regardless of whether the Flutter engine is alive, unlike
            // the position updates sent to the UI. Skipping the
            // updateNotification() below avoids re-posting the stuck "ended" card.
            if (!isCompletionHandled) {
                isCompletionHandled = true
                // Push a final isCompleted=true state to Dart before teardown:
                // finishPlayback() cancels the position poll before it can observe
                // STATE_ENDED, and PlayerView opens the end screen off that flag.
                sessionBells.disable()
                if (cues.isEngaged) cues.onPrimaryEnded()
                else finalizeSession(extensionFinished = false, tailMs = 0)
            }
            return
        }

        if (playbackState == Player.STATE_READY) {
            launch.playerReady(startPending)
            isCompletionHandled = false
            startPositionUpdates()
        }
        if (playbackState == Player.STATE_READY || playbackState == Player.STATE_IDLE) {
            syncBackgroundWithPrimaryState()
        }

        // Update notification to reflect current state
        updateNotification()
    }

    override fun onMediaItemTransition(mediaItem: MediaItem?, reason: Int) {
        // Repeat once plays a two-item playlist (AUTO advance between them);
        // repeat forever loops one item (REPEAT). Either way the previous
        // play-through finished in full.
        if (reason == Player.MEDIA_ITEM_TRANSITION_REASON_AUTO ||
            reason == Player.MEDIA_ITEM_TRANSITION_REASON_REPEAT
        ) {
            recordPlaythroughFromPlayer()
        }
    }

    // Listening counts only what playback walked through: a seek is not listening.
    override fun onPositionDiscontinuity(
        oldPosition: Player.PositionInfo,
        newPosition: Player.PositionInfo,
        reason: Int,
    ) {
        val seek = reason == Player.DISCONTINUITY_REASON_SEEK || reason == Player.DISCONTINUITY_REASON_SEEK_ADJUSTMENT
        if (!seek && reason != Player.DISCONTINUITY_REASON_AUTO_TRANSITION) return
        if (seek && isCompletionHandled) isCompletionHandled = false
        // The engine heard the seek first (it listens before the service), so
        // the session position already says where it landed. Before the seek,
        // [seekSession] sampled what was walked through.
        if (extendsTimeline()) {
            listening.rebase(sessionPositionMs())
            return
        }
        listening.sample(oldPosition.positionMs, true, playbackSpeed())
        listening.rebase(newPosition.positionMs)
    }

    override fun onIsPlayingChanged(isPlaying: Boolean) {
        if (!::primaryPlayer.isInitialized) return
        // The voice stopping for a hold does not stop the session. What was
        // walked through up to here was the voice, at its speed.
        if (isPlaying) {
            listening.rebase(sessionPositionMs())
            if (notificationOwner != null) launch.playbackStarted(startPending)
        } else noteSessionRunningChanged(voice = true)
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        // Only stop service if not playing
        if (!primaryPlayer.isPlaying && !(::cues.isInitialized && cues.isHoldRunning())) {
            persistListening(force = true)
            serviceScope.launch {
                // Send Dart the final playback state before tearing down a
                // paused session. Completed sessions use their completion callback.
                if (!isCompletionHandled) {
                    try {
                        updatePlaybackState()
                    } catch (e: Exception) {
                        Log.e(TAG, "❌ Error pushing final playback state on task removal: ${e.message}")
                    }
                }
                stopPositionUpdates()
                clearNotification()
                resetPrimaryQueue()
                resetBackgroundQueue()
                stopSelf()
            }
        }
    }

    override fun stopService(name: Intent?): Boolean {
        return super.stopService(name)
    }

    private val launch = PlaybackLaunch()
    private var notificationOwner: String? = null

    private fun clearNotification() {
        launch.stopPlayback()
        notificationOwner = null
        stopForeground(STOP_FOREGROUND_REMOVE)
        publishNotification(null)
    }

    // This service already owns foreground promotion, its MediaStyle
    // notification and teardown. Media3's default disconnect callback
    // could otherwise stop the foreground service during the next start.
    override fun onUpdateNotification(session: MediaSession, startInForegroundRequired: Boolean) = Unit

    private fun promote(startId: Int): Boolean {
        // Create and show notification immediately
        try {
            val notification = createInitialNotification()
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(
                    NOTIFICATION_ID,
                    notification,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK,
                )
            } else {
                startForeground(NOTIFICATION_ID, notification)
            }
            Log.d(TAG, "🔊 Started foreground service with initial notification")
        } catch (e: ForegroundServiceStartNotAllowedException) {
            // This exception only occurs on Android 12+ (API 31+) when trying to start
            // a foreground service from the background
            Log.e(TAG, "❌ ForegroundServiceStartNotAllowedException: ${e.message}")
            Log.w(TAG, "⚠️ Cannot start foreground service from background, stopping service")
            // Stop the service since we can't run as foreground
            stopSelf()
            return false
        } catch (e: Exception) {
            Log.e(TAG, "❌ Error starting foreground service: ${e.message}")
            e.printStackTrace()
            stopSelfResult(startId)
            return false
        }
        return true
    }

    override fun onGetSession(controllerInfo: MediaSession.ControllerInfo): MediaSession? {
        return primaryMediaSession?.takeIf { launch.acceptsAction(startPending, notificationOwner, it.id) }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        Log.d(TAG, "🔊 Service onStartCommand called with action: ${intent?.action}")

        launch.delivered(startId)
        val requested = intent?.hasExtra(START_TOKEN) == true
        // Media3 can use getForegroundService for Play. Even a stale tap
        // that wakes a stopped service must promote before stopping it.
        if (intent?.action == Intent.ACTION_MEDIA_BUTTON &&
            notificationOwner == null && launch.canUseQueue(startPending)
        ) {
            if (promote(startId) && stopSelfResult(startId)) clearNotification()
            return START_NOT_STICKY
        }
        if (launch.retireAction(requested)) {
            if (!startPending && stopSelfResult(startId)) clearNotification()
            return START_NOT_STICKY
        }
        // Media3 1.2.1 routes an unrecognized session URI to onGetSession.
        // A released session's button must never fall back to its successor.
        // Hardware key events without a URI belong to the current session.
        if (intent?.action == Intent.ACTION_MEDIA_BUTTON) {
            val owner = notificationOwner
            val uri = intent.data
            val target = if (uri == null) owner else uri.pathSegments.firstOrNull()
            if (launch.acceptsAction(startPending, owner, target)) {
                return super.onStartCommand(intent, flags, startId)
            }
            return START_STICKY
        }
        val action = intent?.action
        if (action == ACTION_PLAY_PAUSE || action == ACTION_SKIP_FORWARD ||
            action == ACTION_SKIP_BACKWARD
        ) {
            if (isServiceFullyInitialized &&
                launch.acceptsAction(startPending, notificationOwner, intent.dataString)
            ) {
                when (action) {
                    ACTION_PLAY_PAUSE -> playPauseAudio()
                    ACTION_SKIP_FORWARD -> skip10SecondsForward()
                    ACTION_SKIP_BACKWARD -> skip10SecondsBackward()
                }
            } else if (notificationOwner == null && launch.canUseQueue(startPending)) {
                // A stale button alone can recreate a stopped service.
                if (stopSelfResult(startId)) clearNotification()
                return START_NOT_STICKY
            }
            return START_STICKY
        }

        if (!promote(startId)) return START_NOT_STICKY

        // A foreground launch must promote even when Back beat delivery or
        // onCreate failed. Stopping before promotion can crash the process.
        // A sticky restart has no request to prepare or watch.
        val stale = intent == null || (requested && intent.getLongExtra(START_TOKEN, 0L) != startToken)
        if (requested && !stale) startPending = false
        if (!isServiceFullyInitialized || stale) {
            // Leave the foreground request in place for a newer queued start.
            if (!startPending && stopSelfResult(startId)) clearNotification()
            return START_NOT_STICKY
        }

        // Call super after starting foreground
        super.onStartCommand(intent, flags, startId)

        // Check for required permissions
        if (!hasRequiredPermissions()) {
            Log.e(TAG, "❌ Missing required permissions, stopping service")
            stopSelf()
            return START_NOT_STICKY
        }

        // Service lifecycle and Pigeon both run on main. Register before
        // returning so Back cannot land between promotion and channel setup.
        try {
            val engine = checkNotNull(FlutterEngineCache.getInstance().get(MainActivity.ENGINE_ID))
            MeditoAudioServiceApi.setUp(engine.dartExecutor.binaryMessenger, this)
            meditoAudioApi = MeditoAudioServiceCallbackApi(engine.dartExecutor.binaryMessenger)
            flutterEngine = engine
            if (requested) {
                handler.removeCallbacks(pendingFinish)
                stopPositionUpdates()
                notificationOwner = null
                retireMediaSession()
                val owner = launch.register()
                // Dart may die while configuring. Bound this hold even if no
                // abort arrives. Never expire a replacement or a countdown.
                handler.postDelayed({
                    if (instance === this && launch.shouldExpire(owner, startPending)) {
                        abortStart()
                    }
                }, (startDeadlineMs - SystemClock.elapsedRealtime()).coerceAtLeast(0L))
            }
        } catch (e: Exception) {
            Log.e(TAG, "Could not register audio channels", e)
            clearNotification()
            stopSelfResult(startId)
            return START_NOT_STICKY
        }

        return START_STICKY
    }

    private fun createInitialNotification(): Notification {
        val initialNotification = NotificationCompat.Builder(this, CHANNEL_ID)
            .setContentTitle("Meditejo")
            .setContentText("Preparing media playback...")
            .setSmallIcon(R.drawable.notification_icon)
            .setSilent(true)
            .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
            .setCategory(NotificationCompat.CATEGORY_SERVICE)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setOngoing(true)
            .build()
        return initialNotification
    }

    private fun hasRequiredPermissions(): Boolean {
        // Add any media playback related permission checks here
        // For example, checking audio focus permissions if needed
        return true
    }

    private fun buildPrimaryMediaItem(audioData: AudioData): MediaItem {
        return MediaItem.Builder()
            .setUri(audioData.url)
            .setMediaId(audioData.track.id)
            .setMediaMetadata(
                MediaMetadata.Builder()
                    .setTitle(audioData.track.title)
                    .setArtist(audioData.track.artist)
                    .setDescription(audioData.track.description)
                    .setArtworkUri(audioData.track.imageUrl?.takeIf { it.isNotEmpty() }?.let { Uri.parse(it) })
                    .setExtras(android.os.Bundle().apply {
                        putString(KEY_ARTIST_URL, audioData.track.artistUrl)
                        putString(KEY_FILE_ID, audioData.track.fileId)
                    })
                    .build()
            )
            .build()
    }

    private fun resetPrimaryQueue() {
        primaryPlayer.stop()
        primaryPlayer.clearMediaItems()
    }

    private fun resetBackgroundQueue() {
        backgroundMusicPlayer.stop()
        backgroundMusicPlayer.clearMediaItems()
    }

    private fun configurePrimaryPlaylist(mediaItem: MediaItem, mode: RepeatMode) {
        when (mode) {
            RepeatMode.NONE -> {
                primaryPlayer.setMediaItem(mediaItem)
                primaryPlayer.repeatMode = Player.REPEAT_MODE_OFF
            }
            RepeatMode.ONCE -> {
                primaryPlayer.addMediaItem(mediaItem)
                primaryPlayer.addMediaItem(mediaItem)
                primaryPlayer.repeatMode = Player.REPEAT_MODE_OFF
                Log.d(TAG, "🔊 Added media item twice for repeat once mode")
            }
            RepeatMode.INFINITE -> {
                primaryPlayer.setMediaItem(mediaItem)
                primaryPlayer.repeatMode = Player.REPEAT_MODE_ONE
            }
        }
    }

    override fun playAudio(audioData: AudioData): Boolean {
        Log.d(TAG, "🔊 playAudio called, trackId: ${audioData.track.id}")
        if (!isReady() || !launch.canAccept(SystemClock.elapsedRealtime(), startDeadlineMs)) {
            Log.e(TAG, "❌ Players not initialized or service not ready")
            return false
        }

        persistListening(force = true)
        isCompletionHandled = false
        completedPlaythroughs = 0
        completionSent = false
        completionPlaythroughIndex = 0
        restoreListening(audioData.track.id, audioData.track.fileId)
        sessionBells.disable()
        sessionBells.reset()
        handler.removeCallbacks(pendingFinish)
        cues.prepareSession()

        try {
            // Remember if background was playing
            val wasBackgroundPlaying = backgroundMusicPlayer.isPlaying

            // Stop any existing playback
            Log.d(TAG, "🔊 Stopping any existing primary playback")
            resetPrimaryQueue()
            notificationOwner = "meditejo-playback:${java.util.UUID.randomUUID()}"

            // Apply current repeat mode
            configurePrimaryPlaylist(buildPrimaryMediaItem(audioData), currentRepeatMode)

            // stop() keeps playWhenReady, and an ended or playing session left it
            // true: the new voice would start on READY by itself, under the
            // countdown. startPlayback below decides when it plays. Cleared
            // before the focus request so the player does not drop that focus
            // again while the source buffers.
            primaryPlayer.playWhenReady = false

            // Request audio focus before preparing (but don't stop background sound)
            val audioFocusGranted = requestAudioFocus()
            
            // On Android 16+, continue even if audio focus is denied initially
            // The system may grant it later, and we want to attempt playback
            if (!audioFocusGranted) {
                Log.w(TAG, "⚠️ Audio focus not granted initially, but continuing with playback attempt")
            }

            // Prepare the player
            primaryPlayer.prepare()
            
            // Preparing the new queue can itself run past the deadline.
            if (!launch.canAccept(SystemClock.elapsedRealtime(), startDeadlineMs)) {
                abortStart()
                return false
            }

            // Helper function to start playback once ready
            val startPlayback = {
                // Building MediaSession immediately exposes Stop and default
                // seeks to framework controllers, even before onGetSession.
                // Publish only at first READY, after any Resume seek.
                primaryMediaSession = try {
                    createMediaSession(checkNotNull(notificationOwner))
                } catch (e: RuntimeException) {
                    // Keep the app and plain notification controls usable.
                    Log.w(TAG, "Could not attach media controls: ${e.javaClass.simpleName}")
                    null
                }
                // Ensure we still have audio focus or request it again
                if (!hasAudioFocus) {
                    requestAudioFocus()
                }
                
                if (cues.beginCountdownOrSilence()) {
                    // No player event announces the running countdown or tail.
                    sessionPlayer?.invalidate()
                } else {
                    primaryPlayer.play()
                }
                
                // Update notification
                updateNotification()
                
                // Restart background sound if it was playing before
                if (wasBackgroundPlaying && backgroundSoundUri != null && !backgroundMusicPlayer.isPlaying) {
                    Log.d(TAG, "🔊 Restarting background sound that was playing before")
                    playBackgroundSound()
                }
            }
            
            launch.beginPlayback(startPlayback)
            if (primaryPlayer.playbackState == Player.STATE_READY) launch.playerReady(startPending)
            startPositionUpdates()
            Log.d(TAG, "🔊 Started primary audio playback preparation")

            return true
        } catch (e: Exception) {
            Log.e(TAG, "❌ Error in playAudio: ${e.message}")
            e.printStackTrace()
            return false
        }
    }

    private var artworkOwner: String? = null
    private var artwork: Bitmap? = null

    private fun updateNotification() {
        val owner = notificationOwner ?: return
        if (!launch.canControl(startPending)) return
        val mediaItem = primaryPlayer.currentMediaItem ?: return
        val title = mediaItem.mediaMetadata?.title?.toString() ?: "Meditejo"
        val artist = mediaItem.mediaMetadata?.artist?.toString() ?: "Meditejo"

        // Controls must work for a download even when the cover host stalls.
        // Publish once without waiting and fetch at most once per playback.
        val first = artworkOwner != owner
        if (first) {
            artworkOwner = owner
            artwork = null
        }
        try {
            showNotification(createNotificationBuilder(owner, title, artist, artwork).build())
        } catch (e: RuntimeException) {
            // The text card is already usable if Android rejects its cover.
            artwork = null
            Log.w(TAG, "Could not update playback notification: ${e.javaClass.simpleName}")
            return
        }
        if (!first) return
        val uri = mediaItem.mediaMetadata?.artworkUri ?: return
        serviceScope.launch {
            val cover = try {
                withContext(Dispatchers.IO) {
                    java.net.URL(uri.toString()).openConnection().apply {
                        connectTimeout = 5_000
                        readTimeout = 5_000
                    }.getInputStream().use { BitmapFactory.decodeStream(it) }
                }
            } catch (_: Exception) {
                null
            }
            if (cover != null && notificationOwner == owner) {
                artwork = cover
                updateNotification()
            }
        }
    }

    private fun showNotification(newNotification: Notification) {
        notification = newNotification
        publishNotification(notification)
    }

    private fun publishNotification(newNotification: Notification?) {
        NotificationUtil.setNotification(
            this@AudioPlayerService,
            NOTIFICATION_ID,
            newNotification
        )
    }

    private fun createNotificationBuilder(
        owner: String,
        title: String,
        artist: String,
        artworkBitmap: Bitmap?
    ): NotificationCompat.Builder {
        val isPlaying = (::primaryPlayer.isInitialized && primaryPlayer.isPlaying) ||
            (::cues.isInitialized && cues.isHoldRunning())

        val builder = NotificationCompat.Builder(this@AudioPlayerService, CHANNEL_ID)
            .setContentTitle(title)
            .setContentText(artist)
            .setSmallIcon(R.drawable.notification_icon)
            .setLargeIcon(artworkBitmap)
            .setSilent(true)
            .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
            .setCategory(NotificationCompat.CATEGORY_SERVICE)
            .setPriority(NotificationCompat.PRIORITY_DEFAULT)
            .setOngoing(true)
            .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)

        // Add explicit media control actions for older Android versions
        // These are required for pre-Android 8 devices to show controls on lock screen
        val pendingIntentFlags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        } else {
            PendingIntent.FLAG_UPDATE_CURRENT
        }

        // Skip backward action
        builder.addAction(
            NotificationCompat.Action(
                R.drawable.ic_skip_backward,
                "Skip Backward",
                createMediaButtonPendingIntent(KeyEvent.KEYCODE_MEDIA_PREVIOUS, pendingIntentFlags, owner)
            )
        )

        // Play/Pause action
        val playPauseIcon = if (isPlaying) R.drawable.ic_pause else R.drawable.ic_play
        val playPauseTitle = if (isPlaying) "Pause" else "Play"
        builder.addAction(
            NotificationCompat.Action(
                playPauseIcon,
                playPauseTitle,
                createMediaButtonPendingIntent(KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE, pendingIntentFlags, owner)
            )
        )

        // Skip forward action
        builder.addAction(
            NotificationCompat.Action(
                R.drawable.ic_skip_forward,
                "Skip Forward",
                createMediaButtonPendingIntent(KeyEvent.KEYCODE_MEDIA_NEXT, pendingIntentFlags, owner)
            )
        )

        // Apply MediaStyle with actions shown in compact view
        primaryMediaSession?.let { session ->
            builder.setStyle(
                MediaStyleNotificationHelper.MediaStyle(session)
                    .setShowActionsInCompactView(0, 1, 2)  // Show all 3 actions in compact view
            )
        }

        return builder
    }

    private fun createMediaButtonPendingIntent(keyCode: Int, flags: Int, owner: String): PendingIntent {
        val action = when (keyCode) {
            KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE -> ACTION_PLAY_PAUSE
            KeyEvent.KEYCODE_MEDIA_PREVIOUS -> ACTION_SKIP_BACKWARD
            KeyEvent.KEYCODE_MEDIA_NEXT -> ACTION_SKIP_FORWARD
            else -> return PendingIntent.getService(this, keyCode, Intent(this, AudioPlayerService::class.java), flags)
        }

        val intent = Intent(this, AudioPlayerService::class.java).apply {
            this.action = action
            // Extras do not distinguish PendingIntents. Give each playback
            // its own identity so UPDATE_CURRENT cannot retarget an old tap.
            data = Uri.parse(owner)
        }
        return PendingIntent.getService(this, keyCode, intent, flags)
    }

    override fun playBackgroundSound() {
        if (backgroundSoundUri == SessionBellPlayer.URI) return
        if (backgroundSoundUri == null) {
            Log.d(TAG, "🔊 No background sound URI set - skipping playback")
            return
        }

        try {
            Log.d(TAG, "🔊 Setting up background sound: $backgroundSoundUri")

            // First ensure we've stopped any existing playback
            resetBackgroundQueue()
            Log.d(TAG, "🔊 Cleared existing background playback")

            val backgroundMediaItem = MediaItem.Builder()
                .setUri(backgroundSoundUri)
                .build()

            // Set up the background player
            backgroundMusicPlayer.repeatMode = Player.REPEAT_MODE_ONE
            backgroundMusicPlayer.setMediaItem(backgroundMediaItem)
            backgroundMusicPlayer.prepare()

            // Ensure volume is set before playing
            if (backgroundMusicVolume > 0.0F) {
                backgroundMusicPlayer.volume = backgroundMusicVolume
            }

            // Start playing once prepared
            backgroundMusicPlayer.play()

            Log.d(TAG, "🔊 Started background playback")
        } catch (e: Exception) {
            Log.e(TAG, "❌ Error playing background sound: ${e.message}")
            e.printStackTrace()
        }
    }

    override fun pauseBackgroundSound() {
        backgroundMusicPlayer.pause()
    }

    override fun setBackgroundSound(uri: String?) {
        Log.d(TAG, "🔊 setBackgroundSound called with URI: $uri")

        // Always stop the current background sound first
        try {
            if (::backgroundMusicPlayer.isInitialized) {
                backgroundMusicPlayer.stop()
                Log.d(TAG, "🔊 Stopped current background sound")
            }
        } catch (e: Exception) {
            Log.e(TAG, "❌ Error stopping background sound: ${e.message}")
        }

        // Now set the new URI
        this.backgroundSoundUri = uri

        if (uri == null) {
            Log.d(TAG, "🔊 Background sound cleared")
        } else {
            Log.d(TAG, "🔊 Background sound URI set to: $uri")
        }
    }

    override fun stopBackgroundSound() {
        try {
            Log.d(TAG, "🔊 Stopping background sound")
            if (::backgroundMusicPlayer.isInitialized) {
                backgroundMusicPlayer.stop()
                // Don't clear the URI - that should be done by setBackgroundSound(null)
                Log.d(TAG, "🔊 Background sound stopped successfully")
            }
        } catch (e: Exception) {
            Log.e(TAG, "❌ Error stopping background sound: ${e.message}")
            e.printStackTrace()
        }
    }

    // Bells are independent of the ambient sound: both can play at once.
    override fun setSessionBells(enabled: Boolean) {
        if (!::sessionBells.isInitialized) {
            Log.w(TAG, "setSessionBells($enabled) before the service was ready")
            return
        }
        if (enabled) sessionBells.enable(backgroundMusicVolume) else sessionBells.disable()
    }

    override fun setBackgroundSoundVolume(volume: Double) {
        if (!isServiceFullyInitialized) {
            Log.d(TAG, "⚠️ setBackgroundSoundVolume called before service fully initialized")
            throw IllegalStateException("Service not fully initialized")
        }
        this.backgroundMusicVolume = volume.toFloat()
        sessionBells.setVolume(this.backgroundMusicVolume)
        if (::backgroundMusicPlayer.isInitialized) {
            backgroundMusicPlayer.volume = this.backgroundMusicVolume
        }
    }

    override fun seekToPosition(position: Long) {
        if (notificationOwner == null || !launch.registered) return
        if (launch.canControl(startPending)) return seekSession(position)
        if (!launch.canResume(position, startPending)) return
        // No transport or samples until we can place the bookmark. An
        // unavailable stream must leave the saved position for Retry.
        check(resumeReady()) {
            "Recording is not ready for Resume"
        }
        seekSession(position)
        if (!launch.canAccept(SystemClock.elapsedRealtime(), startDeadlineMs)) {
            abortStart()
            error("Resume exceeded the startup deadline")
        }
        launch.resumeApplied()
        if (primaryPlayer.playbackState == Player.STATE_READY) launch.playerReady(startPending)
    }

    /**
     * Seeks the session: on the extended timeline for a guided session (into
     * the voice, a hold or the tail), on the player otherwise.
     */
    private fun seekSession(position: Long) {
        isCompletionHandled = false
        if (extendsTimeline()) {
            // What was walked through up to here counts before the jump.
            listening.sample(sessionPositionMs(), sessionRunning(), playbackSpeed(), !sessionInSilence())
            if (cues.seekTo(position, beforeReady = !launch.canControl(startPending))) {
                listening.rebase(sessionPositionMs())
                updateNotification()
                // A seek within a hold or the tail moves no player event.
                sessionPlayer?.invalidate()
                return
            }
            // A position on the extended timeline is not one the voice has:
            // with no session to place it in (it has ended), nothing moves.
            return
        }
        primaryPlayer.seekTo(position)
    }

    override fun setSpeed(speed: Double) {
        primaryPlayer.setPlaybackSpeed(speed.toFloat())
    }

    override fun skip10SecondsForward() {
        seekBy(SEEK_INTERVAL_MS)
    }

    override fun skip10SecondsBackward() {
        seekBy(-SEEK_INTERVAL_MS)
    }

    private fun seekBy(deltaMs: Long) {
        if (!::primaryPlayer.isInitialized || !launch.canControl(startPending)) return

        val currentPosition = sessionPositionMs()
        val targetPosition = if (deltaMs > 0) {
            val duration = sessionDurationMs()
            if (duration == C.TIME_UNSET) return
            minOf(currentPosition + deltaMs, duration)
        } else {
            maxOf(currentPosition + deltaMs, 0L)
        }

        seekSession(targetPosition)
    }

    override fun setRepeatMode(mode: RepeatMode) {
        Log.d(TAG, "🔊 Setting repeat mode to: $mode")
        currentRepeatMode = mode
        // stop() retains both the old item and playWhenReady. A replacement
        // consumes the mode in playAudio, never by preparing that old queue.
        if (notificationOwner == null || !launch.canUseQueue(startPending)) return

        if (::primaryPlayer.isInitialized) {
            val currentMediaItem = primaryPlayer.currentMediaItem
            if (currentMediaItem == null) {
                Log.d(TAG, "🔊 No media item currently loaded, repeat mode will be applied when media is loaded")
                return
            }

            // Get current position to restore after rebuilding playlist
            val currentPosition = primaryPlayer.currentPosition
            val wasPlaying = primaryPlayer.isPlaying

            // Rebuild playlist based on repeat mode
            resetPrimaryQueue()
            configurePrimaryPlaylist(currentMediaItem, mode)

            // Restore playback state
            primaryPlayer.prepare()
            if (wasPlaying) {
                primaryPlayer.seekTo(currentPosition)
                primaryPlayer.play()
            } else {
                primaryPlayer.seekTo(currentPosition)
            }
        }
    }

    // The cue channel is installed even before the service registers. An
    // undelivered launch must still promote before retiring in onStartCommand.
    fun abortStart() {
        val id = launch.abort() ?: return
        handler.removeCallbacks(pendingFinish)
        try {
            stopAudio()
        } catch (e: Exception) {
            Log.e(TAG, "Failed to stop abandoned playback", e)
            clearNotification()
        } finally {
            stopSelfResult(id)
        }
    }

    override fun stopAudio() {
        launch.stopPlayback()
        notificationOwner = null
        cancelSleepTimer()
        sampleListeningFromPlayer()
        persistListening(force = true)
        sessionBells.disable()
        cues.stop()
        isCompletionHandled = false
        retireMediaSession()
        resetPrimaryQueue()
        backgroundMusicPlayer.stop()
        clearNotification()
        stopPositionUpdates()
    }

    override fun playPauseAudio() {
        if (notificationOwner == null || !launch.canControl(startPending)) return
        Log.d(TAG, "🔊 playPauseAudio called")
        try {
            // Check if player is initialized and in a valid state
            if (!::primaryPlayer.isInitialized) {
                Log.e(TAG, "❌ Primary player not initialized")
                return
            }

            // The countdown and the silence have no player to pause: hold their clock.
            if (cues.toggleHold()) {
                // Paused, then sent into silence, the voice gave up focus: take it back.
                if (cues.isHoldRunning()) requestAudioFocus()
                if (::backgroundMusicPlayer.isInitialized) {
                    if (cues.isHoldRunning()) {
                        if (backgroundSoundUri != null) backgroundMusicPlayer.play()
                    } else backgroundMusicPlayer.pause()
                }
                noteSessionRunningChanged()
                updateNotification()
                sessionPlayer?.invalidate()
                return
            }
            isCompletionHandled = false
            
            if (primaryPlayer.isPlaying) {
                Log.d(TAG, "🔊 Pausing primary player")
                primaryPlayer.pause()
                // Also pause background sound
                if (backgroundMusicPlayer.isPlaying) {
                    Log.d(TAG, "🔊 Also pausing background sound")
                    backgroundMusicPlayer.pause()
                }
            } else {
                Log.d(TAG, "🔊 Playing primary player")
                
                // Check player state before attempting to play
                val playbackState = primaryPlayer.playbackState
                if (playbackState == Player.STATE_IDLE || playbackState == Player.STATE_ENDED) {
                    Log.w(TAG, "⚠️ Player is in $playbackState state, cannot play. Need to prepare first.")
                    return
                }

                // Request audio focus before playing
                requestAudioFocus()

                primaryPlayer.play()
                if (backgroundSoundUri != null) playBackgroundSound()
            }
        } catch (e: Exception) {
            Log.e(TAG, "❌ Error in playPauseAudio: ${e.message}")
            e.printStackTrace()
        }
    }

    private fun requestAudioFocus(): Boolean {
        try {
            if (hasAudioFocus) {
                Log.d(TAG, "🔊 Already have audio focus, not requesting again")
                return true
            }

            Log.d(TAG, "🔊 Requesting audio focus")
            val audioManager = getSystemService(Context.AUDIO_SERVICE) as AudioManager

            val audioAttributes = android.media.AudioAttributes.Builder()
                .setUsage(android.media.AudioAttributes.USAGE_MEDIA)
                .setContentType(android.media.AudioAttributes.CONTENT_TYPE_MUSIC)
                .build()

            val focusRequest = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
                .setAudioAttributes(audioAttributes)
                .setOnAudioFocusChangeListener { focusChange ->
                    Log.d(TAG, "🔊 Audio focus changed to: $focusChange")
                    when (focusChange) {
                        AudioManager.AUDIOFOCUS_GAIN -> {
                            Log.d(TAG, "🔊 Audio focus GAINED")
                            hasAudioFocus = true
                            if (::primaryPlayer.isInitialized) {
                                // Restore volume
                                primaryPlayer.volume = 1f

                                // Resume playback if we should be playing
                                if (primaryPlayer.playWhenReady && !primaryPlayer.isPlaying &&
                                    primaryPlayer.playbackState != Player.STATE_IDLE &&
                                    primaryPlayer.playbackState != Player.STATE_ENDED
                                ) {
                                    Log.d(TAG, "🔊 Resuming playback after gaining focus")
                                    primaryPlayer.play()
                                }
                            }
                        }

                        AudioManager.AUDIOFOCUS_LOSS -> {
                            Log.d(TAG, "🔊 Audio focus LOST")
                            hasAudioFocus = false
                            // Do NOT pause the primary player on audio focus loss
                            // Just lower the volume to be polite to other apps
                            if (::primaryPlayer.isInitialized && primaryPlayer.isPlaying) {
                                primaryPlayer.volume = 0.3f
                            }
                        }

                        AudioManager.AUDIOFOCUS_LOSS_TRANSIENT -> {
                            Log.d(TAG, "🔊 Audio focus LOST TRANSIENT")
                            // Do NOT pause the primary player on transient focus loss
                            // Just lower the volume to be polite to other apps
                            if (::primaryPlayer.isInitialized && primaryPlayer.isPlaying) {
                                primaryPlayer.volume = 0.3f
                            }
                        }

                        AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK -> {
                            Log.d(TAG, "🔊 Audio focus LOST TRANSIENT (CAN DUCK)")
                            if (::primaryPlayer.isInitialized) {
                                Log.d(TAG, "🔊 Ducking volume due to transient focus loss")
                                primaryPlayer.volume = 0.2f
                            }
                        }
                    }
                }
                .build()

            val result = audioManager.requestAudioFocus(focusRequest)
            hasAudioFocus = result == AudioManager.AUDIOFOCUS_REQUEST_GRANTED

            Log.d(
                TAG,
                "🔊 Audio focus request result: $result (${if (hasAudioFocus) "GRANTED" else "DENIED"})"
            )
            
            return hasAudioFocus
        } catch (e: Exception) {
            Log.e(TAG, "❌ Error requesting audio focus: ${e.message}")
            e.printStackTrace()
            return false
        }
    }

    private fun abandonAudioFocus() {
        if (hasAudioFocus) {
            val audioManager = getSystemService(Context.AUDIO_SERVICE) as AudioManager
            audioManager.abandonAudioFocusRequest(
                AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
                    .setAudioAttributes(
                        android.media.AudioAttributes.Builder()
                            .setUsage(android.media.AudioAttributes.USAGE_MEDIA)
                            .setContentType(android.media.AudioAttributes.CONTENT_TYPE_MUSIC)
                            .build()
                    )
                    .build()
            )
            hasAudioFocus = false
        }
    }

    private fun syncBackgroundWithPrimaryState() {
        if (!::primaryPlayer.isInitialized || !::backgroundMusicPlayer.isInitialized) {
            return
        }
        // The voice is stopped for a hold or the tail; the background sound plays through it.
        if (::cues.isInitialized && cues.isSilent) return

        try {
            // If primary is playing, ensure background is playing too
            if (primaryPlayer.isPlaying && backgroundSoundUri != null) {
                if (!backgroundMusicPlayer.isPlaying) {
                    Log.d(TAG, "🔊 Syncing background sound - playing")
                    playBackgroundSound()
                }
            }
            // If primary is paused/stopped, pause background too
            else if (backgroundMusicPlayer.isPlaying) {
                Log.d(TAG, "🔊 Syncing background sound - pausing")
                backgroundMusicPlayer.pause()
            }
        } catch (e: Exception) {
            Log.e(TAG, "❌ Error syncing background with primary: ${e.message}")
        }
    }

    // Player creation in onCreate precedes channel registration in
    // onStartCommand. Only report ready for the current Flutter engine.
    fun isReady(): Boolean =
        !startPending && launch.registered && isServiceFullyInitialized && meditoAudioApi != null &&
            flutterEngine === FlutterEngineCache.getInstance().get(MainActivity.ENGINE_ID)

    // ---- Cue system (meditejo/cues channel) ----------------------------------

    fun configureCues(args: Map<*, *>) {
        if (!::cues.isInitialized) throw IllegalStateException("Service not fully initialized")
        // A Customize edit after the session ended changes nothing now: it must
        // not cut the autoplay interlude or its hold short.
        if (args["update"] == true && cues.phase == CueEngine.Phase.ENDED) return
        sessionBells.disable()
        if (args["update"] != true) {
            launch.expectResume((args["startPositionMs"] as? Number)?.toLong() ?: 0L)
        }
        // Initial configuration precedes replacing the old Media3 queue.
        // Use this request's mode when mapping Resume across silent holds.
        cues.configure(CueConfig.fromMap(args), repeats = currentRepeatMode != RepeatMode.NONE)
    }

    fun holdInterlude(seconds: Int, ready: () -> Unit) {
        // Only a session that has just ended has an interlude: a late call
        // must not hold, and later finish, a session started since.
        if (!::cues.isInitialized || cues.phase != CueEngine.Phase.ENDED) { ready(); return }
        handler.removeCallbacks(pendingFinish)
        cues.holdInterlude(seconds, ready)
        // Keep the foreground service alive while Dart resolves the next source.
        handler.postDelayed(pendingFinish, seconds.coerceIn(0, 30) * 1000L + 30_000L)
    }

    /** Dart will not autoplay: finish once the end bell has rung out. */
    fun endInterlude() {
        if (!::cues.isInitialized || !cues.endInterlude()) return
        handler.removeCallbacks(pendingFinish)
        handler.postDelayed(pendingFinish, cues.tailRemainingMs())
    }

    fun skipCountdown() { if (::cues.isInitialized) cues.skipCountdown() }

    // One main-thread turn. Stopping cues first would discard the extended
    // timeline. Returning the sample avoids sending a late player-state
    // callback to a replacement, even one playing the same file.
    fun stopWithPosition(): Map<String, Any>? = try {
        if (notificationOwner != null && launch.canSavePosition(startPending) && !cues.isTimer) {
            val track = trackFromCurrentMediaItem()
            mapOf(
                "trackId" to track.id,
                "fileId" to track.fileId,
                "positionMs" to sessionPositionMs(),
                "durationMs" to sessionDurationMs(),
            )
        } else null
    } finally {
        stopAudio()
    }

    private fun resumeReady(): Boolean =
        ::primaryPlayer.isInitialized && launch.resumeReady(
            primaryPlayer.playbackState == Player.STATE_READY,
            primaryPlayer.duration,
            primaryPlayer.isCurrentMediaItemSeekable,
        )

    fun cueState(): Map<String, Any?> = if (::cues.isInitialized) {
        cues.state() + mapOf(
            "heardMs" to listening.heardMs(),
            "completionSent" to completionSent,
            "resumeReady" to resumeReady(),
        )
    } else emptyMap()

    /** Android samples the player itself; the call reports whether 90% has been heard. */
    fun sampleListening(): Boolean {
        if (!::primaryPlayer.isInitialized) return false
        sampleListeningFromPlayer()
        return completionSent || listening.completed(currentDurationMs())
    }

    fun resetListening() {
        listening.reset()
        completionSent = false
    }

    // ---- Sleep timer (meditejo/cues channel) ---------------------------------
    //
    // Runs here, on the service's own clock, so it pauses the session with the
    // screen off. Wall-clock: a pause by hand does not hold it. The voice fades
    // over the last SLEEP_FADE_MS, then the session pauses as the pause button
    // would (a pause, not an ending) and the volume is put back.

    private var sleepAtMs = 0L
    private var sleepFromVolume = -1f

    private val sleepTick = object : Runnable {
        override fun run() {
            val left = sleepRemainingMs()
            if (sleepAtMs == 0L) return
            if (left <= 0L) {
                sleepAtMs = 0L
                if (::primaryPlayer.isInitialized && sessionRunning()) playPauseAudio()
                restoreSleepVolume()
                sessionPlayer?.invalidate()
                return
            }
            if (left <= SLEEP_FADE_MS && ::primaryPlayer.isInitialized) {
                if (sleepFromVolume < 0f) sleepFromVolume = primaryPlayer.volume
                primaryPlayer.volume = sleepFromVolume * (left.toFloat() / SLEEP_FADE_MS)
            }
            handler.postDelayed(this, if (left > SLEEP_FADE_MS) left - SLEEP_FADE_MS else SLEEP_STEP_MS)
        }
    }

    /** Pauses the session in [delayMs], fading the voice out over its last seconds. */
    fun setSleepTimer(delayMs: Long) {
        cancelSleepTimer()
        if (delayMs <= 0L) return
        sleepAtMs = SystemClock.elapsedRealtime() + delayMs
        handler.postDelayed(sleepTick, (delayMs - SLEEP_FADE_MS).coerceAtLeast(0L))
    }

    fun cancelSleepTimer() {
        handler.removeCallbacks(sleepTick)
        sleepAtMs = 0L
        restoreSleepVolume()
    }

    fun sleepRemainingMs(): Long =
        if (sleepAtMs == 0L) 0L else (sleepAtMs - SystemClock.elapsedRealtime()).coerceAtLeast(0L)

    private fun restoreSleepVolume() {
        if (sleepFromVolume >= 0f && ::primaryPlayer.isInitialized) {
            primaryPlayer.volume = sleepFromVolume
        }
        sleepFromVolume = -1f
    }

    companion object {
        // Main-thread only. A stop can precede creation of the service.
        private const val START_TOKEN = "meditejo.startToken"
        private var startToken = 0L
        private var startPending = false
        private var startDeadlineMs = 0L

        fun markStart(intent: Intent) {
            startPending = true
            // Mirrors AndroidPlaybackStart.budget from the service request.
            startDeadlineMs = SystemClock.elapsedRealtime() + 10_000L
            intent.putExtra(START_TOKEN, ++startToken)
        }

        fun cancelPendingStart() {
            startPending = false
            startToken++
        }

        private const val SLEEP_FADE_MS = 10_000L
        private const val SLEEP_STEP_MS = 200L

        /** The live service, for the cue and readiness channels. Main thread only. */
        @Volatile var instance: AudioPlayerService? = null
            private set

        const val CHANNEL_ID = "medito_reminder_channel"
        const val NOTIFICATION_ID = 101011
        private const val TAG = "MeditoAudioService"
        const val ACTION_PLAY_PAUSE = "io.github.beejsbj.meditejo.ACTION_PLAY_PAUSE"
        const val ACTION_SKIP_FORWARD = "io.github.beejsbj.meditejo.ACTION_SKIP_FORWARD"
        const val ACTION_SKIP_BACKWARD = "io.github.beejsbj.meditejo.ACTION_SKIP_BACKWARD"
        private const val KEY_ARTIST_URL = "artistUrl"
        private const val KEY_FILE_ID = "fileId"
        private const val SEEK_INTERVAL_MS = 15_000L
    }
}
