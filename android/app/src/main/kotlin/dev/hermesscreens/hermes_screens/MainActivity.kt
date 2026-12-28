package dev.hermesscreens.hermes_screens

import android.os.Build
import android.os.PowerManager
import android.os.Process
import android.os.SystemClock
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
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
