package android.util

object Log {
    fun d(tag: String, message: String) {}
    fun w(tag: String, message: String) { error(message) }
    fun e(tag: String, message: String, cause: Throwable? = null) { throw AssertionError(message, cause) }
}
