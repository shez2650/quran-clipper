package app.quranclipper.quran_clipper

import android.content.Context
import android.os.Build
import android.os.SystemClock
import android.util.Log
import com.yausername.youtubedl_android.YoutubeDL
import com.yausername.youtubedl_android.YoutubeDLException
import com.yausername.youtubedl_android.YoutubeDLRequest
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.IOException
import java.security.MessageDigest
import java.util.Collections
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/**
 * The packaged yt-dlp (Python + QuickJS, from youtubedl-android) behind the
 * `quran_clipper/youtube` channel. Work runs on a small process-wide pool,
 * never on the main thread and never holding on to an Activity.
 */
object YouTubeChannel {
    const val PINNED_VERSION = "2026.10.26"
    private const val PINNED_SHA256 = "e51e69e89489f199530f13d32a4342da3ddb2cf34842f364603a066db05afbf3"
    private const val TAG = "QuranClipper"
    private const val META_PREFIX = "qc-meta:"

    private val requestIdPattern = Regex("^[A-Za-z0-9_-]{1,64}$")
    private val videoIdPattern = Regex("^[A-Za-z0-9_-]{11}$")

    /** Failures that mean the packaged runtime itself can't run. */
    private val runtimeProblem = Regex(
        "CANNOT LINK EXECUTABLE|dlopen failed|No module named|ModuleNotFoundError|" +
            "error while loading shared libraries|Exec format error|cannot execute",
        RegexOption.IGNORE_CASE,
    )

    private val workers: ExecutorService = Executors.newFixedThreadPool(4, daemonThreads("qc-youtube"))
    private val cancellers: ExecutorService = Executors.newSingleThreadExecutor(daemonThreads("qc-youtube-cancel"))

    /** Requests accepted and not yet answered. */
    private val running: MutableSet<String> = Collections.newSetFromMap(ConcurrentHashMap())

    /** Running requests asked to stop, including before yt-dlp has started. */
    private val cancelled: MutableSet<String> = Collections.newSetFromMap(ConcurrentHashMap())

    private val installLock = Any()

    /** Size and time of the yt-dlp file last checked against [PINNED_SHA256]. */
    @Volatile
    private var verifiedStamp: String? = null

    private class Cancelled : Exception("Cancelled")
    private class RuntimeFailure(message: String, cause: Throwable?) : Exception(message, cause)
    private class NoMedia : Exception("YouTube returned no usable media.")

    fun attach(context: Context, channel: MethodChannel) {
        val app = context.applicationContext
        channel.setMethodCallHandler { call, result -> handle(app, channel, call, Reply(result)) }
        // Only unpack and verify local files. Both init and installation
        // are synchronized, so a shared link can arrive during preparation.
        workers.execute {
            try {
                prepare(app)
            } catch (e: RuntimeFailure) {
                // A real request retries and reports any failure as usual.
                Log.w(TAG, "Could not prepare the YouTube runtime", e)
            }
        }
    }

    private fun handle(app: Context, channel: MethodChannel, call: MethodCall, reply: Reply) {
        when (call.method) {
            "runtimeCheck" -> submit(reply, null) {
                runtimeCheck(app, call.argument<String>("projectDir"), call.argument<Boolean>("legacyProcessWait") ?: false)
            }
            "validateDownloadFolder" ->
                reply.success(validateDownloadFolder(app, call.argument<String>("directory")) != null)
            "cancel" -> cancel(call.argument<String>("requestId"), reply)
            "metadata", "download" -> {
                val requestId = call.argument<String>("requestId")
                val videoId = call.argument<String>("videoId")
                if (requestId == null || !requestIdPattern.matches(requestId)) {
                    reply.error("invalid_request", "Invalid request ID")
                    return
                }
                if (videoId == null || !videoIdPattern.matches(videoId)) {
                    reply.error("invalid_url", "Invalid YouTube video ID")
                    return
                }
                val download = call.method == "download"
                val folder = if (download) validateDownloadFolder(app, call.argument<String>("directory")) else null
                if (download && folder == null) {
                    reply.error("invalid_request", "Download folder must be inside app storage")
                    return
                }
                val video = call.argument<Boolean>("video") ?: false
                val directAudio = !video && call.argument<Boolean>("directAudio") == true
                val writeInfo = !video && call.argument<Boolean>("writeInfo") == true
                val loadInfo = video && call.argument<Boolean>("loadInfo") == true
                val height = (call.argument<Number>("maxHeight")?.toInt() ?: 1080).coerceIn(144, 4320)
                if (!running.add(requestId)) {
                    reply.error("invalid_request", "Request ID already in use")
                    return
                }
                submit(reply, requestId) {
                    if (folder == null) metadata(app, requestId, videoId)
                    else download(app, channel, requestId, videoId, folder, video, height, directAudio, writeInfo, loadInfo)
                }
            }
            else -> reply.notImplemented()
        }
    }

