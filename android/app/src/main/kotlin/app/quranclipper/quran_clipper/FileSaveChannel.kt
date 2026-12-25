package app.quranclipper.quran_clipper

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.ContentResolver
import android.content.Intent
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
        val source = ownFile(host, sourcePath, reply) ?: return
        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT)
            .addCategory(Intent.CATEGORY_OPENABLE)
            .setType(mimeType)
            .putExtra(Intent.EXTRA_TITLE, fileName)
        ask(host, intent, OneFile(source, reply))
    }

    private fun saveFiles(call: MethodCall, reply: Reply) {
        val sourcePaths = call.argument<List<String>>("sourcePaths")
        val folderName = call.argument<String>("folderName")
        val host = activity
        if (sourcePaths.isNullOrEmpty() || folderName.isNullOrBlank() || host == null) {
            reply.error("invalid_request", "Nothing to save")
            return
        }
        val sources = sourcePaths.map { ownFile(host, it, reply) ?: return }
        ask(host, Intent(Intent.ACTION_OPEN_DOCUMENT_TREE), FileSet(sources, folderName, reply))
    }

    /**
     * The file at [path], or null once [reply] has been told why not. Only
     * the app's own files (exports live in the project folders), so this
     * channel can never be used to copy anything else out.
     */
    private fun ownFile(host: Activity, path: String, reply: Reply): File? {
        val source = AppStorage.inside(host.applicationContext, path)
        if (source == null) {
            reply.error("invalid_request", "Only the app's own files can be saved")
            return null
        }
        if (!source.isFile) {
            reply.error("missing_file", "The file is no longer there")
            return null
        }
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
            remove(resolver, uri)
            job.reply.error("save_failed", t.message ?: t.toString())
        }
    }

    /**
     * Copies the whole set into a new folder inside the chosen [tree]. All or
     * nothing: if one file can't be saved, those already copied are removed
     * again, so trying again never leaves half a set behind. Everything is
     * still in the app.
     */
    private fun copyAll(resolver: ContentResolver, job: FileSet, tree: Uri) {
        var folder: Uri? = null
        val made = ArrayList<Uri>()
        try {
            val chosen = DocumentsContract.buildDocumentUriUsingTree(tree, DocumentsContract.getTreeDocumentId(tree))
            // Android's own storage never reuses a name, but a cloud provider
            // may: ask for one that isn't taken.
            val name = freeName(job.folderName, namesIn(resolver, chosen).orEmpty())
            val target = DocumentsContract.createDocument(
                resolver, chosen, DocumentsContract.Document.MIME_TYPE_DIR, name,
            ) ?: throw IOException("Could not create a folder there")
            folder = target
            for (source in job.sources) {
                val file = DocumentsContract.createDocument(resolver, target, mimeTypeOf(source), source.name)
                    ?: throw IOException("Could not save ${source.name} there")
                made.add(file)
                write(resolver, source, file)
            }
            job.reply.success(mapOf("status" to "saved", "folder" to name, "uri" to target.toString()))
        } catch (t: Throwable) {
            made.forEach { remove(resolver, it) }
            // Deleting a folder deletes what is in it, so only when it is
            // known to be empty.
            folder?.let { if (namesIn(resolver, it)?.isEmpty() == true) remove(resolver, it) }
            job.reply.error("save_failed", t.message ?: t.toString())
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

    private fun remove(resolver: ContentResolver, uri: Uri) {
        try {
            DocumentsContract.deleteDocument(resolver, uri)
        } catch (e: Exception) {
            Log.w(TAG, "Could not remove a partly saved file", e)
        }
    }

    /**
     * The names in [folder], a document reached through a chosen tree, or
     * null if its provider won't list them.
     */
    private fun namesIn(resolver: ContentResolver, folder: Uri): Set<String>? {
        try {
            val children = DocumentsContract.buildChildDocumentsUriUsingTree(
                folder, DocumentsContract.getDocumentId(folder),
            )
            val columns = arrayOf(DocumentsContract.Document.COLUMN_DISPLAY_NAME)
            return resolver.query(children, columns, null, null, null)?.use { cursor ->
                val names = HashSet<String>()
                while (cursor.moveToNext()) names.add(cursor.getString(0).orEmpty())
                names
            }
        } catch (e: RuntimeException) {
            Log.w(TAG, "Could not list the chosen folder", e)
            return null
        }
    }

    /** [name], or "[name] (2)" and so on if [taken] has it already. */
    private fun freeName(name: String, taken: Set<String>): String {
        val used = taken.mapTo(HashSet()) { it.lowercase(Locale.ROOT) }
        return generateSequence(1) { it + 1 }
            .map { if (it == 1) name else "$name ($it)" }
            .first { it.lowercase(Locale.ROOT) !in used }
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
