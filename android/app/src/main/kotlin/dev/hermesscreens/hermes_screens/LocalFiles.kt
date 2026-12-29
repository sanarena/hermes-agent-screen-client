package dev.hermesscreens.hermes_screens

import android.app.Activity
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
internal class LocalFiles(private val activity: Activity, messenger: BinaryMessenger) {
    private val channel = MethodChannel(messenger, "dev.hermesscreens/files")
    private val resolver = activity.contentResolver
    private val worker = Executors.newSingleThreadExecutor()
    private val imports = File(activity.cacheDir, "imports")
    private val request = 2940
    private data class Pick(val kind: String, val output: File?, val reply: MethodChannel.Result)
    private var pending: Pick? = null

    init {
        worker.execute {
            File(activity.cacheDir, "clipboard").listFiles()?.filter {
                it.name.startsWith("preview-") && it.lastModified() < System.currentTimeMillis() - 86400000
            }?.forEach { it.delete() }
            imports.listFiles()?.filter { it.lastModified() < System.currentTimeMillis() - 86400000 }
                ?.forEach { it.deleteRecursively() }
        }
        channel.setMethodCallHandler(::pick)
    }

    fun close() {
        channel.setMethodCallHandler(null)
        pending = null
        worker.shutdown()
    }

    private fun mime(file: File) = MimeTypeMap.getSingleton()
        .getMimeTypeFromExtension(file.extension.lowercase()) ?: "application/octet-stream"

    private fun pick(call: MethodCall, reply: MethodChannel.Result) {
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
