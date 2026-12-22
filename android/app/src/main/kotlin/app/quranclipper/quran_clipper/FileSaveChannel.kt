package app.quranclipper.quran_clipper

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.ContentResolver
import android.content.Intent
import android.net.Uri
import android.provider.DocumentsContract
import android.util.Log
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream
import java.io.IOException
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

/**
 * "Save to…" for finished exports, behind the `quran_clipper/file_save`
 * channel. The system picker chooses where; the file is then streamed there
 * 64 KB at a time on a background thread, so even a multi-gigabyte WAV or MP4
 * never has to fit in memory.
 */
class FileSaveChannel(private var activity: Activity?, private val channel: MethodChannel) {
    private class Pending(val source: File, val reply: Reply)

    private var pending: Pending? = null

    init {
        channel.setMethodCallHandler { call, result -> handle(call, Reply(result)) }
    }

    private fun handle(call: MethodCall, reply: Reply) {
        if (call.method != "saveFile") {
            reply.notImplemented()
            return
        }
        val sourcePath = call.argument<String>("sourcePath")
        val fileName = call.argument<String>("fileName")
        val mimeType = call.argument<String>("mimeType") ?: "application/octet-stream"
        val host = activity
        if (sourcePath == null || fileName.isNullOrBlank() || host == null) {
            reply.error("invalid_request", "Nothing to save")
            return
        }
        // Only the app's own files (exports live in the project folders), so
        // this channel can never be used to copy anything else out.
        val source = AppStorage.inside(host.applicationContext, sourcePath)
        if (source == null) {
            reply.error("invalid_request", "Only the app's own files can be saved")
            return
        }
        if (!source.isFile) {
            reply.error("missing_file", "The file is no longer there")
            return
        }
        if (pending != null) {
            reply.error("busy", "Another file is being saved")
            return
        }
        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT)
            .addCategory(Intent.CATEGORY_OPENABLE)
            .setType(mimeType)
            .putExtra(Intent.EXTRA_TITLE, fileName)
        pending = Pending(source, reply)
        try {
            host.startActivityForResult(intent, REQUEST_CODE)
        } catch (e: ActivityNotFoundException) {
            pending = null
            reply.error("no_picker", "This device has no app for choosing where to save files")
        } catch (e: RuntimeException) {
            pending = null
            reply.error("save_failed", e.message ?: e.toString())
        }
    }

    /** True when [requestCode] was this channel's picker. */
    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != REQUEST_CODE) return false
        val job = pending ?: return true
        pending = null
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null) {
            job.reply.success(mapOf("status" to "cancelled"))
            return true
        }
        val resolver = activity?.applicationContext?.contentResolver
        if (resolver == null) {
            job.reply.error("save_failed", "The app was closed")
            return true
        }
        try {
            copier.execute { copy(resolver, job, uri) }
        } catch (t: Throwable) {
            job.reply.error("save_failed", t.message ?: t.toString())
        }
        return true
    }

    private fun copy(resolver: ContentResolver, job: Pending, uri: Uri) {
        try {
            var copied = 0L
            FileInputStream(job.source).use { input ->
                val output = resolver.openOutputStream(uri) ?: throw IOException("Could not open the chosen location")
                output.use {
                    val buffer = ByteArray(64 * 1024)
                    while (true) {
                        val n = input.read(buffer)
                        if (n < 0) break
                        it.write(buffer, 0, n)
                        copied += n
                    }
                    it.flush()
                }
            }
            if (copied != job.source.length()) throw IOException("Only $copied of ${job.source.length()} bytes were saved")
            job.reply.success(mapOf("status" to "saved", "uri" to uri.toString(), "bytes" to copied))
        } catch (t: Throwable) {
            // Don't leave a half-written file where the user chose to save it.
            try {
                DocumentsContract.deleteDocument(resolver, uri)
            } catch (e: Exception) {
                Log.w("QuranClipper", "Could not remove a partly saved file", e)
            }
            job.reply.error("save_failed", t.message ?: t.toString())
        }
    }

    fun detach() {
        activity = null
        pending?.reply?.error("cancelled", "The app was closed")
        pending = null
        channel.setMethodCallHandler(null)
    }

    companion object {
        private const val REQUEST_CODE = 0x5143
        private val copier: ExecutorService = Executors.newSingleThreadExecutor(daemonThreads("qc-file-save"))
    }
}
