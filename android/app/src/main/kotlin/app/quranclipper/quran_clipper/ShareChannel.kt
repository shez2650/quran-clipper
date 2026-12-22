package app.quranclipper.quran_clipper

import android.content.ContentResolver
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.CancellationSignal
import android.os.OperationCanceledException
import android.os.SystemClock
import android.provider.OpenableColumns
import android.system.ErrnoException
import android.system.Os
import android.system.OsConstants
import android.system.StructPollfd
import android.util.Log
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileDescriptor
import java.io.FileNotFoundException
import java.io.FileOutputStream
import java.io.IOException

/**
 * What other apps share to this one, behind the `quran_clipper/share` channel.
 *
 * A share is only noted when its intent arrives: nothing is opened, so a slow
 * or missing provider can't hold up the main thread. Flutter collects it with
 * `take`, then asks for a `copy`, which runs on a thread of its own and can be
 * stopped with `cancel`. The copy lands under a generated name in a private
 * folder, on the same volume as the projects, for Flutter to move into place.
 */
class ShareChannel(context: Context, private val channel: MethodChannel) {
    private val app = context.applicationContext
    private val folder = File(app.noBackupFilesDir, "shared-imports")

    /** The latest share not collected yet. Main thread only. */
    private var pending: Map<String, String?>? = null

    /** Copies not answered yet, by request ID. Main thread only. */
    private val jobs = HashMap<String, Job>()

    init {
        // Whatever an earlier run left half done. Listed now, before any new
        // copy can start, and removed in the background.
        val leftovers = folder.listFiles().orEmpty()
        if (leftovers.isNotEmpty()) threads.newThread { leftovers.forEach { it.delete() } }.start()
        channel.setMethodCallHandler { call, result -> handle(call, Reply(result)) }
    }

    private class Cancelled : Exception("Cancelled")
    private class Incomplete : IOException("The file was cut short")

    private class Job(val reply: Reply, val target: File) {
        val signal = CancellationSignal()
        private var cancelled = false

        /** Creates the target, unless the job was cancelled first. */
        @Synchronized
        fun open(): FileOutputStream {
            throwIfCancelled()
            return FileOutputStream(target)
        }

        @Synchronized
        fun throwIfCancelled() {
            if (cancelled) throw Cancelled()
        }

        /**
         * Answers and tidies up at once, even while the provider keeps the
         * worker waiting; the worker stops as soon as it gets control back.
         */
        fun cancel() {
            synchronized(this) {
                cancelled = true
                target.delete()
            }
            reply.error("cancelled", "Cancelled")
            try {
                signal.cancel()
            } catch (e: RuntimeException) {
                Log.w(TAG, "Could not tell the other app to stop", e)
            }
        }
    }

    /** Notes [intent] if it shares something, and tells Flutter. */
    fun offer(intent: Intent?) {
        if (intent?.action != Intent.ACTION_SEND) return
        pending = try {
            val text = intent.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString()
            val uri = if (intent.type?.startsWith("text/") == true) null else streamOf(intent)
            mapOf("uri" to uri?.toString(), "text" to text)
        } catch (e: RuntimeException) {
            // Extras from another app may not even unpack.
            Log.w(TAG, "Could not read what was shared", e)
            mapOf("uri" to null, "text" to null)
        }
        channel.invokeMethod("shared", null)
    }

    @Suppress("DEPRECATION")
    private fun streamOf(intent: Intent): Uri? =
        intent.getParcelableExtra(Intent.EXTRA_STREAM) as? Uri
            ?: intent.clipData?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.uri

    private fun handle(call: MethodCall, reply: Reply) {
        when (call.method) {
            "take" -> {
                reply.success(pending)
                pending = null
            }
            "copy" -> copy(call.argument<String>("requestId"), call.argument<String>("uri"), reply)
            "cancel" -> {
                jobs.remove(call.argument<String>("requestId"))?.cancel()
                reply.success(null)
            }
            else -> reply.notImplemented()
        }
    }

    private fun copy(requestId: String?, address: String?, reply: Reply) {
        if (requestId == null || !requestIdPattern.matches(requestId) || jobs.containsKey(requestId) || address == null) {
            reply.error("invalid_request", "Nothing to copy")
            return
        }
        val uri = Uri.parse(address)
        // A file path from another app could name this app's own private files.
        if (uri.scheme != ContentResolver.SCHEME_CONTENT) {
            reply.error("unavailable", "Unsupported address")
            return
        }
        val job = Job(reply, File(folder, "$requestId.part"))
        jobs[requestId] = job
        // One thread each: a provider that never answers a cancelled copy must
        // not hold up the next one.
        try {
            threads.newThread { run(requestId, job, uri) }.start()
        } catch (t: Throwable) {
            jobs.remove(requestId)
            reply.error("failed", t.message ?: t.toString())
        }
    }

