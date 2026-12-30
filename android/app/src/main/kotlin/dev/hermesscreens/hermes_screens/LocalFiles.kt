package dev.hermesscreens.hermes_screens

import android.app.Activity
import android.content.ClipData
import android.content.ClipboardManager
import android.view.DragEvent
import android.view.View
import androidx.core.content.FileProvider
import android.content.Intent
import android.net.Uri
import android.provider.DocumentsContract as Docs
import android.provider.DocumentsContract.Document as Doc
import android.provider.OpenableColumns
import android.webkit.MimeTypeMap
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.InputStream
import java.io.OutputStream
import java.util.UUID
import java.util.concurrent.Executors

internal class TransferLimit(var remaining: Long) {
    private var count = 0

    fun entry(depth: Int) {
        require(depth <= 32 && ++count <= 1024)
    }

    fun copy(input: InputStream, output: OutputStream) {
        val buffer = ByteArray(64 * 1024)
        while (true) {
            val read = input.read(buffer)
            if (read < 0) return
            remaining -= read
            require(remaining >= 0)
            output.write(buffer, 0, read)
        }
    }

    fun bytes(input: InputStream) = ByteArrayOutputStream().use { out ->
        input.use { copy(it, out) }
        out.toByteArray()
    }
}

// Temporary document grants only. Never resolve a provider URI to a filesystem path.
internal class LocalFiles(private val activity: Activity, messenger: BinaryMessenger, private val revision: () -> Long?) {
    private val channel = MethodChannel(messenger, "dev.hermesscreens/files")
    private val drops = MethodChannel(messenger, "dev.hermesscreens/sftp-drag")
    private val clipboard = activity.getSystemService(Activity.CLIPBOARD_SERVICE) as ClipboardManager
    private var accepting = false
    private var owner = 0
    private val shared = File(activity.cacheDir, "clipboard").apply { mkdirs() }
    private val resolver = activity.contentResolver
    private val worker = Executors.newSingleThreadExecutor()
    private val imports = File(activity.cacheDir, "imports")
    private val request = 2940
    private data class Pick(val kind: String, val output: File?, val reply: MethodChannel.Result)
    private var pending: Pick? = null