    /**
     * Stops [requestId]: remembered first, so a request still starting up stops
     * before yt-dlp runs, then the process is ended off the main thread. The
     * process may not be registered yet, so this tries for a few seconds.
     */
    private fun cancel(requestId: String?, reply: Reply) {
        if (requestId == null || !requestIdPattern.matches(requestId)) {
            reply.error("invalid_request", "Invalid request ID")
            return
        }
        if (!running.contains(requestId)) {
            reply.success(false)
            return
        }
        cancelled.add(requestId)
        try {
            cancellers.execute {
                var stopped = false
                try {
                    val deadline = SystemClock.elapsedRealtime() + 3000
                    while (true) {
                        stopped = try {
                            YoutubeDL.destroyProcessById(requestId)
                        } catch (t: Throwable) {
                            Log.w(TAG, "Could not stop $requestId", t)
                            false
                        }
                        if (stopped || !running.contains(requestId) || SystemClock.elapsedRealtime() > deadline) break
                        Thread.sleep(100)
                    }
                } catch (t: Throwable) {
                    Log.w(TAG, "Cancelling $requestId failed", t)
                } finally {
                    if (!running.contains(requestId)) cancelled.remove(requestId)
                    reply.success(stopped)
                }
            }
        } catch (t: Throwable) {
            reply.error("youtube_runtime", t.message ?: t.toString())
        }
    }

    private fun submit(reply: Reply, requestId: String?, work: () -> Any?) {
        try {
            workers.execute {
                try {
                    reply.success(work())
                } catch (t: Throwable) {
                    val (code, message) = classify(t)
                    reply.error(code, message)
                } finally {
                    if (requestId != null) {
                        running.remove(requestId)
                        cancelled.remove(requestId)
                    }
                }
            }
        } catch (t: Throwable) {
            if (requestId != null) running.remove(requestId)
            reply.error("youtube_runtime", "Could not start the downloader: ${t.message ?: t}")
        }
    }

    private fun classify(t: Throwable): Pair<String, String> {
        val message = t.message ?: t.toString()
        return when {
            t is Cancelled || t is YoutubeDL.CanceledException || t is InterruptedException ->
                "youtube_cancelled" to "Cancelled"
            t is RuntimeFailure || t is LinkageError || t is SecurityException || t is IOException ->
                "youtube_runtime" to message
            // yt-dlp's process couldn't be started at all.
            t is YoutubeDLException && (t.cause is IOException || t.cause is SecurityException) ->
                "youtube_runtime" to message
            runtimeProblem.containsMatchIn(message) -> "youtube_runtime" to message
            else -> "youtube_failed" to message
        }
    }

    /** Unpacks the runtime and the pinned yt-dlp; any failure is a runtime failure. */
    private fun prepare(app: Context) {
        try {
            YoutubeDL.init(app)
            installPinnedDownloader(app)
        } catch (t: Throwable) {
            throw RuntimeFailure(t.message ?: t.toString(), t)
        }
    }

    private fun throwIfCancelled(requestId: String) {
        if (cancelled.contains(requestId)) throw Cancelled()
    }

