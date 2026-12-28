package dev.hermesscreens.hermes_screens

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.PowerManager
import android.os.Process
import android.os.SystemClock
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    override fun onRequestPermissionsResult(
        requestCode: Int, permissions: Array<out String>, grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == 2929 && grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED) {
            ScreenShareService.onNotificationsAllowed?.invoke()
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val projection = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dev.hermesscreens/projection")
        projection.setMethodCallHandler { call, result ->
            val service = Intent(this, ScreenShareService::class.java)
            when (call.method) {
                "start" -> {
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
