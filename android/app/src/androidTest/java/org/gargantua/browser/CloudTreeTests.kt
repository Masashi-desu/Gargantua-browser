package org.gargantua.browser

import android.content.ContentResolver
import android.content.pm.ProviderInfo
import android.database.MatrixCursor
import android.os.CancellationSignal
import android.os.ParcelFileDescriptor
import android.provider.DocumentsContract
import android.provider.DocumentsContract.Document
import android.provider.DocumentsProvider
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.filters.SdkSuppress
import androidx.test.platform.app.InstrumentationRegistry
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import java.io.File

/** No installed provider, permission grant, network or shared user folder.
 * Exercise DocumentsContract and ContentResolver with rotating document IDs. */
@RunWith(AndroidJUnit4::class)
@SdkSuppress(minSdkVersion = 29)
class CloudTreeTests {
    private class Provider(private val root: File) : DocumentsProvider() {
        var renames = true
        private fun file(id: String): File {
            require(id.split('/').none { it.isEmpty() || it == "." || it == ".." })
            return File(root, id)
        }
        override fun onCreate() = true
        override fun queryRoots(projection: Array<out String>?) = MatrixCursor(projection ?: emptyArray())
        override fun queryDocument(documentId: String, projection: Array<out String>?) =
            query(projection, listOf(file(documentId)))

        override fun isChildDocument(parentDocumentId: String, documentId: String) =
            parentDocumentId == "root" && file(documentId).exists()

        override fun queryChildDocuments(parentDocumentId: String, projection: Array<out String>?, sortOrder: String?) =
            query(projection, root.listFiles().orEmpty().toList())

        private fun query(projection: Array<out String>?, files: List<File>): MatrixCursor {
            val columns = projection ?: arrayOf(Document.COLUMN_DOCUMENT_ID)
            val cursor = MatrixCursor(columns)
            for (item in files) cursor.addRow(columns.map { column ->
                when (column) {
                    Document.COLUMN_DOCUMENT_ID, Document.COLUMN_DISPLAY_NAME -> item.name
                    Document.COLUMN_FLAGS -> if (renames) Document.FLAG_SUPPORTS_RENAME else 0
                    Document.COLUMN_MIME_TYPE -> "application/octet-stream"
                    else -> null
                }
            })
            return cursor
        }
        override fun openDocument(documentId: String, mode: String, signal: CancellationSignal?) =
            ParcelFileDescriptor.open(file(documentId), ParcelFileDescriptor.parseMode(mode))
        override fun createDocument(parentDocumentId: String, mimeType: String, displayName: String): String {
            val id = if (parentDocumentId == "root") displayName else "$parentDocumentId/$displayName"
            check(if (mimeType == Document.MIME_TYPE_DIR) file(id).mkdir() else file(id).createNewFile())
            return id
        }
        override fun renameDocument(documentId: String, displayName: String): String {
            check(renames && file(documentId).renameTo(file(displayName)))
            return displayName
        }
        override fun deleteDocument(documentId: String) { check(file(documentId).delete()) }
    }