    private fun baseRequest(app: Context, videoId: String, info: File? = null): YoutubeDLRequest {
        val request = if (info == null) YoutubeDLRequest("https://www.youtube.com/watch?v=$videoId")
            else YoutubeDLRequest(emptyList()).addOption("--load-info-json", info.path)
        request.addOption("--ignore-config")
        request.addOption("--no-playlist")
        request.addOption("--no-plugin-dirs")
        request.addOption("--no-remote-components")
        request.addOption("--socket-timeout", "20")
        request.addOption("--retries", "2")
        request.addOption("--fragment-retries", "2")
        request.addOption("--abort-on-unavailable-fragments")
        request.addOption("--cache-dir", File(app.cacheDir, "yt-dlp").path)
        // Everything after this is a URL, never an option.
        request.addCommands(listOf("--"))
        return request
    }

    private fun metadata(app: Context, requestId: String, videoId: String): String {
        prepare(app)
        throwIfCancelled(requestId)
        val request = baseRequest(app, videoId)
        request.addOption("--skip-download")
        request.addOption("--dump-single-json")
        val response = YoutubeDL.execute(request, requestId)
        throwIfCancelled(requestId)
        return response.out
    }

    private fun download(
        app: Context,
        channel: MethodChannel,
        requestId: String,
        videoId: String,
        folder: File,
        video: Boolean,
        height: Int,
        directAudio: Boolean,
        writeInfo: Boolean,
        loadInfo: Boolean,
    ): String {
        prepare(app)
        throwIfCancelled(requestId)
        folder.mkdirs()
        val info = if (loadInfo) File(folder, "audio.info.json").takeIf {
            it.isFile && it.canonicalFile == it
        } else null
        val request = baseRequest(app, videoId, info)
        if (writeInfo) request.addOption("--write-info-json")
        if (!video) request.addOption("--print", "before_dl:${META_PREFIX}%(.{title,uploader,duration})j")
        // Ask only for direct audio that doesn't need the player JS or
        // manifests. Dart falls back to normal extraction if unavailable.
        if (directAudio) request.addOption("--extractor-args", "youtube:player_skip=js;skip=hls,dash")
        request.addOption(
            "-f",
            if (video) {
                "bv*[height<=$height][ext=mp4][vcodec^=avc1]/bv*[height<=$height][ext=mp4]/bv*[height<=$height]/b"
            } else if (directAudio) {
                "ba[protocol=https][ext=m4a]"
            } else {
                "ba[ext=m4a]/ba/b"
            },
        )
        request.addOption("-o", File(folder, if (video) "video.%(ext)s" else "audio.%(ext)s").path)
        request.addOption("--print", "after_move:filepath")
        request.addOption("--no-simulate")
        // --print implies --quiet, which would hide the progress lines.
        request.addOption("--progress")
        request.addOption("--newline")
        var lastProgressAt = 0L
        val response = YoutubeDL.execute(request, requestId, false) { progress, _, line ->
            if (line.startsWith(META_PREFIX)) {
                report(channel, "metadata", mapOf("requestId" to requestId, "json" to line.removePrefix(META_PREFIX)))
            } else if (progress >= 0f && line.startsWith("[download]")) {
                val now = SystemClock.elapsedRealtime()
                if (now - lastProgressAt >= 100 || progress >= 100f) {
                    lastProgressAt = now
                    val fraction = (progress / 100.0).coerceIn(0.0, 1.0)
                    report(channel, "progress", mapOf("requestId" to requestId, "fraction" to fraction))
                }
            }
        }
        throwIfCancelled(requestId)
        // The file yt-dlp printed last that really is in the folder.
        val inside = folder.canonicalPath + File.separator
        for (line in response.out.lines().asReversed()) {
            val candidate = line.trim()
            if (candidate.isEmpty()) continue
            val file = try {
                File(candidate).canonicalFile
            } catch (e: IOException) {
                continue
            }
            if (file.isFile && file.path.startsWith(inside) && file.length() > 0) return file.path
        }
        throw NoMedia()
    }

