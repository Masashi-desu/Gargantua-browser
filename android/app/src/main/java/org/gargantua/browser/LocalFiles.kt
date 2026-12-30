package org.gargantua.browser

import android.content.ContentResolver
import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.net.Uri
import android.provider.DocumentsContract
import android.provider.DocumentsContract.Document
import android.webkit.MimeTypeMap
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.InputStream
import java.nio.file.Files
import java.nio.file.LinkOption.NOFOLLOW_LINKS

internal data class LocalItem(
    val name: String, val uri: Uri, val mime: String, val size: Long? = null, val version: String? = null
) {
    val directory get() = mime == Document.MIME_TYPE_DIR
    val hidden get() = name.startsWith('.')
}

/** The picker, app Documents, or an explicit device grant supplies a root.
 * Provider document IDs are opaque, including for nested directories. */
internal data class LocalPath(val tree: Uri?, val parts: List<LocalItem>, val device: DeviceFolder? = null) {
    val item get() = parts.last()
    val address get() = device?.path(parts.drop(1).map { it.name })?.toString()
        ?: (listOf("~") + parts.drop(1).map { it.name }).joinToString("/")
    val parent get() = if (parts.size == 1) null else copy(parts = parts.dropLast(1))
    fun child(row: LocalItem) = copy(parts = parts + row)
}

internal sealed interface LocalContent {
    class Directory(val entries: List<LocalItem>) : LocalContent
    class Text(val value: String, val page: DeviceTextPage? = null) : LocalContent
    class Picture(val bitmap: Bitmap) : LocalContent
    class Unavailable(val message: String) : LocalContent
    data object Unsupported : LocalContent
}

internal class LocalHistory {
    private val locations = mutableListOf<LocalPath>()
    private var position = 0
    val path get() = locations.getOrNull(position - 1)
    val root get() = locations.firstOrNull()?.let { it.copy(parts = it.parts.take(1)) }
    val canGoForward get() = position < locations.size
    fun visit(next: LocalPath) {
        if (path == next) return
        locations.subList(position, locations.size).clear()
        locations.add(next)
        if (locations.size > 100) locations.removeAt(0)
        position = locations.size
    }
    fun correctKind(directory: Boolean) {
        val current = path ?: return
        val remote = current.device ?: return
        val parent = current.parent ?: return
        if (current.item.directory != directory) {
            locations[position - 1] = parent.child(remote.child(parent, current.item.name, directory))
        }
    }
    fun itemChanged(item: LocalPath, renamedTo: String?) {
        val remote = item.device ?: return
        val parent = item.parent ?: return
        if (path?.device != remote) return
        val prefix = item.parts.map { it.name }
        val revised = mutableListOf<LocalPath>()
        var cursor = 0
        for ((index, previous) in locations.withIndex()) {
            val next = when {
                previous.parts.take(prefix.size).map { it.name } != prefix -> previous
                renamedTo != null -> {
                    val first = parent.child(remote.child(parent, renamedTo, item.item.directory))
                    previous.parts.drop(prefix.size).fold(first) { path, child ->
                        path.child(remote.child(path, child.name, child.directory))
                    }
                }
                index == position - 1 -> parent
                else -> continue
            }
            if (revised.lastOrNull()?.address != next.address) revised.add(next)
            if (index < position) cursor = revised.size
        }
        locations.clear()
        locations.addAll(revised)
        position = cursor
    }
    fun back() { if (position > 0) position-- }
    fun forward() { if (canGoForward) position++ }
}

/** All filesystem and document-provider operations run on the IO dispatcher. */
internal class LocalFileReader(context: Context, private val resolver: ContentResolver = context.contentResolver) {
    private val documents = File(context.filesDir, "Documents")

    fun root(tree: Uri?): LocalPath {
        val folder = if (tree == null) {
            check((documents.isDirectory || documents.mkdirs()) && !Files.isSymbolicLink(documents.toPath()))
            LocalItem("書類", Uri.fromFile(documents), Document.MIME_TYPE_DIR)
        } else {
            require(tree.scheme == ContentResolver.SCHEME_CONTENT && DocumentsContract.isTreeUri(tree))
            val uri = DocumentsContract.buildDocumentUriUsingTree(tree, DocumentsContract.getTreeDocumentId(tree))
            val name = resolver.query(uri, arrayOf(Document.COLUMN_DISPLAY_NAME), null, null, null)?.use {
                if (it.moveToFirst()) it.getString(0) else null
            }
            LocalItem(name?.ifBlank { null } ?: "フォルダ", uri, Document.MIME_TYPE_DIR)
        }
        return LocalPath(tree, listOf(folder))
    }

    fun resolve(current: LocalPath?, input: String): LocalPath {
        require(current?.device == null)
        val outside = "メニューの「フォルダを開く」から、この項目を含むフォルダを選択してください。"
        var location = current ?: root(null)
        if (!location.item.directory) location = checkNotNull(location.parent)
        val path = when {
            input == "~" || input.startsWith("~/") -> {
                location = location.copy(parts = location.parts.take(1))
                input.drop(1)
            }
            // Never infer an absolute filesystem path from a provider's ID.
            // A picked folder can always be addressed by "~" in this tab.
            input.startsWith('/') -> {
                require(input == documents.path || input.startsWith(documents.path + "/")) { outside }
                location = root(null)
                input.removePrefix(documents.path)
            }
            else -> input
        }
        for (part in path.split('/')) {
            location = when (part) {
                "", "." -> location
                ".." -> requireNotNull(location.parent) { outside }
                else -> {
                    require(location.item.directory) { "フォルダを指定してください。" }
                    val matches = children(location).filter { it.name == part }
                    require(matches.isNotEmpty()) { "項目が見つかりません。パスを確認してください。" }
                    require(matches.size == 1) { "同名の項目があります。一覧から開いてください。" }
                    location.child(matches.single())
                }
            }
        }
        return location
    }