    private fun run(requestId: String, job: Job, uri: Uri) {
        try {
            val name = transfer(requestId, job, uri)
            synchronized(job) {
                job.throwIfCancelled()
                job.reply.success(mapOf("path" to job.target.path, "name" to name))
            }
        } catch (t: Throwable) {
            job.target.delete()
            // Ignored when it was cancelled: that has been answered already.
            job.reply.error(codeFor(t), t.message ?: t.toString())
        } finally {
            Reply.mainHandler.post { if (jobs[requestId] === job) jobs.remove(requestId) }
        }
    }

    /** Copies [uri] into the job's target and returns its display name. */
    private fun transfer(requestId: String, job: Job, uri: Uri): String? {
        val resolver = app.contentResolver
        val (name, listedSize) = describe(resolver, uri, job.signal)
        job.throwIfCancelled()
        report(requestId, name, 0, listedSize)
        val source = resolver.openAssetFileDescriptor(uri, "r", job.signal)
            ?: throw FileNotFoundException("The other app did not open the file")
        source.use {
            // The open file knows its size better than the listing does.
            val size = source.length.takeIf { it >= 0 } ?: listedSize
            if (!folder.isDirectory && !folder.mkdirs() && !folder.isDirectory) {
                throw IOException("Could not create a folder for the copy")
            }
            var copied = 0L
            source.createInputStream().use { input ->
                job.open().use { output ->
                    val buffer = ByteArray(256 * 1024)
                    var reportedAt = 0L
                    while (true) {
                        waitForData(source.fileDescriptor, job)
                        val n = input.read(buffer)
                        if (n < 0) break
                        output.write(buffer, 0, n)
                        copied += n
                        val now = SystemClock.elapsedRealtime()
                        if (now - reportedAt >= 100) {
                            reportedAt = now
                            report(requestId, name, copied, size)
                        }
                    }
                }
                // Tells a finished stream from one whose app gave up.
                val file = source.parcelFileDescriptor
                if (file.canDetectErrors()) file.checkError()
            }
            if (copied == 0L || copied < size) throw Incomplete()
        }
        return name
    }

    /** The name and size (or -1) the provider lists. Both are optional. */
    private fun describe(resolver: ContentResolver, uri: Uri, signal: CancellationSignal): Pair<String?, Long> {
        try {
            val columns = arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE)
            resolver.query(uri, columns, null, null, null, signal)?.use { cursor ->
                if (!cursor.moveToFirst()) return null to -1L
                val name = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                val size = cursor.getColumnIndex(OpenableColumns.SIZE)
                return Pair(
                    if (name < 0 || cursor.isNull(name)) null else cursor.getString(name),
                    if (size < 0 || cursor.isNull(size)) -1L else cursor.getLong(size).takeIf { it > 0 } ?: -1L,
                )
            }
        } catch (e: OperationCanceledException) {
            throw e
        } catch (e: RuntimeException) {
            // Some providers only support opening the file.
            Log.w(TAG, "The other app did not describe the file", e)
        }
        return null to -1L
    }

    /**
     * Waits until [source] has something to read (or has ended), noticing a
     * cancelled job while a slow app has nothing to send.
     */
    private fun waitForData(source: FileDescriptor, job: Job) {
        val poll = StructPollfd().apply {
            fd = source
            events = OsConstants.POLLIN.toShort()
        }
        while (true) {
            job.throwIfCancelled()
            try {
                if (Os.poll(arrayOf(poll), 200) > 0) return
            } catch (e: ErrnoException) {
                if (e.errno != OsConstants.EINTR) throw IOException(e.message, e)
            }
        }
    }

    private fun codeFor(t: Throwable): String {
        if (generateSequence(t) { it.cause }.take(8).any { it is ErrnoException && it.errno == OsConstants.ENOSPC }) {
            return "no_space"
        }
        return when (t) {
            is Cancelled, is OperationCanceledException -> "cancelled"
            is Incomplete -> "incomplete"
            is FileNotFoundException, is SecurityException -> "unavailable"
            else -> "failed"
        }
    }

    private fun report(requestId: String, name: String?, copied: Long, size: Long) {
        Reply.mainHandler.post {
            // Not after a cancel, nor once Flutter has gone.
            if (jobs.containsKey(requestId)) {
                channel.invokeMethod(
                    "progress",
                    mapOf("requestId" to requestId, "name" to name, "copied" to copied, "size" to size),
                )
            }
        }
    }

    /** Stops everything: the Flutter side that asked for it is going away. */
    fun detach() {
        channel.setMethodCallHandler(null)
        val stopping = jobs.values.toList()
        jobs.clear()
        stopping.forEach { it.cancel() }
    }

    companion object {
        private const val TAG = "QuranClipper"
        private val requestIdPattern = Regex("^[A-Za-z0-9_-]{1,64}$")
        private val threads = daemonThreads("qc-share")
    }
}
