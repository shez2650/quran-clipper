package app.quranclipper.quran_clipper

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.ContentResolver
import android.content.Intent
import android.content.Context
import android.os.Handler
import android.os.Looper
import android.net.Uri
import android.provider.DocumentsContract
import android.util.Log
import android.webkit.MimeTypeMap
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream
import java.io.IOException
import java.util.Locale
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

/**
 * "Save to…" for finished exports, behind the `quran_clipper/file_save`
 * channel. The system picker chooses where; the file is then streamed there
 * 64 KB at a time on a background thread, so even a multi-gigabyte WAV or MP4
 * never has to fit in memory.
 *
 * `saveFile` asks where to put one file. `saveFiles` asks once for a folder
 * and puts a whole set of files in a new folder inside it.
 */
class FileSaveChannel(private var activity: Activity?, private val channel: MethodChannel) {
    /** A save waiting for the user to choose where. */
    private sealed class Pending(val requestCode: Int, val reply: Reply)
    private class OneFile(val source: File, reply: Reply) : Pending(FILE_REQUEST, reply)
    private class FileSet(val sources: List<File>, val folderName: String, reply: Reply) :
        Pending(FOLDER_REQUEST, reply)

    private var pending: Pending? = null
    private var validating: Reply? = null
    private val main = Handler(Looper.getMainLooper())

    init {
        channel.setMethodCallHandler { call, result -> handle(call, Reply(result)) }
    }

    private fun handle(call: MethodCall, reply: Reply) {
        when (call.method) {
            "saveFile" -> saveFile(call, reply)
            "saveFiles" -> saveFiles(call, reply)
            else -> reply.notImplemented()
        }
    }

