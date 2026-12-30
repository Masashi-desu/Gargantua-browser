package org.gargantua.browser

import android.content.ContentResolver
import android.net.Uri
import android.provider.DocumentsContract
import android.provider.DocumentsContract.Document
import androidx.core.net.toUri

/** Only immediate children of the document tree the user explicitly picked.
 * Always re-query document IDs after a rename. Providers may rotate them. */
internal class CloudTree(private val resolver: ContentResolver, location: String) : CloudTransport {
    private val tree = location.toUri()
    private val parent: Uri
    private val children: Uri
    private class Row(val uri: Uri, val flags: Int)
    private var entries = emptyMap<String, Row>()
    init {
        require(tree.scheme == ContentResolver.SCHEME_CONTENT && DocumentsContract.isTreeUri(tree))
        val id = DocumentsContract.getTreeDocumentId(tree)
        parent = DocumentsContract.buildDocumentUriUsingTree(tree, id)
        children = DocumentsContract.buildChildDocumentsUriUsingTree(tree, id)
    }

    private fun scan(): Map<String, Row> {
        val rows = mutableMapOf<String, Row>()
        val columns = arrayOf(Document.COLUMN_DOCUMENT_ID, Document.COLUMN_DISPLAY_NAME,
            Document.COLUMN_MIME_TYPE, Document.COLUMN_FLAGS)
        val result = resolver.query(children, columns, null, null, null) ?: throw CloudIssue("フォルダを取得できません。")
        result.use {
            if (it.extras.getBoolean(DocumentsContract.EXTRA_LOADING) || it.extras.containsKey(DocumentsContract.EXTRA_ERROR))
                throw CloudIssue("プロバイダからファイルを取得中です。再試行します。")
            while (it.moveToNext()) {
                val name = it.getString(1) ?: continue
                if (!syncName.matches(name) || it.getString(2) == Document.MIME_TYPE_DIR) continue
                if (name in rows) throw CloudIssue("同じ名前の同期ファイルが複数あります。")
                rows[name] = Row(DocumentsContract.buildDocumentUriUsingTree(tree, it.getString(0)), it.getInt(3))
            }
        }
        entries = rows
        return rows
    }

    override fun list() = scan().keys.toList()

    private fun bytes(uri: Uri, limit: Int = CLOUD_LIMIT): ByteArray = checkNotNull(resolver.openInputStream(uri)).use { it.bounded(limit) }
    override fun read(name: String): CloudFile = CloudFile(bytes(entries.getValue(name).uri, cloudLimit(name)))

    private fun create(name: String): Uri = checkNotNull(
        DocumentsContract.createDocument(resolver, parent, "application/octet-stream", name)
    )

    private fun verifyWrite(uri: Uri, data: ByteArray) {
        checkNotNull(resolver.openOutputStream(uri, "wt")).use { it.write(data) }
        if (!bytes(uri).contentEquals(data)) throw CloudIssue("書き込みを確認できません。プロバイダの同期状態を確認してください。")
    }

    private fun rename(uri: Uri, name: String) = checkNotNull(DocumentsContract.renameDocument(resolver, uri, name))

    override fun write(name: String, data: ByteArray, replacing: CloudSignature?) {
        require(syncName.matches(name) && data.size in 1..cloudLimit(name))
        val live = scan()[name]
        if (live == null && replacing == null) {
            val fresh = create(name)
            try {
                verifyWrite(fresh, data)
                if (scan()[name]?.uri != fresh) throw CloudIssue("このプロバイダは同期ファイルの名前を保持できません。")
            } catch (e: Exception) {
                runCatching { DocumentsContract.deleteDocument(resolver, fresh) }
                throw e
            }
            return
        }
        val original = live?.let { bytes(it.uri) }
        if (original == null || replacing == null || CloudSignature(original).digest != replacing.digest)
            throw CloudIssue("ファイルが変更されたため再試行します。")
        if (live.flags and Document.FLAG_SUPPORTS_RENAME == 0) {
            // Some SAF stores only implement replace-in-place. Keep the last
            // verified bytes until the replacement has been read back.
            try { verifyWrite(live.uri, data) }
            catch (e: Exception) {
                runCatching { verifyWrite(live.uri, original) }
                throw e
            }
            return
        }
        val temporary = create("$name.${uuid()}.partial")
        var staged = true
        try {
            verifyWrite(temporary, data)
            if (!bytes(live.uri).contentEquals(original)) throw CloudIssue("ファイルが変更されました。")
            val old = rename(live.uri, "$name.${uuid()}.previous")
            try {
                val saved = rename(temporary, name)
                staged = false
                if (scan()[name]?.uri != saved || !bytes(saved).contentEquals(data)) {
                    runCatching { DocumentsContract.deleteDocument(resolver, saved) }
                    throw CloudIssue("同期ファイルを確認できません。")
                }
            } catch (e: Exception) {
                runCatching { rename(old, name) }
                throw e
            }
            DocumentsContract.deleteDocument(resolver, old)
        } finally {
            if (staged) runCatching { DocumentsContract.deleteDocument(resolver, temporary) }
        }
    }
}