    init {
        worker.execute {
            File(activity.cacheDir, "clipboard").listFiles()?.filter {
                (it.name.startsWith("preview-") || it.name.startsWith("ScreenRobin-")) && it.lastModified() < System.currentTimeMillis() - 86400000
            }?.forEach { it.deleteRecursively() }
            imports.listFiles()?.filter { it.lastModified() < System.currentTimeMillis() - 86400000 }
                ?.forEach { it.deleteRecursively() }
        }
        channel.setMethodCallHandler(::pick)
        drops.setMethodCallHandler { call, result ->
            when (call.method) {
                "enabled" -> {
                    owner++
                    accepting = call.arguments == true
                    if (accepting) activity.window.decorView.setOnDragListener(::drag)
                    else activity.window.decorView.setOnDragListener(null)
                    result.success(null)
                }
                "export" -> {
                    val view = activity.window.decorView
                    val data = filesClip(call.arguments as? List<*>)
                    result.success(data != null && view.startDragAndDrop(data,
                        object : View.DragShadowBuilder() {
                            override fun onProvideShadowMetrics(size: android.graphics.Point, touch: android.graphics.Point) {
                                size.set(96, 96)
                                touch.set(48, 48)
                            }
                            override fun onDrawShadow(canvas: android.graphics.Canvas) {
                                activity.applicationInfo.loadIcon(activity.packageManager).apply {
                                    setBounds(0, 0, 96, 96)
                                    draw(canvas)
                                }
                            }
                        }, this,
                        View.DRAG_FLAG_GLOBAL or View.DRAG_FLAG_GLOBAL_URI_READ))
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun filesClip(paths: List<*>?): ClipData? = runCatching {
        require(paths != null && paths.size in 1..1024)
        val files = paths.map {
            val file = File(it as String).canonicalFile
            require(file.parentFile?.parentFile == shared.canonicalFile && file.exists())
            file
        }
        val items = files.map {
            ClipData.Item(FileProvider.getUriForFile(activity, activity.packageName + ".clipboard", it))
        }
        ClipData("ScreenRobin files", files.map(::mime).distinct().toTypedArray(), items.first()).also {
            for (item in items.drop(1)) it.addItem(item)
        }
    }.getOrNull()

    private fun stageClip(clip: ClipData?, reply: MethodChannel.Result?, finished: () -> Unit) {
        val current = owner
        val uris = clip?.let { data -> (0 until data.itemCount).mapNotNull { data.getItemAt(it).uri } }
        if (clip == null || uris.isNullOrEmpty() || uris.size != clip.itemCount ||
            uris.size > 1024 || uris.any { it.scheme != "content" }) {
            reply?.success(null)
            finished()
            return
        }
        worker.execute {
            val files = runCatching { stage(uris, false) }.getOrNull()
            activity.runOnUiThread {
                finished()
                if (reply != null) {
                    if (files == null) reply.error("files", "Can't access these files. Use Send files.", null)
                    else reply.success(files)
                } else if (accepting && current == owner) {
                    drops.invokeMethod(if (files == null) "dropFailed" else "drop", files)
                }
            }
        }
    }

    private fun drag(view: View, event: DragEvent): Boolean {
        if (!accepting || event.localState === this) return false
        if (event.action == DragEvent.ACTION_DROP) {
            val grant = activity.requestDragAndDropPermissions(event)
            stageClip(event.clipData, null) { grant?.release() }
        }
        return true
    }

    fun close() {
        accepting = false
        activity.window.decorView.setOnDragListener(null)
        drops.setMethodCallHandler(null)
        channel.setMethodCallHandler(null)
        pending = null
        worker.shutdown()
    }

    private fun mime(file: File) = MimeTypeMap.getSingleton()
        .getMimeTypeFromExtension(file.extension.lowercase()) ?: "application/octet-stream"

    private fun pick(call: MethodCall, reply: MethodChannel.Result) {
        when (call.method) {
            "clipboardRoot" -> return reply.success(shared.path)
            "readFiles" -> {
                if (!activity.hasWindowFocus()) return reply.success(null)
                val desc = clipboard.primaryClipDescription
                if (desc == null || desc.extras?.getBoolean("android.content.extra.IS_SENSITIVE", false) == true ||
                    desc.label != "ScreenRobin files" && (desc.hasMimeType("image/*") ||
                    desc.hasMimeType("audio/*") || desc.hasMimeType("video/*"))) return reply.success(null)
                return stageClip(clipboard.primaryClip, reply) {}
            }
            "writeFiles" -> {
                val expected = call.argument<Number>("revision")?.toLong()
                val clip = filesClip(call.argument<List<*>>("paths"))
                if (clip == null || !activity.hasWindowFocus() || expected != null && revision() != expected)
                    return reply.success(false)
                clipboard.setPrimaryClip(clip)
                return reply.success(true)
            }
        }
        if (call.method == "quickLook") {
            try {
                val file = File(call.arguments as String).canonicalFile
                require(file.parentFile?.parentFile == activity.cacheDir.canonicalFile &&
                        file.parentFile?.name?.startsWith("screenrobin-preview-") == true)
                val type = mime(file)
                require(type == "application/pdf" || type.startsWith("video/") || type.startsWith("audio/"))
                val share = File(activity.cacheDir, "clipboard").apply { mkdirs() }
                val preview = File(share, "preview-"+UUID.randomUUID()+"."+file.extension)
                require(file.renameTo(preview))
                val uri = FileProvider.getUriForFile(activity, activity.packageName + ".clipboard", preview)
                val intent = Intent(Intent.ACTION_VIEW).setDataAndType(uri, type)
                    .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                activity.startActivity(intent)
                reply.success(null)
            } catch (_: Exception) {
                reply.error("viewer", "No compatible viewer available.", null)
            }
            return
        }
        if (call.method == "discard") {
            val parent = File(call.arguments as String).canonicalFile.parentFile
            if (parent != null && parent.parentFile == imports.canonicalFile) {
                worker.execute { parent.deleteRecursively() }
            }
            return reply.success(null)
        }
        if (pending != null) return reply.error("busy", "Finish the open file dialog.", null)
        try {
            val output = if (call.method == "export") {
                val file = File(call.arguments as String).canonicalFile
                require(listOf(activity.cacheDir, activity.codeCacheDir).any {
                    file.path.startsWith(it.canonicalPath + File.separator)
                } && file.exists())
                file
            } else null
            val intent = when (call.method) {
                "pickKeyBytes", "pickFiles" -> Intent(Intent.ACTION_OPEN_DOCUMENT)
                    .addCategory(Intent.CATEGORY_OPENABLE).setType("*/*")
                    .putExtra(Intent.EXTRA_ALLOW_MULTIPLE, call.method == "pickFiles")
                "pickFolder" -> Intent(Intent.ACTION_OPEN_DOCUMENT_TREE)
                "export" -> if (output!!.isDirectory) Intent(Intent.ACTION_OPEN_DOCUMENT_TREE)
                    else Intent(Intent.ACTION_CREATE_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE)
                        .setType(mime(output)).putExtra(Intent.EXTRA_TITLE, output.name)
                else -> return reply.notImplemented()
            }
            pending = Pick(call.method, output, reply)
            activity.startActivityForResult(intent, request)
        } catch (_: Exception) {
            pending = null
            reply.error("files", "Cannot open the system file picker.", null)
        }
    }

    fun handle(code: Int, result: Int, data: Intent?): Boolean {
        if (code != request) return false
        val pick = pending ?: return true
        pending = null
        if (result != Activity.RESULT_OK || data == null) {
            if (pick.output == null) pick.reply.success(null)
            else pick.reply.error("cancelled", "Save canceled.", null)
            return true
        }
        worker.execute {
            try {
                val clip = data.clipData
                val uris = if (clip == null) listOf(requireNotNull(data.data))
                    else (0 until clip.itemCount).map { requireNotNull(clip.getItemAt(it).uri) }
                require(uris.size in 1..1024 && uris.all { it.scheme == "content" })
                val value = when (pick.kind) {
                    "pickKeyBytes" -> TransferLimit(256L * 1024)
                        .bytes(requireNotNull(resolver.openInputStream(uris.single())))
                    "export" -> {
                        val target = uris.single()
                        val file = requireNotNull(pick.output)
                        if (file.isDirectory) exportTree(file, tree(target))
                        else exportFile(file, target)
                        null
                    }
                    else -> stage(uris, pick.kind == "pickFolder")
                }
                activity.runOnUiThread { pick.reply.success(value) }
            } catch (_: Exception) {
                activity.runOnUiThread {
                    pick.reply.error("files", if (pick.output != null)
                        "Save failed. Check free space and the destination for partial files."
                        else "Check file access, names and the 512 MiB transfer limit.", null)
                }
            }
        }
        return true
    }

    private fun tree(uri: Uri) = Docs.buildDocumentUriUsingTree(uri, Docs.getTreeDocumentId(uri))

    private fun stage(uris: List<Uri>, folder: Boolean): List<String> {
        val batch = File(imports, UUID.randomUUID().toString())
        val limit = TransferLimit(512L * 1024 * 1024)
        require(batch.mkdirs())
        try {
            return uris.map { raw ->
                val uri = if (folder) tree(raw) else raw
                val name = resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
                    ?.use { if (it.moveToFirst()) it.getString(0) else null }
                stageItem(uri, batch, requireNotNull(name), folder, limit, 1).path
            }
        } catch (e: Exception) {
            batch.deleteRecursively()
            throw e
        }
    }

    private fun stageItem(uri: Uri, parent: File, name: String, folder: Boolean,
                          limit: TransferLimit, depth: Int): File {
        limit.entry(depth)
        require(name.isNotEmpty() && name != "." && name != ".." &&
            name.none { it < ' ' || it in "/\\:" })
        val file = File(parent, name)
        if (!folder) {
            require(file.createNewFile())
            requireNotNull(resolver.openInputStream(uri)).use { input ->
                file.outputStream().use { limit.copy(input, it) }
            }
        } else {
            require(!name.startsWith('.') && file.mkdir())
            val children = Docs.buildChildDocumentsUriUsingTree(uri, Docs.getDocumentId(uri))
            val fields = arrayOf(Doc.COLUMN_DOCUMENT_ID, Doc.COLUMN_DISPLAY_NAME, Doc.COLUMN_MIME_TYPE)
            requireNotNull(resolver.query(children, fields, null, null, null)).use { rows ->
                while (rows.moveToNext()) {
                    val child = rows.getString(1)
                    if (child.startsWith('.')) continue
                    stageItem(Docs.buildDocumentUriUsingTree(uri, rows.getString(0)),
                        file, child, rows.getString(2) == Doc.MIME_TYPE_DIR, limit, depth + 1)
                }
            }
        }
        return file
    }

    private fun exportTree(file: File, parent: Uri) {
        val type = if (file.isDirectory) Doc.MIME_TYPE_DIR else mime(file)
        val destination = requireNotNull(Docs.createDocument(resolver, parent, type, file.name))
        if (file.isDirectory) requireNotNull(file.listFiles()).forEach { exportTree(it, destination) }
        else exportFile(file, destination)
    }

    private fun exportFile(file: File, uri: Uri) {
        requireNotNull(resolver.openOutputStream(uri, "wt")).use { out ->
            file.inputStream().use { it.copyTo(out, 64 * 1024) }
        }
    }
}
