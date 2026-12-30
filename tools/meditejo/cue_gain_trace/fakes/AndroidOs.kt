package android.os

object SystemClock {
    var now = 0L
    fun elapsedRealtime() = now
}

object Looper {
    fun getMainLooper() = this
}

// Single-threaded virtual time. Execute posted callbacks in due-time order.
class Handler(looper: Looper) {
    companion object {
        private val pending = mutableListOf<Pair<Long, Runnable>>()

        fun advanceTo(target: Long) {
            while (true) {
                val next = pending.minByOrNull { it.first } ?: break
                if (next.first > target) break
                pending.remove(next)
                SystemClock.now = next.first
                next.second.run()
            }
            SystemClock.now = target
        }

        fun reset() {
            check(pending.isEmpty())
            SystemClock.now = 0
        }
    }

    fun removeCallbacks(task: Runnable) { pending.removeAll { it.second === task } }
    fun post(task: Runnable) = postDelayed(task, 0)
    fun postDelayed(task: Runnable, delay: Long) = pending.add(SystemClock.now + delay to task)
}

class PowerManager {
    companion object { const val PARTIAL_WAKE_LOCK = 1 }
    fun newWakeLock(level: Int, tag: String) = WakeLock()

    class WakeLock {
        val isHeld = false
        fun setReferenceCounted(value: Boolean) {}
        fun acquire(timeout: Long) {}
        fun release() {}
    }
}
