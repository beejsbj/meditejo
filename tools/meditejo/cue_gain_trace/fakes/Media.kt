package android.media

import android.content.res.AssetFileDescriptor
import android.os.Handler
import android.os.Looper

class AudioAttributes {
    companion object {
        const val USAGE_MEDIA = 1
        const val CONTENT_TYPE_MUSIC = 2
        const val CONTENT_TYPE_SONIFICATION = 4
    }
    class Builder {
        fun setUsage(value: Int) = this
        fun setContentType(value: Int) = this
        fun build() = AudioAttributes()
    }
}

class AudioFocusRequest(val listener: (Int) -> Unit) {
    class Builder(gain: Int) {
        private lateinit var listener: (Int) -> Unit
        fun setAudioAttributes(attributes: AudioAttributes) = this
        fun setOnAudioFocusChangeListener(callback: (Int) -> Unit) = apply { listener = callback }
        fun build() = AudioFocusRequest(listener)
    }
}

class AudioManager {
    companion object {
        const val AUDIOFOCUS_REQUEST_GRANTED = 1
        const val AUDIOFOCUS_GAIN = 1
        const val AUDIOFOCUS_LOSS = -1
        const val AUDIOFOCUS_LOSS_TRANSIENT = -2
        const val AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK = -3
    }

    val requests = mutableListOf<AudioFocusRequest>()
    val changes = mutableListOf<Int>()

    fun requestAudioFocus(request: AudioFocusRequest): Int {
        requests.add(request)
        return AUDIOFOCUS_REQUEST_GRANTED
    }

    fun inject(change: Int) {
        changes.add(change)
        requests.single().listener(change)
    }
}

class SoundPool {
    companion object {
        lateinit var onPlay: (String, Float, Float) -> Unit
    }

    class Builder {
        fun setMaxStreams(count: Int) = this
        fun setAudioAttributes(attributes: AudioAttributes) = this
        fun build() = SoundPool()
    }

    private val keys = mutableMapOf<Int, String>()
    private lateinit var loaded: (SoundPool, Int, Int) -> Unit
    fun setOnLoadCompleteListener(callback: (SoundPool, Int, Int) -> Unit) { loaded = callback }

    fun load(fd: AssetFileDescriptor, priority: Int): Int {
        val id = keys.size + 1
        keys[id] = fd.key
        // A short decode delay exercises the bank's pending start bell, too.
        Handler(Looper).postDelayed({ loaded(this, id, 0) }, 5)
        return id
    }
    fun load(path: String?, priority: Int): Int = error("Unexpected file access")
    fun play(id: Int, left: Float, right: Float, priority: Int, loop: Int, rate: Float): Int {
        onPlay(keys.getValue(id), left, right)
        return 1
    }
    fun unload(id: Int) { keys.remove(id) }
    fun autoPause() { error("Unexpected pause") }
    fun autoResume() {}
    fun release() {}
}

class MediaMetadataRetriever {
    companion object { const val METADATA_KEY_DURATION = 9 }
    fun setDataSource(fd: java.io.FileDescriptor, start: Long, length: Long) {}
    fun setDataSource(path: String?) {}
    fun extractMetadata(key: Int): String? = null
    fun release() {}
}
