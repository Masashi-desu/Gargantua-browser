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
            require(id != "." && id != ".." && '/' !in id)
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
            check(parentDocumentId == "root" && file(displayName).createNewFile())
            return displayName
        }
        override fun renameDocument(documentId: String, displayName: String): String {
            check(renames && file(documentId).renameTo(file(displayName)))
            return displayName
        }
        override fun deleteDocument(documentId: String) { check(file(documentId).delete()) }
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
