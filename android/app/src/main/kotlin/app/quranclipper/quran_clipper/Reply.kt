package app.quranclipper.quran_clipper

import android.os.Handler
import android.os.Looper
import android.util.Log
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.ThreadFactory
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

/**
 * Answers a Flutter method call exactly once, from any thread. A second
 * answer is ignored instead of crashing the app, and a failure to deliver
 * (the Flutter engine has gone) is logged instead of thrown.
 */
class Reply(private val result: MethodChannel.Result) {
    private val answered = AtomicBoolean(false)

    fun success(value: Any?) {
        if (answered.compareAndSet(false, true)) post { result.success(value) }
    }

    fun error(code: String, message: String?, details: Any? = null) {
        if (answered.compareAndSet(false, true)) post { result.error(code, message, details) }
    }

    fun notImplemented() {
        if (answered.compareAndSet(false, true)) post { result.notImplemented() }
    }

    private fun post(block: () -> Unit) {
        mainHandler.post {
            try {
                block()
            } catch (t: Throwable) {
                Log.w("QuranClipper", "Could not deliver a reply to Flutter", t)
            }
        }
    }

    companion object {
        val mainHandler = Handler(Looper.getMainLooper())
    }
}

/** Names worker threads and lets the process exit while they're idle. */
fun daemonThreads(name: String): ThreadFactory {
    val count = AtomicInteger()
    return ThreadFactory { runnable ->
        Thread(runnable, "$name-${count.incrementAndGet()}").apply { isDaemon = true }
    }
}