    private fun report(channel: MethodChannel, method: String, args: Map<String, Any>) {
        Reply.mainHandler.post {
            try {
                channel.invokeMethod(method, args)
            } catch (t: Throwable) {
                Log.w(TAG, "Could not report $method", t)
            }
        }
    }

    /**
     * [path] made canonical if it lies strictly inside app-private storage
     * (see [AppStorage.inside]), else null.
     */
    fun validateDownloadFolder(app: Context, path: String?): File? = AppStorage.inside(app, path)

    private fun sha256(file: File): String {
        val digest = MessageDigest.getInstance("SHA-256")
        FileInputStream(file).use { input ->
            val buffer = ByteArray(64 * 1024)
            while (true) {
                val n = input.read(buffer)
                if (n < 0) break
                digest.update(buffer, 0, n)
            }
        }
        return digest.digest().joinToString("") { "%02x".format(it) }
    }

    /**
     * Puts the pinned yt-dlp where youtubedl-android runs it from. The file
     * that's there is checked against the pinned hash (once per change of
     * size or time), so a missing, replaced or damaged copy is repaired even
     * when the version marker says it's current.
     */
    private fun installPinnedDownloader(app: Context) {
        synchronized(installLock) { installPinnedDownloaderLocked(app) }
    }

    private fun installPinnedDownloaderLocked(app: Context) {
        val folder = File(app.noBackupFilesDir, "youtubedl-android/yt-dlp")
        val target = File(folder, "yt-dlp")
        val marker = File(folder, "quran-clipper-version")
        val markerText = "$PINNED_VERSION $PINNED_SHA256"
        if (target.isFile) {
            val stamp = "${target.length()}:${target.lastModified()}"
            if (verifiedStamp == stamp && marker.isFile) return
            if (sha256(target) == PINNED_SHA256) {
                if (!marker.isFile || marker.readText() != markerText) marker.writeText(markerText)
                verifiedStamp = stamp
                return
            }
        }
        verifiedStamp = null
        folder.mkdirs()
        val replacement = File.createTempFile("yt-dlp-", ".tmp", folder)
        try {
            val digest = MessageDigest.getInstance("SHA-256")
            app.resources.openRawResource(R.raw.yt_dlp_pinned).use { input ->
                FileOutputStream(replacement).use { output ->
                    val buffer = ByteArray(64 * 1024)
                    while (true) {
                        val n = input.read(buffer)
                        if (n < 0) break
                        digest.update(buffer, 0, n)
                        output.write(buffer, 0, n)
                    }
                    output.fd.sync()
                }
            }
            val actual = digest.digest().joinToString("") { "%02x".format(it) }
            if (actual != PINNED_SHA256) throw IOException("Bundled YouTube downloader failed its integrity check")
            if (!replacement.renameTo(target)) throw IOException("Could not install the bundled YouTube downloader")
            marker.writeText(markerText)
            verifiedStamp = "${target.length()}:${target.lastModified()}"
        } finally {
            if (replacement.exists()) replacement.delete()
        }
    }

    /** Whether [needle] appears anywhere in [file], read 64 KB at a time. */
    private fun fileContains(file: File, needle: ByteArray): Boolean {
        val buffer = ByteArray(64 * 1024 + needle.size)
        var kept = 0
        FileInputStream(file).use { input ->
            while (true) {
                val n = input.read(buffer, kept, buffer.size - kept)
                if (n < 0) return false
                val end = kept + n
                var i = 0
                while (i + needle.size <= end) {
                    var j = 0
                    while (j < needle.size && buffer[i + j] == needle[j]) j++
                    if (j == needle.size) return true
                    i++
                }
                // Keep the tail, in case the name straddles two reads.
                kept = minOf(needle.size - 1, end)
                System.arraycopy(buffer, end - kept, buffer, 0, kept)
            }
        }
    }

