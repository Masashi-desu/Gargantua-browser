package org.gargantua.browser

import android.content.ContentResolver
import android.net.Uri
import android.provider.DocumentsContract
import android.provider.DocumentsContract.Document
import android.webkit.MimeTypeMap
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import java.io.File
import java.nio.file.Files

/** Only a completed download is offered to the system document picker.
 * Preview files belong to LocalTabs. A folder export owns a private tree. */
internal class DeviceExport private constructor(
    val file: File, private val stage: File?, val directory: Boolean
) : AutoCloseable {
    override fun close() {
        stage?.deleteRecursively()
    }

    suspend fun save(resolver: ContentResolver, destination: Uri) {
        require(destination.scheme == ContentResolver.SCHEME_CONTENT)
        if (!directory) {
            write(resolver, file, destination)
            return
        }
        require(DocumentsContract.isTreeUri(destination))
        val id = DocumentsContract.getTreeDocumentId(destination)
        val root = DocumentsContract.buildDocumentUriUsingTree(destination, id)
        val children = DocumentsContract.buildChildDocumentsUriUsingTree(destination, id)
        checkNotNull(resolver.query(children, arrayOf(Document.COLUMN_DISPLAY_NAME), null, null, null)).use { cursor ->
            check(!cursor.extras.getBoolean(DocumentsContract.EXTRA_LOADING) &&
                !cursor.extras.containsKey(DocumentsContract.EXTRA_ERROR))
            while (cursor.moveToNext()) {
                if (file.name.equals(cursor.getString(0), ignoreCase = true)) {
                    throw CloudIssue("保存先に同名の項目があります。別のフォルダを選んでください。")
                }
            }
        }
        create(resolver, file, root)
    }

    private suspend fun create(resolver: ContentResolver, source: File, parent: Uri) {
        currentCoroutineContext().ensureActive()
        val folder = source.isDirectory
        val type = if (folder) Document.MIME_TYPE_DIR else
            MimeTypeMap.getSingleton().getMimeTypeFromExtension(source.extension.lowercase()) ?: "application/octet-stream"
        val uri = checkNotNull(DocumentsContract.createDocument(resolver, parent, type, source.name))
        if (folder) checkNotNull(source.listFiles()).forEach { create(resolver, it, uri) }
        else write(resolver, source, uri)
    }

    private suspend fun write(resolver: ContentResolver, source: File, uri: Uri) {
        source.inputStream().use { input ->
            checkNotNull(resolver.openOutputStream(uri, "wt")).use { output ->
                val buffer = ByteArray(128 * 1024)
                while (true) {
                    currentCoroutineContext().ensureActive()
                    val count = input.read(buffer)
                    if (count < 0) break
                    output.write(buffer, 0, count)
                }
            }
        }
    }

    companion object {
        fun preview(copy: DeviceDownload) = DeviceExport(copy.file, null, false)

        fun removeInterrupted(cache: File) {
            val pattern = Regex("export-[a-f0-9-]{36}")
            cache.listFiles()?.filter { pattern.matches(it.name) && it.isDirectory && !Files.isSymbolicLink(it.toPath()) }
                ?.forEach { it.deleteRecursively() }
        }

        suspend fun prepare(
            cache: File, parts: List<String>, version: String?, directory: Boolean,
            read: suspend (List<String>, String?) -> DeviceResponse
        ): DeviceExport {
            check(cache.isDirectory || cache.mkdirs())
            val stage = File(cache, "export-" + uuid())
            check(stage.mkdir())
            try {
                val item = collect(stage, parts, version, directory, read)
                return DeviceExport(item, stage, directory)
            } catch (error: Exception) {
                stage.deleteRecursively()
                throw error
            }
        }

        private suspend fun collect(
            parent: File, parts: List<String>, version: String?, directory: Boolean,
            read: suspend (List<String>, String?) -> DeviceResponse
        ): File {
            currentCoroutineContext().ensureActive()
            require(parts.size in 1..128)
            val name = deviceName(parts.last())
            val result = read(parts, version)
            val copy = result.download
            val target = File(parent, name)
            try {
                require(version == null || version == result.version)
                require(directory == (copy == null))
                if (copy != null) {
                    Files.move(copy.file.toPath(), target.toPath())
                } else {
                    check(target.mkdir())
                    for (row in result.entries) {
                        collect(target, parts + row.getString("name"), row.text("version"), row.getBoolean("directory"), read)
                    }
                }
                return target
            } finally {
                copy?.file?.delete()
            }
        }
    }
}

internal fun deviceName(name: String): String {
    if (name.isBlank() || name.startsWith('.') || name.endsWith('.') || name.endsWith(' ') ||
        '/' in name || '\\' in name || ':' in name || name.any(Char::isISOControl) || name.toByteArray().size > 768) {
        throw CloudIssue("PC で使用できる名前を指定してください。")
    }
    return name
}
