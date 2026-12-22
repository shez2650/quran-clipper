package app.quranclipper.quran_clipper

import android.content.Intent
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

/**
 * Wires the app's native channels. The work itself lives in process-wide
 * objects ([YouTubeChannel], [SecureStore], [KeepAliveService]) that hold the
 * application context, never this Activity, so nothing leaks when it's
 * recreated or finished.
 */
class MainActivity : FlutterActivity() {
    private var fileSaver: FileSaveChannel? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        val app = applicationContext
        MethodChannel(messenger, "quran_clipper/keep_alive").setMethodCallHandler { call, result ->
            when (call.method) {
                "start" -> result.success(KeepAliveService.start(app, call.argument<String>("text") ?: "Working…"))
                "stop" -> {
                    KeepAliveService.stop(app)
                    result.success(null)
                }
                "status" -> result.success(KeepAliveService.status())
                else -> result.notImplemented()
            }
        }
        YouTubeChannel.attach(app, MethodChannel(messenger, "quran_clipper/youtube"))
        SecureStore.attach(app, MethodChannel(messenger, "quran_clipper/secure_store"))
        fileSaver?.detach()
        fileSaver = FileSaveChannel(this, MethodChannel(messenger, "quran_clipper/file_save"))
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        fileSaver?.detach()
        fileSaver = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (fileSaver?.onActivityResult(requestCode, resultCode, data) == true) return
        super.onActivityResult(requestCode, resultCode, data)
    }

    override fun onDestroy() {
        fileSaver?.detach()
        fileSaver = null
        super.onDestroy()
    }
}