    fun read(path: LocalPath): LocalContent {
        require(path.device == null)
        if (path.item.directory) {
            return LocalContent.Directory(children(path).sortedWith(
                compareByDescending<LocalItem> { it.directory }.thenBy(String.CASE_INSENSITIVE_ORDER) { it.name }
            ))
        }
        val limit = if (image(path.item)) 16 * 1024 * 1024 else 1024 * 1024
        if ((path.item.size ?: 0) > limit) return LocalContent.Unsupported
        val stream = if (path.tree != null) checkNotNull(resolver.openInputStream(path.item.uri))
            else Files.newInputStream(localFile(path).toPath(), NOFOLLOW_LINKS)
        val data = stream.use { it.readBounded(limit) } ?: return LocalContent.Unsupported
        return preview(path.item, data)
    }

    private fun image(item: LocalItem) = item.mime in setOf("image/png", "image/jpeg", "image/webp", "image/gif",
        "image/bmp", "image/heic", "image/heif", "image/avif")

    fun preview(item: LocalItem, file: File, textIndex: Long = 0): LocalContent {
        if (image(item)) {
            val options = BitmapFactory.Options().apply { inJustDecodeBounds = true; inSampleSize = 1 }
            BitmapFactory.decodeFile(file.path, options)
            options.inJustDecodeBounds = false
            while (maxOf(options.outWidth, options.outHeight) / options.inSampleSize > 2560) options.inSampleSize *= 2
            return BitmapFactory.decodeFile(file.path, options)?.let { LocalContent.Picture(it) } ?: LocalContent.Unsupported
        }
        if (file.length() > 1024 * 1024) {
            val first = DeviceTextPage.read(file, 0) ?: return LocalContent.Unsupported
            return if (textIndex == 0L) first else DeviceTextPage.read(file, textIndex) ?: first
        }
        val data = file.inputStream().use { it.readBounded(1024 * 1024) } ?: return LocalContent.Unsupported
        return preview(item, data)
    }

    fun preview(item: LocalItem, data: ByteArray): LocalContent {
        if (image(item)) {
            val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true; inSampleSize = 1 }
            BitmapFactory.decodeByteArray(data, 0, data.size, bounds)
            bounds.inJustDecodeBounds = false
            while (maxOf(bounds.outWidth, bounds.outHeight) / bounds.inSampleSize > 2560) {
                bounds.inSampleSize *= 2
            }
            return BitmapFactory.decodeByteArray(data, 0, data.size, bounds)?.let { LocalContent.Picture(it) }
                ?: LocalContent.Unsupported
        }
        if (data.size > 1024 * 1024 || 0.toByte() in data) return LocalContent.Unsupported
        val text = runCatching { data.decodeToString(throwOnInvalidSequence = true) }.getOrNull()
        return if (text == null) LocalContent.Unsupported else LocalContent.Text(text)
    }

    private fun InputStream.readBounded(limit: Int): ByteArray? {
        val result = ByteArrayOutputStream()
        val buffer = ByteArray(8192)
        while (true) {
            val count = read(buffer)
            if (count < 0) break
            if (result.size() + count > limit) return null
            result.write(buffer, 0, count)
        }
        return result.toByteArray()
    }

    private fun localFile(path: LocalPath): File {
        val file = File(checkNotNull(path.item.uri.path))
        // Android may alias /data/user/0 to /data/data. Resolve both sides
        // before testing containment and compare path components.
        require(file.canonicalFile.toPath().startsWith(documents.canonicalFile.toPath())) {
            "このフォルダの外には移動できません。"
        }
        return file
    }

    private fun children(path: LocalPath): List<LocalItem> {
        if (path.tree == null) {
            val files = checkNotNull(localFile(path).listFiles())
            return files.mapNotNull { file ->
                if (Files.isDirectory(file.toPath(), NOFOLLOW_LINKS)) {
                    LocalItem(file.name, Uri.fromFile(file), Document.MIME_TYPE_DIR)
                } else if (Files.isRegularFile(file.toPath(), NOFOLLOW_LINKS)) {
                    val mime = MimeTypeMap.getSingleton().getMimeTypeFromExtension(file.extension.lowercase())
                    LocalItem(file.name, Uri.fromFile(file), mime ?: "application/octet-stream", file.length())
                } else null
            }
        }
        val uri = DocumentsContract.buildChildDocumentsUriUsingTree(path.tree,
            DocumentsContract.getDocumentId(path.item.uri))
        val columns = arrayOf(Document.COLUMN_DOCUMENT_ID, Document.COLUMN_DISPLAY_NAME,
            Document.COLUMN_MIME_TYPE, Document.COLUMN_SIZE)
        val cursor = checkNotNull(resolver.query(uri, columns, null, null, null))
        return cursor.use {
            check(!it.extras.getBoolean(DocumentsContract.EXTRA_LOADING) && !it.extras.containsKey(DocumentsContract.EXTRA_ERROR))
            val result = mutableListOf<LocalItem>()
            while (it.moveToNext()) {
                val id = it.getString(0) ?: continue
                val name = it.getString(1) ?: continue
                if (name.isEmpty() || name == "." || name == ".." || '/' in name) continue
                result.add(LocalItem(name, DocumentsContract.buildDocumentUriUsingTree(path.tree, id),
                    it.getString(2) ?: "application/octet-stream", if (it.isNull(3)) null else it.getLong(3)))
            }
            result
        }
    }
}
