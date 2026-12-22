package app.quranclipper.quran_clipper

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import android.util.Log

/**
 * A foreground service that runs while the app is signing in, downloading,
 * exporting or uploading. Without it Android (Samsung especially) freezes the
 * app soon after it leaves the screen, which stalls the work, and during
 * Google sign-in leaves the browser waiting forever for the app's reply.
 *
 * It enters the foreground as soon as it's created, so a start followed at
 * once by a stop can never miss Android's deadline for doing so, and it holds
 * a partial wake lock and a Wi-Fi lock while it runs.
 *
 * Starts and stops arrive as intents, in order. A stop only takes effect if
 * no start has been sent since ([stopSelfResult]): when one job ends just as
 * the next begins, the first job's stop can't end the second one's
 * protection.
 */
class KeepAliveService : Service() {
    private var wakeLock: PowerManager.WakeLock? = null
    private var wifiLock: WifiManager.WifiLock? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        if (promote(DEFAULT_TEXT)) acquireLocks()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            // False when a newer start has been sent since this stop: that
            // job is still running, so keep everything as it is.
            if (stopSelfResult(startId)) {
                releaseLocks()
                running = false
            } else {
                Log.i(TAG, "Ignoring a stop sent before a newer start")
            }
        } else if (promote(intent?.getStringExtra(EXTRA_TEXT) ?: DEFAULT_TEXT)) {
            acquireLocks()
        }
        return START_NOT_STICKY
    }

    /** Android 15+ ends long dataSync work after its daily allowance. */
    override fun onTimeout(startId: Int, fgsType: Int) {
        Log.w(TAG, "Background time allowance used up; stopping")
        releaseLocks()
        try {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } catch (e: Exception) {
            Log.w(TAG, "Could not leave the foreground", e)
        }
        stopSelf()
    }

    override fun onDestroy() {
        releaseLocks()
        running = false
        super.onDestroy()
    }

    /** Shows (or updates) the notification and enters the foreground. */
    private fun promote(text: String): Boolean {
        val notification = buildNotification(text)
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
            } else {
                startForeground(ID, notification)
            }
            running = true
            true
        } catch (e: Exception) {
            // Not allowed right now (started from the background, or the daily
            // allowance is used up). The work goes on, it may just pause.
            Log.w(TAG, "Could not enter the foreground", e)
            stopSelf()
            false
        }
    }

    /** Takes the locks, unless they are already held. */
    private fun acquireLocks() {
        if (wakeLock?.isHeld == true && wifiLock?.isHeld == true) return
        releaseLocks()
        try {
            val power = getSystemService(Context.POWER_SERVICE) as PowerManager
            wakeLock = power.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "QuranClipper:work").apply {
                setReferenceCounted(false)
                acquire(WAKE_LOCK_TIMEOUT_MS)
            }
        } catch (e: Exception) {
            Log.w(TAG, "No wake lock", e)
        }
        try {
            val wifi = applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
            val mode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                WifiManager.WIFI_MODE_FULL_LOW_LATENCY
            } else {
                @Suppress("DEPRECATION")
                WifiManager.WIFI_MODE_FULL_HIGH_PERF
            }
            wifiLock = wifi.createWifiLock(mode, "QuranClipper:work").apply {
                setReferenceCounted(false)
                acquire()
            }
        } catch (e: Exception) {
            Log.w(TAG, "No Wi-Fi lock", e)
        }
        locksHeld = wakeLock?.isHeld == true
    }

    private fun releaseLocks() {
        try {
            wakeLock?.let { if (it.isHeld) it.release() }
        } catch (e: Exception) {
            Log.w(TAG, "Could not release the wake lock", e)
        }
        wakeLock = null
        try {
            wifiLock?.let { if (it.isHeld) it.release() }
        } catch (e: Exception) {
            Log.w(TAG, "Could not release the Wi-Fi lock", e)
        }
        wifiLock = null
        locksHeld = false
    }

    private fun buildNotification(text: String): Notification {
        val launch = packageManager.getLaunchIntentForPackage(packageName)
        val open = launch?.let {
            PendingIntent.getActivity(this, 0, it, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        }
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val manager = getSystemService(NotificationManager::class.java)
            manager?.createNotificationChannel(
                NotificationChannel(CHANNEL, "Background work", NotificationManager.IMPORTANCE_LOW)
            )
            Notification.Builder(this, CHANNEL)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        return builder
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle("Quran Clipper")
            .setContentText(text)
            .setContentIntent(open)
            .setOngoing(true)
            .build()
    }

    companion object {
        private const val TAG = "QuranClipper"
        private const val ID = 1
        private const val CHANNEL = "keep_alive"
        private const val EXTRA_TEXT = "text"
        private const val ACTION_STOP = "app.quranclipper.quran_clipper.KEEP_ALIVE_STOP"
        private const val DEFAULT_TEXT = "Working…"

        /** Matches Android 14+'s six-hour allowance for dataSync work. */
        private const val WAKE_LOCK_TIMEOUT_MS = 6 * 60 * 60 * 1000L

        @Volatile
        private var running = false

        @Volatile
        private var locksHeld = false

        /** Whether the service is in the foreground and holds its wake lock. */
        fun status(): Map<String, Boolean> = mapOf("running" to running, "locks" to locksHeld)

        /** Whether a start was asked for that no stop has followed yet. */
        @Volatile
        private var requested = false

        /** Starts or updates the service. False if Android didn't allow it. */
        fun start(context: Context, text: String): Boolean {
            val intent = Intent(context, KeepAliveService::class.java).putExtra(EXTRA_TEXT, text)
            return try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    context.startForegroundService(intent)
                } else {
                    context.startService(intent)
                }
                requested = true
                true
            } catch (e: Exception) {
                // ForegroundServiceStartNotAllowedException, SecurityException…
                Log.w(TAG, "Could not keep the app running in the background", e)
                false
            }
        }

        /**
         * Stops through the service's own queue, after any start still on its
         * way, so the service has always entered the foreground first.
         */
        fun stop(context: Context) {
            if (!requested && !running) return
            requested = false
            val intent = Intent(context, KeepAliveService::class.java).setAction(ACTION_STOP)
            try {
                context.startService(intent)
            } catch (e: Exception) {
                try {
                    context.stopService(Intent(context, KeepAliveService::class.java))
                } catch (e2: Exception) {
                    Log.w(TAG, "Could not stop the background service", e2)
                }
            }
        }
    }
}
