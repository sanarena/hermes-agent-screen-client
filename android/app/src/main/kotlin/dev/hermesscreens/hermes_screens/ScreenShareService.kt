package dev.hermesscreens.hermes_screens

import android.app.*
import android.content.Intent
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
        private const val CHANNEL = "screen-share"
    }
    private val displays by lazy { getSystemService(DisplayManager::class.java) }
    private val handler = Handler(Looper.getMainLooper())
    private var captureId: Int? = null

    override fun onBind(intent: Intent?) = null
    override fun onStartCommand(intent: Intent?, flags: Int, id: Int): Int {
        if (intent?.action == "STOP" || ready == null) {
            stopSelf()
            return START_NOT_STICKY
        }
        try {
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
                .setContentTitle("Hermes Screens is sharing your screen")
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
            handler.postDelayed({ if (captureId == null) stopSelf() }, 500)
        }
    }
    override fun onDestroy() {
        onNotificationsAllowed = null
        handler.removeCallbacksAndMessages(null)
        displays.unregisterDisplayListener(this)
        val notify = onStopRequest
        onStopRequest = null
        notify?.invoke()
        super.onDestroy()
    }
}
