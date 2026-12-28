package dev.hermesscreens.hermes_screens

import android.app.*
import android.content.*
import android.os.PowerManager
import android.content.pm.ServiceInfo
import android.hardware.display.DisplayManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodChannel

/** Runs only after Android's MediaProjection consent screen. No boot receiver. */
class ScreenShareService : Service(), DisplayManager.DisplayListener {
    companion object {
        var ready: MethodChannel.Result? = null
        var onNotificationsAllowed: (() -> Unit)? = null
        var onStopRequest: (() -> Unit)? = null
        private var session: ScreenShareService? = null
        fun canControl(): Boolean {
            val host = session ?: return false
            return host.control && host.captureId != null &&
                host.getSystemService(PowerManager::class.java).isInteractive &&
                !host.getSystemService(KeyguardManager::class.java).isKeyguardLocked
        }
        fun clearControl() {
            session?.control = false
            PhoneInputService.current?.disarm()
        }
        fun controlLost() {
            if (session?.control == true) session?.finishShare()
        }
        private const val CHANNEL = "screen-share"
    }
    private val displays by lazy { getSystemService(DisplayManager::class.java) }
    private val handler = Handler(Looper.getMainLooper())
    private var captureId: Int? = null

    private var control = false
    private var listening = false
    private val lock = object: BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            if (intent.action == Intent.ACTION_SCREEN_OFF && control) finishShare()
        }
    }

    private fun finishShare() {
        clearControl()
        stopSelf()
    }

    override fun onBind(intent: Intent?) = null
    override fun onStartCommand(intent: Intent?, flags: Int, id: Int): Int {
        if (intent?.action == "STOP" || ready == null) {
            finishShare()
            return START_NOT_STICKY
        }
        try {
            session = this
            control = intent?.getBooleanExtra("control",false) == true
            if (control) {
                check(PhoneInputService.current != null)
                registerReceiver(lock,IntentFilter(Intent.ACTION_SCREEN_OFF))
                listening = true
            }
            val stop = PendingIntent.getService(this, 1,
                Intent(this, javaClass).setAction("STOP"), PendingIntent.FLAG_IMMUTABLE)
            val open = PendingIntent.getActivity(this, 2,
                Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE)
            val builder = if (Build.VERSION.SDK_INT >= 26) {
                getSystemService(NotificationManager::class.java).createNotificationChannel(
                    NotificationChannel(CHANNEL, "Screen sharing", NotificationManager.IMPORTANCE_LOW))
                Notification.Builder(this, CHANNEL)
            } else Notification.Builder(this)
            val notification = builder.setSmallIcon(android.R.drawable.ic_menu_view)
                .setContentTitle(if (control) "Hermes Screens · Remote control allowed"
                    else "Hermes Screens is sharing your screen")
                .setContentText("Tap to manage access").setOngoing(true)
                .setContentIntent(open).addAction(android.R.drawable.ic_menu_close_clear_cancel,
                    "Stop sharing", stop).build()
            if (Build.VERSION.SDK_INT >= 29) {
                startForeground(29, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION)
            } else startForeground(29, notification)
            // Android drops the initial notification if consent was pending.
            onNotificationsAllowed = {
                getSystemService(NotificationManager::class.java).notify(29, notification)
            }
            displays.registerDisplayListener(this, handler)
            ready?.success(null)
        } catch (e: Exception) {
            ready?.error("projection", "Android could not start screen sharing.", null)
            stopSelf()
        } finally { ready = null }
        return START_NOT_STICKY
    }
    override fun onDisplayAdded(id: Int) {
        if (displays.getDisplay(id)?.name == "WebRTC_ScreenCapture") captureId = id
    }
    override fun onDisplayChanged(id: Int) {}
    override fun onDisplayRemoved(id: Int) {
        if (captureId == id) {
            captureId = null
            PhoneInputService.current?.disarm()
            handler.postDelayed({ if (captureId == null) stopSelf() }, 500)
        }
    }
    override fun onDestroy() {
        clearControl()
        session = null
        if (listening) unregisterReceiver(lock)
        onNotificationsAllowed = null
        handler.removeCallbacksAndMessages(null)
        displays.unregisterDisplayListener(this)
        val notify = onStopRequest
        onStopRequest = null
        notify?.invoke()
        super.onDestroy()
    }
}
