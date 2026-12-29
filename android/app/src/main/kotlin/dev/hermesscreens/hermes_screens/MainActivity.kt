package dev.hermesscreens.hermes_screens

import android.Manifest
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

    override fun onRequestPermissionsResult(
        requestCode: Int, permissions: Array<out String>, grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == 2929 && grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED) {
            ScreenShareService.onNotificationsAllowed?.invoke()
        }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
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
        clipboard.addPrimaryClipChangedListener(changed)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dev.hermesscreens/host")
            .setMethodCallHandler { call, result ->
                val input = PhoneInputService.current
                when (call.method) {
                    "count" -> {
                        val desc = if (hasWindowFocus()) clipboard.primaryClipDescription else null
                        result.success(if (!hasWindowFocus()) null
                            else if (Build.VERSION.SDK_INT >= 26) desc?.timestamp ?: 0L
                            else clipboardRevision)
                    }
                    "syncAllowed" -> {
                        val desc = if (hasWindowFocus()) clipboard.primaryClipDescription else null
                        result.success(desc != null && desc.hasMimeType("text/plain") &&
                            desc.extras?.getBoolean("android.content.extra.IS_SENSITIVE", false) != true)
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
