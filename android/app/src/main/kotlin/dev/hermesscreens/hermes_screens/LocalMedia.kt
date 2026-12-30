package dev.hermesscreens.hermes_screens

import android.app.Activity
import android.content.ClipData
import android.content.ClipDescription
import android.content.ClipboardManager
import android.os.Build
import androidx.core.content.FileProvider
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.UUID
import java.util.concurrent.Executors

class ClipboardProvider : FileProvider()

internal class LocalMedia(
    private val activity: Activity, messenger: BinaryMessenger,
    private val clipboard: ClipboardManager, private val legacyCount: () -> Long
) {
    private val channel = MethodChannel(messenger, "dev.hermesscreens/media")
    private val worker = Executors.newSingleThreadExecutor()
    private val directory = File(activity.cacheDir, "clipboard")
    private val types = mapOf(
        "jpg" to "image/jpeg", "png" to "image/png", "webp" to "image/webp",
        "gif" to "image/gif", "mp4" to "video/mp4", "mov" to "video/quicktime",
        "mp3" to "audio/mpeg", "m4a" to "audio/mp4", "wav" to "audio/wav"
    )
    private val limit = 24 * 1024 * 1024

    init {
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "readMedia", "readInline" -> read(result)
                "writeMedia", "writeInline" -> write(call, result)
                else -> result.notImplemented()
            }
        }
        worker.execute { prune() }
    }

    private fun prune() {
        directory.listFiles()?.sortedByDescending { it.lastModified() }?.forEachIndexed { i, file ->
            if (i >= 3 || file.lastModified() < System.currentTimeMillis() - 86400000) file.delete()
        }
    }

    fun close() {
        channel.setMethodCallHandler(null)
        worker.shutdown()
    }

    fun count(): Long? {
        if (!activity.hasWindowFocus()) return null
        return if (Build.VERSION.SDK_INT >= 26) clipboard.primaryClipDescription?.timestamp ?: 0L
            else legacyCount()
    }

    private fun mediaType(desc: ClipDescription) = types.values.any { desc.hasMimeType(it) }

    fun allowed(): Boolean {
        if (!activity.hasWindowFocus()) return false
        val desc = clipboard.primaryClipDescription ?: return false
        return desc.label != "ScreenRobin files" && desc.extras?.getBoolean("android.content.extra.IS_SENSITIVE", false) != true &&
            (desc.hasMimeType("text/plain") || mediaType(desc))
    }

    private fun read(result: MethodChannel.Result) {
        val revision = count() ?: return result.success(null)
        if (!allowed() || clipboard.primaryClipDescription?.let(::mediaType) != true)
            return result.success(null)
        val clip = clipboard.primaryClip ?: return result.success(null)
        if (clip.itemCount != 1) return result.success(null)
        val uri = clip.getItemAt(0).uri ?: return result.success(null)
        // Do not open web links, raw files, text-only clips or arbitrary attachments.
        if (uri.scheme != "content") return result.success(null)
        worker.execute {
            try {
                val resolver = activity.contentResolver
                val type = resolver.getType(uri)
                val bytes = if (type in types.values && clip.description.hasMimeType(type))
                    TransferLimit(limit.toLong()).bytes(requireNotNull(resolver.openInputStream(uri)))
                    else null
                activity.runOnUiThread { result.success(if (revision == count()) bytes else null) }
            } catch (_: Exception) {
                activity.runOnUiThread { result.error("media", "Choose accessible media up to 24 MiB.", null) }
            }
        }
    }

    private fun write(call: MethodCall, result: MethodChannel.Result) {
        val kind = call.argument<String>("kind")
        val bytes = call.argument<ByteArray>("bytes")
        val type = types[kind]
        if (type == null || bytes == null || bytes.size !in 1..limit)
            return result.error("media", "Unsupported or oversized clipboard media.", null)
        val revision = call.argument<Number>("count")?.toLong()
        if (!activity.hasWindowFocus() || (revision != null && revision != count()))
            return result.success(null)
        worker.execute {
            val file = File(directory, "${UUID.randomUUID()}.$kind")
            try {
                directory.mkdirs()
                prune()
                file.writeBytes(bytes)
                val uri = FileProvider.getUriForFile(activity, activity.packageName + ".clipboard", file)
                activity.runOnUiThread {
                    if (!activity.hasWindowFocus() || (revision != null && revision != count())) {
                        file.delete()
                        result.success(null)
                    } else try {
                        clipboard.setPrimaryClip(ClipData("ScreenRobin", arrayOf(type), ClipData.Item(uri)))
                        activity.window.decorView.post {
                            result.success(if (revision == null) null else count())
                        }
                    } catch (_: Exception) {
                        file.delete()
                        result.error("media", "Clipboard unavailable.", null)
                    }
                }
            } catch (_: Exception) {
                file.delete()
                activity.runOnUiThread { result.error("media", "Cannot prepare clipboard media.", null) }
            }
        }
    }
}
