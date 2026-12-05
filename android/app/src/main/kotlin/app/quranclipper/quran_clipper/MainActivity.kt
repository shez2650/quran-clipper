package app.quranclipper.quran_clipper

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import com.yausername.youtubedl_android.YoutubeDL
import com.yausername.youtubedl_android.YoutubeDLRequest
import android.os.Handler
import android.os.Looper
import java.io.File
import java.util.UUID
import java.security.MessageDigest
import java.io.IOException
import java.util.concurrent.TimeUnit
import java.util.zip.ZipFile

class MainActivity : FlutterActivity() {
    private val main = Handler(Looper.getMainLooper())
    private val downloaderChannel = "quran_clipper/youtube"

    private fun installPinnedDownloader() = synchronized(this) {
        val folder = File(noBackupFilesDir, "youtubedl-android/yt-dlp")
        val target = File(folder, "yt-dlp")
        val marker = File(folder, "quran-clipper-version")
        if (target.isFile && marker.exists() && marker.readText() == "2026.10.26") return@synchronized
        val bytes = resources.openRawResource(R.raw.yt_dlp_pinned).use { it.readBytes() }
        val digest = MessageDigest.getInstance("SHA-256").digest(bytes)
            .joinToString("") { "%02x".format(it) }
        if (digest != "e51e69e89489f199530f13d32a4342da3ddb2cf34842f364603a066db05afbf3") {
            throw IOException("Bundled YouTube downloader failed its integrity check")
        }
        folder.mkdirs()
        val replacement = File.createTempFile("yt-dlp-", ".tmp", folder)
        try {
            replacement.writeBytes(bytes)
            if (!replacement.renameTo(target)) throw IOException("Could not install the bundled YouTube downloader")
            marker.writeText("2026.10.26")
        } finally {
            replacement.delete()
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "quran_clipper/keep_alive")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "start" -> {
                        KeepAliveService.start(applicationContext, call.argument<String>("text") ?: "Working…")
                        result.success(null)
                    }
                    "stop" -> {
                        KeepAliveService.stop(applicationContext)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, downloaderChannel)
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "runtimeCheck" -> Thread {
                    try {
                        YoutubeDL.init(applicationContext)
                        installPinnedDownloader()
                        val qjs = File(applicationInfo.nativeLibraryDir, "libqjs.so")
                        val process = ProcessBuilder(qjs.path, "-e", "print('QURAN_CLIPPER_JS_OK')")
                            .redirectErrorStream(true).start()
                        if (!process.waitFor(10, TimeUnit.SECONDS)) {
                            process.destroyForcibly()
                            throw IOException("QuickJS did not respond")
                        }
                        val jsOutput = process.inputStream.bufferedReader().readText().trim()
                        val version = YoutubeDL.execute(YoutubeDLRequest("--version")).out.trim()
                        val archive = File(noBackupFilesDir, "youtubedl-android/yt-dlp/yt-dlp")
                        val ejs = ZipFile(archive).use {
                            it.getEntry("yt_dlp_ejs/yt/solver/core.min.js") != null
                        }
                        main.post { result.success(mapOf("version" to version,
                            "quickjs" to (process.exitValue() == 0 && jsOutput == "QURAN_CLIPPER_JS_OK"),
                            "ejs" to ejs)) }
                    } catch (e: Exception) {
                        main.post { result.error("youtube_runtime", e.message ?: e.toString(), null) }
                    } catch (e: LinkageError) {
                        main.post { result.error("youtube_runtime", e.message ?: e.toString(), null) }
                    }
                }.start()
                "cancel" -> {
                    val id = call.argument<String>("requestId") ?: ""
                    result.success(YoutubeDL.destroyProcessById(id))
                }
                "metadata", "download" -> {
                    val videoId = call.argument<String>("videoId")
                    if (videoId == null || !Regex("^[A-Za-z0-9_-]{11}$").matches(videoId)) {
                        result.error("invalid_url", "Invalid YouTube video ID", null)
                    } else {
                        Thread {
                            try {
                                try {
                                    YoutubeDL.init(applicationContext)
                                    installPinnedDownloader()
                                } catch (e: Exception) {
                                    main.post { result.error("youtube_runtime", e.message ?: e.toString(), null) }
                                    return@Thread
                                }
                                val request = YoutubeDLRequest("https://www.youtube.com/watch?v=$videoId")
                                request.addOption("--ignore-config")
                                request.addOption("--no-playlist")
                                request.addOption("--no-plugin-dirs")
                                request.addOption("--no-remote-components")
                                if (call.method == "metadata") {
                                    request.addOption("--skip-download")
                                    request.addOption("--dump-single-json")
                                    val response = YoutubeDL.execute(request, call.argument<String>("requestId"))
                                    main.post { result.success(response.out) }
                                } else {
                                    val folder = File(call.argument<String>("directory") ?: "")
                                    val video = call.argument<Boolean>("video") ?: false
                                    val height = call.argument<Int>("maxHeight") ?: 1080
                                    val requestId = call.argument<String>("requestId") ?: UUID.randomUUID().toString()
                                    if (!folder.canonicalPath.startsWith(filesDir.canonicalPath + File.separator)) {
                                        throw IllegalArgumentException("Download folder must be inside app storage")
                                    }
                                    folder.mkdirs()
                                    request.addOption("-f", if (video)
                                        "bv[height<=$height][ext=mp4][vcodec^=avc1]/bv[height<=$height][ext=mp4]/bv[height<=$height]"
                                        else "ba[ext=m4a]/ba")
                                    request.addOption("-o", File(folder, if (video) "video.%(ext)s" else "audio.%(ext)s").path)
                                    request.addOption("--print", "after_move:filepath")
                                    request.addOption("--newline")
                                    var lastProgressAt = 0L
                                    val response = YoutubeDL.execute(request, requestId, false) { progress, _, _ ->
                                        val now = android.os.SystemClock.elapsedRealtime()
                                        if (now - lastProgressAt >= 250 || progress >= 100f) {
                                            lastProgressAt = now
                                            main.post { channel.invokeMethod("progress", mapOf("requestId" to requestId,
                                                "fraction" to (progress / 100.0).coerceIn(0.0, 1.0))) }
                                        }
                                    }
                                    main.post { result.success(response.out.trim().lineSequence().lastOrNull()) }
                                }
                            } catch (e: Exception) {
                                main.post { result.error("youtube_failed", e.message ?: e.toString(), null) }
                            } catch (e: LinkageError) {
                                main.post { result.error("youtube_runtime", e.message ?: e.toString(), null) }
                            }
                        }.start()
                    }
                }
                else -> result.notImplemented()
            }
        }
    }
}