    /**
     * Waits up to [seconds] for [process] to finish. `waitFor` with a timeout
     * only exists from Android 8 (API 26); before that (or with [legacy], to
     * test that path on a newer device) its exit value is polled instead.
     */
    private fun waitFor(process: Process, seconds: Long, legacy: Boolean): Boolean {
        if (!legacy && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) return process.waitFor(seconds, TimeUnit.SECONDS)
        val deadline = SystemClock.elapsedRealtime() + seconds * 1000
        while (true) {
            try {
                process.exitValue()
                return true
            } catch (_: IllegalThreadStateException) {
            }
            if (SystemClock.elapsedRealtime() >= deadline) return false
            Thread.sleep(25)
        }
    }

    /** Ends [process]; `destroyForcibly` only exists from Android 8 (API 26). */
    private fun kill(process: Process, legacy: Boolean) {
        if (!legacy && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) process.destroyForcibly() else process.destroy()
    }

    /** Runs a short check command and returns its trimmed output. */
    private fun runCheck(command: List<String>, seconds: Long, legacy: Boolean = false): Pair<Int, String> {
        val process = ProcessBuilder(command).redirectErrorStream(true).start()
        val output = StringBuilder()
        val reader = Thread {
            try {
                process.inputStream.bufferedReader().use { output.append(it.readText()) }
            } catch (_: IOException) {
            }
        }.apply {
            isDaemon = true
            start()
        }
        if (!waitFor(process, seconds, legacy)) {
            kill(process, legacy)
            throw IOException("${command.first()} did not respond")
        }
        reader.join(2000)
        return process.exitValue() to output.toString().trim()
    }

    /**
     * What the packaged runtime can do, for diagnostics and the Android
     * integration test: the pinned yt-dlp's version; whether QuickJS runs;
     * whether Python can import the yt-dlp-ejs challenge solver (from yt-dlp's
     * own verbose report, which lists the optional libraries it imported); and
     * whether [projectDir] would be accepted as a download folder. [legacyWait]
     * runs the QuickJS check the way Android 7 (API 24-25) has to.
     */
    private fun runtimeCheck(app: Context, projectDir: String?, legacyWait: Boolean): Map<String, Any?> {
        prepare(app)
        val qjs = File(app.applicationInfo.nativeLibraryDir, "libqjs.so")
        val (jsExit, jsOutput) = runCheck(listOf(qjs.path, "-e", "print('QURAN_CLIPPER_JS_OK')"), 10, legacyWait)
        val version = YoutubeDL.execute(YoutubeDLRequest("--version")).out.trim()
        // The official file is a zip behind a "#!/usr/bin/env python3" line,
        // which Android 14+'s ZipFile refuses, so look for the entry's name.
        val archive = File(app.noBackupFilesDir, "youtubedl-android/yt-dlp/yt-dlp")
        val ejsBundled = fileContains(archive, "yt_dlp_ejs/yt/solver/core.min.js".toByteArray(Charsets.US_ASCII))
        // yt-dlp's verbose header lists what it imported, then --rm-cache-dir
        // (on a scratch folder whose path contains "cache") exits cleanly
        // without needing a URL or the network.
        val report = YoutubeDLRequest("--rm-cache-dir")
        report.addOption("-v")
        report.addOption("--ignore-config")
        report.addOption("--cache-dir", File(app.cacheDir, "yt-dlp-check").path)
        val header = YoutubeDL.execute(report).let { it.err + "\n" + it.out }
        val ejsVersion = Regex("yt_dlp_ejs-([0-9][0-9A-Za-z.+-]*)").find(header)?.groupValues?.get(1)
        val jsRuntimes = Regex("JS runtimes: ([^\\r\\n]*)").find(header)?.groupValues?.get(1)?.trim()
        return mapOf(
            "version" to version,
            "quickjs" to (jsExit == 0 && jsOutput == "QURAN_CLIPPER_JS_OK"),
            "ejs" to ejsBundled,
            "ejsImport" to (ejsVersion != null),
            "ejsVersion" to ejsVersion,
            "jsRuntimes" to jsRuntimes,
            "projectDir" to projectDir,
            "projectDirAccepted" to (projectDir != null && validateDownloadFolder(app, projectDir) != null),
            "legacyProcessWait" to legacyWait,
            "abis" to android.os.Build.SUPPORTED_ABIS.joinToString(","),
        )
    }
}
