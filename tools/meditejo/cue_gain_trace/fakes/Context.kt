package android.content

import android.content.res.AssetFileDescriptor
import android.media.AudioManager
import android.os.PowerManager
import java.io.File
import java.io.InputStream

open class Context {
    companion object {
        const val POWER_SERVICE = "power"
        const val AUDIO_SERVICE = "audio"
    }

    val audio = AudioManager()
    val assets = Assets()
    val dataDir: File get() = error("No file access")
    val cacheDir: File get() = error("No file access")
    fun getSystemService(name: String): Any = when (name) {
        POWER_SERVICE -> PowerManager()
        AUDIO_SERVICE -> audio
        else -> error(name)
    }

    class Assets {
        fun openFd(key: String) = AssetFileDescriptor(key)
        fun open(key: String): InputStream = error(key)
    }
}