    @Test fun deviceExportPreservesFolderStructureAndDoesNotMergeWithExistingDocuments() = runBlocking {
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val base = File(context.cacheDir, uuid()).apply { check(mkdir()) }
        val cache = File(base, "downloads")
        val root = File(base, "documents").apply { check(mkdir()) }
        try {
            val provider = Provider(root)
            val info = ProviderInfo().apply {
                authority = context.packageName + ".test." + uuid()
                exported = true
                grantUriPermissions = true
                readPermission = "android.permission.MANAGE_DOCUMENTS"
                writePermission = readPermission
            }
            provider.attachInfo(context, info)
            val tree = DocumentsContract.buildTreeDocumentUri(info.authority, "root")
            val resolver = ContentResolver.wrap(provider)
            val content = ByteArray(1024 * 1024 + 11) { it.toByte() }
            val saved = DeviceExport.prepare(cache, listOf("資料"), "v1", true) { parts, stamp ->
                when (parts.last()) {
                    "資料" -> DeviceResponse("LAN", listOf(
                        fields("name" to "empty", "directory" to true, "version" to "v2"),
                        fields("name" to "猫 #1.bin", "directory" to false, "version" to "v3")
                    ), null, "v1")
                    "empty" -> DeviceResponse("LAN", emptyList(), null, "v2")
                    else -> {
                        check(stamp == "v3")
                        val file = File(cache, "received-123.tmp").apply { writeBytes(content) }
                        DeviceResponse("LAN", emptyList(), DeviceDownload(file, "v3"), "v3")
                    }
                }
            }
            saved.use { export ->
                export.save(resolver, tree)
                assertTrue(File(root, "資料/empty").isDirectory)
                assertArrayEquals(content, File(root, "資料/猫 #1.bin").readBytes())
                assertTrue(runCatching { export.save(resolver, tree) }.exceptionOrNull() is CloudIssue)
                assertArrayEquals(content, File(root, "資料/猫 #1.bin").readBytes())
            }
            assertTrue(cache.list().orEmpty().isEmpty())
            val attempt = runCatching {
                DeviceExport.prepare(cache, listOf("資料"), "before", true) { _, _ ->
                    DeviceResponse("LAN", emptyList(), null, "after")
                }
            }
            assertTrue(attempt.isFailure)
            assertTrue(cache.list().orEmpty().isEmpty())
            val source = File(base, "preview").apply { writeBytes(content) }
            val uri = DocumentsContract.createDocument(resolver,
                DocumentsContract.buildDocumentUriUsingTree(tree, "root"), "application/octet-stream", "copy.bin")
            DeviceExport.preview(DeviceDownload(source, "preview")).use { it.save(resolver, checkNotNull(uri)) }
            assertArrayEquals(content, File(root, "copy.bin").readBytes())
            assertTrue(source.exists())
        } finally {
            base.deleteRecursively()
        }
    }

    @Test fun localFolderUsesThePickedTreeWithoutSyncOrWriteAccess() {
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val root = File(context.cacheDir, uuid()).apply { check(mkdir()) }
        try {
            val provider = Provider(root)
            val info = ProviderInfo().apply {
                authority = context.packageName + ".test." + uuid()
                exported = true
                grantUriPermissions = true
                readPermission = "android.permission.MANAGE_DOCUMENTS"
                writePermission = readPermission
            }
            provider.attachInfo(context, info)
            val tree = DocumentsContract.buildTreeDocumentUri(info.authority, "root")
            val reader = LocalFileReader(context, ContentResolver.wrap(provider))
            val directory = reader.root(tree)
            File(root, "資料 #1.txt").writeText("読み取り")
            File(root, ".hidden").writeText("hidden")
            assertNull(directory.parent)
            val listing = reader.read(directory) as LocalContent.Directory
            assertEquals(1, listing.entries.count { it.hidden })
            val file = reader.resolve(directory, "~/資料 #1.txt")
            assertEquals("読み取り", (reader.read(file) as LocalContent.Text).value)
            assertEquals(directory, file.parent)
            assertTrue(runCatching { reader.resolve(file, "../outside") }.isFailure)
            assertEquals(setOf("資料 #1.txt", ".hidden"), root.list().orEmpty().toSet())
        } finally {
            root.deleteRecursively()
        }
    }

    @Test fun validatesAndReplacesDocumentsWithoutOverwritingAConflict() {
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val root = File(context.cacheDir, uuid()).apply { check(mkdir()) }
        try {
            val provider = Provider(root)
            val info = ProviderInfo().apply {
                authority = context.packageName + ".test." + uuid()
                exported = true
                grantUriPermissions = true
                readPermission = "android.permission.MANAGE_DOCUMENTS"
                writePermission = readPermission
            }
            provider.attachInfo(context, info)
            val tree = CloudTree(ContentResolver.wrap(provider),
                DocumentsContract.buildTreeDocumentUri(info.authority, "root").toString())
            val name = "gargantua-" + "b".repeat(32) + "-" + uuid() + ".gcs"
            File(root, "keep").writeText("unrelated")
            assertTrue(tree.list().isEmpty())
            tree.write(name, "first".toByteArray(), null)
            assertEquals(listOf(name), tree.list())
            val old = tree.read(name).signature
            tree.write(name, "updated".toByteArray(), old)
            assertEquals("updated", String(tree.read(name).bytes))
            assertTrue(runCatching { tree.write(name, "stale".toByteArray(), old) }.exceptionOrNull() is CloudIssue)
            provider.renames = false
            tree.write(name, "short".toByteArray(), tree.read(name).signature)
            assertEquals("short", String(tree.read(name).bytes))
            assertEquals(setOf(name, "keep"), root.list().orEmpty().toSet())
            assertEquals("unrelated", File(root, "keep").readText())
        } finally {
            root.deleteRecursively()
        }
    }
}
