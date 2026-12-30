package android.content.res

class AssetFileDescriptor(val key: String) {
    val fileDescriptor = java.io.FileDescriptor()
    val startOffset = 0L
    val length = 0L
    fun close() {}
}