    private fun saveFile(call: MethodCall, reply: Reply) {
        val sourcePath = call.argument<String>("sourcePath")
        val fileName = call.argument<String>("fileName")
        val mimeType = call.argument<String>("mimeType") ?: "application/octet-stream"
        val host = activity
        if (sourcePath == null || fileName.isNullOrBlank() || host == null) {
            reply.error("invalid_request", "Nothing to save")
            return
        }
        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT)
            .addCategory(Intent.CATEGORY_OPENABLE)
            .setType(mimeType)
            .putExtra(Intent.EXTRA_TITLE, fileName)
        validate(host, intent, reply) { app -> OneFile(ownFile(app, sourcePath), reply) }
    }

    private fun saveFiles(call: MethodCall, reply: Reply) {
        val sourcePaths = call.argument<List<String>>("sourcePaths")
        val folderName = call.argument<String>("folderName")
        val host = activity
        if (sourcePaths.isNullOrEmpty() || folderName.isNullOrBlank() || host == null) {
            reply.error("invalid_request", "Nothing to save")
            return
        }
        validate(host, Intent(Intent.ACTION_OPEN_DOCUMENT_TREE), reply) { app ->
            FileSet(sourcePaths.map { ownFile(app, it) }, folderName, reply)
        }
    }

    private fun validate(host: Activity, intent: Intent, reply: Reply, prepare: (Context) -> Pending) {
        if (pending != null || validating != null) {
            reply.error("busy", "Another file is being saved")
            return
        }
        validating = reply
        val app = host.applicationContext
        copier.execute {
            val result = runCatching { prepare(app) }
            main.post {
                if (validating !== reply) return@post
                validating = null
                if (activity !== host || host.isFinishing || host.isDestroyed) {
                    reply.error("cancelled", "The app was closed")
                } else {
                    result.fold(
                        onSuccess = { ask(host, intent, it) },
                        onFailure = { reply.error((it as? InvalidSource)?.code ?: "save_failed", it.message ?: it.toString()) },
                    )
                }
            }
        }
    }

    private class InvalidSource(val code: String, message: String) : IOException(message)

    private fun ownFile(app: Context, path: String): File {
        val source = AppStorage.inside(app, path)
            ?: throw InvalidSource("invalid_request", "Only the app's own files can be saved")
        if (!source.isFile) throw InvalidSource("missing_file", "The file is no longer there")
        return source
    }

    /** Opens the system picker [intent]; [job] carries on once it's answered. */
    private fun ask(host: Activity, intent: Intent, job: Pending) {
        if (pending != null) {
            job.reply.error("busy", "Another file is being saved")
            return
        }
        pending = job
        try {
            host.startActivityForResult(intent, job.requestCode)
        } catch (e: ActivityNotFoundException) {
            pending = null
            job.reply.error("no_picker", "This device has no app for choosing where to save files")
        } catch (e: RuntimeException) {
            pending = null
            job.reply.error("save_failed", e.message ?: e.toString())
        }
    }

    /** True when [requestCode] was one of this channel's pickers. */
    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != FILE_REQUEST && requestCode != FOLDER_REQUEST) return false
        val job = pending?.takeIf { it.requestCode == requestCode } ?: return true
        pending = null
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK) {
            job.reply.success(mapOf("status" to "cancelled"))
            return true
        }
        if (uri == null || uri.scheme != "content" || uri.authority.isNullOrBlank()) {
            job.reply.error("save_failed", "Invalid storage location")
            return true
        }
        val resolver = activity?.applicationContext?.contentResolver
        if (resolver == null) {
            job.reply.error("save_failed", "The app was closed")
            return true
        }
        try {
            copier.execute {
                when (job) {
                    is OneFile -> copy(resolver, job, uri)
                    is FileSet -> copyAll(resolver, job, uri)
                }
            }
        } catch (t: Throwable) {
            job.reply.error("save_failed", t.message ?: t.toString())
        }
        return true
    }

    private fun copy(resolver: ContentResolver, job: OneFile, uri: Uri) {
        try {
            val copied = write(resolver, job.source, uri)
            job.reply.success(mapOf("status" to "saved", "uri" to uri.toString(), "bytes" to copied))
        } catch (t: Throwable) {
            // Don't leave a half-written file where the user chose to save it.
            job.reply.error(if (remove(resolver, uri)) "save_failed" else "partly_saved", t.message ?: t.toString())
        }
    }

    private fun copyAll(resolver: ContentResolver, job: FileSet, tree: Uri) {
        fun uri(id: String) = DocumentsContract.buildDocumentUriUsingTree(tree, id)
        val docs = DocumentSet(
            list = { children(resolver, tree, it) },
            create = { parent, name, mime ->
                val result = DocumentsContract.createDocument(resolver, uri(parent), mime, name)
                    ?: throw IOException("Could not create $name")
                if (result.authority != tree.authority || result.scheme != "content") throw IOException("Invalid provider")
                DocumentsContract.getDocumentId(result)
            },
            delete = { remove(resolver, uri(it)) },
        )
        try {
            val target = docs.start(DocumentsContract.getTreeDocumentId(tree), job.folderName, DocumentsContract.Document.MIME_TYPE_DIR)
            for (source in job.sources) {
                val file = docs.file(source.name, mimeTypeOf(source))
                write(resolver, source, uri(file.id))
            }
            job.reply.success(mapOf("status" to "saved", "folder" to target.name, "uri" to uri(target.id).toString()))
        } catch (t: Throwable) {
            val left = docs.rollback()
            job.reply.error(if (left == null) "save_failed" else "partly_saved", t.message ?: t.toString(), left)
        }
    }

    /** Streams [source] into the document at [uri] and returns its size. */
    private fun write(resolver: ContentResolver, source: File, uri: Uri): Long {
        var copied = 0L
        FileInputStream(source).use { input ->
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
        if (copied != source.length()) throw IOException("Only $copied of ${source.length()} bytes were saved")
        return copied
    }

    private fun remove(resolver: ContentResolver, uri: Uri): Boolean = try {
        DocumentsContract.deleteDocument(resolver, uri)
    } catch (e: Exception) {
        Log.w(TAG, "Could not remove a partly saved file", e)
        false
    }

    private fun children(resolver: ContentResolver, tree: Uri, parent: String): List<Document> {
        val uri = DocumentsContract.buildChildDocumentsUriUsingTree(tree, parent)
        val columns = arrayOf(DocumentsContract.Document.COLUMN_DOCUMENT_ID,
            DocumentsContract.Document.COLUMN_DISPLAY_NAME, DocumentsContract.Document.COLUMN_MIME_TYPE)
        return resolver.query(uri, columns, null, null, null)?.use { cursor ->
            if (cursor.extras.getBoolean(DocumentsContract.EXTRA_LOADING) || cursor.extras.containsKey(DocumentsContract.EXTRA_ERROR)) {
                throw IOException("Incomplete folder listing")
            }
            val result = mutableListOf<Document>()
            val id = cursor.getColumnIndexOrThrow(columns[0])
            val name = cursor.getColumnIndexOrThrow(columns[1])
            val mime = cursor.getColumnIndexOrThrow(columns[2])
            while (cursor.moveToNext()) {
                if (cursor.isNull(id) || cursor.isNull(name) || cursor.isNull(mime)) throw IOException("Incomplete document")
                result.add(Document(cursor.getString(id), cursor.getString(name),
                    cursor.getString(mime) == DocumentsContract.Document.MIME_TYPE_DIR))
            }
            result
        } ?: throw IOException("Could not list the chosen folder")
    }

    /**
     * The type this Android version itself gives the file's extension. With
     * any other, its storage adds a second extension to the name it's given.
     */
    private fun mimeTypeOf(file: File): String =
        MimeTypeMap.getSingleton().getMimeTypeFromExtension(file.extension.lowercase(Locale.ROOT))
            ?: "application/octet-stream"

    fun detach() {
        activity = null
        validating?.error("cancelled", "The app was closed")
        validating = null
        pending?.reply?.error("cancelled", "The app was closed")
        pending = null
        channel.setMethodCallHandler(null)
    }

    companion object {
        private const val TAG = "QuranClipper"
        private const val FILE_REQUEST = 0x5143
        private const val FOLDER_REQUEST = 0x5144
        private val copier: ExecutorService = Executors.newSingleThreadExecutor(daemonThreads("qc-file-save"))
    }
}
