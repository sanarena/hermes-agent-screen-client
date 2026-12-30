package dev.hermesscreens.hermes_screens

import android.Manifest
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import android.content.Intent
import android.content.ClipboardManager
import android.content.pm.PackageManager
import android.os.Build
import android.os.PowerManager
import android.provider.Settings
import android.os.Process
import android.os.SystemClock
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private val clipboard by lazy { getSystemService(CLIPBOARD_SERVICE) as ClipboardManager }
    private var clipboardRevision = 0L
    private val changed = ClipboardManager.OnPrimaryClipChangedListener { clipboardRevision++ }

    private lateinit var documents: LocalFiles
    private lateinit var media: LocalMedia
    private var alertRequest: MethodChannel.Result? = null
    private val alertChannel = "agent_attention"

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (::documents.isInitialized && documents.handle(requestCode, resultCode, data)) return
        super.onActivityResult(requestCode, resultCode, data)
    }

    private fun alertsAllowed(): Boolean {
        if (Build.VERSION.SDK_INT >= 26) {
            val manager = getSystemService(NotificationManager::class.java)
            manager.createNotificationChannel(NotificationChannel(
                alertChannel, "Agent attention", NotificationManager.IMPORTANCE_DEFAULT))
            if (manager.getNotificationChannel(alertChannel).importance == NotificationManager.IMPORTANCE_NONE)
                return false
        }
        return NotificationManagerCompat.from(this).areNotificationsEnabled()
    }

    private fun notifyAttention() {
        if (!alertsAllowed()) return
        val open = PendingIntent.getActivity(this, 0,
            Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        val notification = NotificationCompat.Builder(this, alertChannel)
            .setSmallIcon(android.R.drawable.ic_dialog_info)
            .setContentTitle("ScreenRobin")
            .setContentText("An agent needs your attention.")
            .setContentIntent(open).setAutoCancel(true).build()
        getSystemService(NotificationManager::class.java).notify(2930, notification)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int, permissions: Array<out String>, grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == 2930) {
            alertRequest?.success(alertsAllowed())
            alertRequest = null
        }
        if (requestCode == 2929 && grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED) {
            ScreenShareService.onNotificationsAllowed?.invoke()
        }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        documents.close()
        media.close()
        clipboard.removePrimaryClipChangedListener(changed)
        ScreenShareService.clearControl()
        stopService(Intent(this, ScreenShareService::class.java))
        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        // WinPR needs a home directory even for a certificate-only probe.
        // Android does not normally set HOME for app processes.
        if (System.getenv("HOME").isNullOrEmpty()) {
            android.system.Os.setenv("HOME", filesDir.absolutePath, true)
        }
        super.configureFlutterEngine(flutterEngine)
        documents = LocalFiles(this, flutterEngine.dartExecutor.binaryMessenger) { media.count() }
        media = LocalMedia(this, flutterEngine.dartExecutor.binaryMessenger, clipboard) { clipboardRevision }
        clipboard.addPrimaryClipChangedListener(changed)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dev.hermesscreens/host")
            .setMethodCallHandler { call, result ->
                val input = PhoneInputService.current
                when (call.method) {
                    "count" -> result.success(media.count())
                    "syncAllowed" -> result.success(media.allowed())
                    "allowAlerts" -> {
                        if (Build.VERSION.SDK_INT >= 33 &&
                            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED &&
                            alertRequest == null) {
                            alertRequest = result
                            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 2930)
                        } else result.success(alertsAllowed())
                    }
                    "alert" -> {
                        notifyAttention()
                        result.success(null)
                    }
                    "viewerConnected" -> {
                        val message = if (call.arguments == true)
                            "Helper connected · Remote control allowed"
                        else "Helper connected · View only"
                        android.widget.Toast.makeText(applicationContext, message,
                            android.widget.Toast.LENGTH_SHORT).show()
                        result.success(null)
                    }
                    "androidAccess" -> result.success(input != null)
                    "androidSettings" -> try {
                        startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))
                        result.success(null)
                    } catch (_: Exception) {
                        result.error("access", "Open Accessibility in Android Settings.", null)
                    }
                    "androidTyping" -> result.success(Build.VERSION.SDK_INT >= 33)
                    "arm" -> if (input?.arm() == true) result.success(null)
                        else result.error("access", "Screen sharing or remote control is off.", null)
                    "input" -> {
                        val args = call.arguments as? List<*>
                        if (args != null && input?.input(args) == true) result.success(null)
                        else result.error("access", "Remote control is no longer available.", null)
                    }
                    "typing" -> { input?.enableTyping(true); result.success(null) }
                    "release" -> { input?.release(); result.success(null) }
                    "disarm" -> { input?.disarm(); result.success(null) }
                    else -> result.notImplemented()
                }
            }
        val projection = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dev.hermesscreens/projection")
        projection.setMethodCallHandler { call, result ->
            val service = Intent(this, ScreenShareService::class.java)
            when (call.method) {
                "start" -> {
                    service.putExtra("control",call.arguments == true)
                    ScreenShareService.onStopRequest = { projection.invokeMethod("stop", null) }
                    ScreenShareService.ready = result
                    try {
                        if (Build.VERSION.SDK_INT >= 26) startForegroundService(service)
                        else startService(service)
                        // Let the user stop sharing from other apps. Declining
                        // notifications still leaves the in-app Stop button.
                        if (Build.VERSION.SDK_INT >= 33 &&
                            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
                            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 2929)
                        }
                    } catch (e: Exception) {
                        ScreenShareService.ready = null
                        result.error("projection", "Open the app and approve screen sharing.", null)
                    }
                }
                "stop" -> {
                    ScreenShareService.clearControl()
                    ScreenShareService.onStopRequest = null
                    stopService(service)
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
        val power = getSystemService(PowerManager::class.java)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dev.hermesscreens/windows")
            .setMethodCallHandler { call, result ->
                if (call.method != "cpu") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                // Android restricts /proc/stat. Measure this process and system heat.
                val heat = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q)
                    power.currentThermalStatus else 0
                val capacity = SystemClock.elapsedRealtime() * Runtime.getRuntime().availableProcessors()
                result.success(listOf(Process.getElapsedCpuTime(), capacity, (heat - 1).coerceIn(0, 3)))
            }
    }
}
