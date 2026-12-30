package org.gargantua.browser

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.AtomicFile
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

internal val syncCategories = linkedMapOf(
    "history" to "閲覧履歴", "tabs" to "開いているタブ", "favorites" to "お気に入り",
    "bookmarks" to "ブックマークとフォルダ", "settings" to "ブラウザ設定", "home" to "カスタムホーム"
)

internal class CloudIssue(message: String) : Exception(message)

internal fun cloudError(error: Exception): String = when (error) {
    is CloudIssue -> error.message.orEmpty()
    is CoreFailure -> when (error.kind) {
        "InvalidSyncKey" -> "管理 PC でこの端末の登録を確認してください。"
        "SyncTooLarge", "FrameTooLarge" -> "データの上限を超えました。同期項目を減らしてください。"
        else -> "同期ファイルを検証できません。上書きせずに停止しました。"
    }
    is SecurityException -> "フォルダへのアクセスを許可してください。"
    else -> "同期先に接続できません。通信状況とフォルダを確認してください。"
}

internal data class CloudTarget(
    val id: String = uuid(), val label: String, val location: String,
    val user: String? = null, val password: String? = null, val completed: Long = 0
) {
    fun json() = fields("id" to id, "label" to label, "location" to location,
        "user" to user, "password" to password, "completed" to completed)
    override fun toString() = "CloudTarget($id)"
}

internal data class CloudSettings(
    val enabled: Boolean = false, val key: String? = null, val name: String = "Android " + uuid().take(4),
    val sections: Set<String> = syncCategories.keys - "home", val targets: List<CloudTarget> = emptyList()
) {
    fun encode() = fields("enabled" to enabled, "registrationKey" to key, "name" to name,
        "sections" to JSONArray(sections.toList()), "targets" to JSONArray(targets.map { it.json() })).toString()
    override fun toString() = "CloudSettings(enabled=$enabled)"

    companion object {
        fun decode(text: String): CloudSettings {
            val data = JSONObject(text)
            val sections = data.getJSONArray("sections")
            val key = data.text("registrationKey")?.takeIf { it.startsWith("M2-") }
            return CloudSettings(key != null && data.getBoolean("enabled"), key, data.getString("name"),
                (0 until sections.length()).map { sections.getString(it) }.toSet(),
                data.getJSONArray("targets").objects().map {
                    CloudTarget(it.getString("id"), it.getString("label"), it.getString("location"),
                        it.text("user"), it.text("password"), if (key == null) 0 else it.getLong("completed"))
                })
        }
    }
}

/** The sync code, bookmarks to provider locations and app passwords stay out
 * of preferences, backups, logs and the general browser state. */
internal class CloudStorage(context: Context, private val alias: String = "org.gargantua.browser.sync.v1") {
    private val config = AtomicFile(File(context.noBackupFilesDir, "$alias.bin"))
    private val approved = File(context.noBackupFilesDir, "$alias.homes")
    private fun secret(create: Boolean): SecretKey {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (store.getKey(alias, null) as? SecretKey)?.let { return it }
        if (!create) throw CloudIssue("端末の鍵を読み込めません。")
        val spec = KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256).build()
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").apply { init(spec) }.generateKey()
    }

    private fun read(file: AtomicFile): String {
        val bytes = file.readFully()
        check(bytes.size >= 28)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, secret(false), GCMParameterSpec(128, bytes, 0, 12))
        cipher.updateAAD(file.baseFile.name.toByteArray())
        return String(cipher.doFinal(bytes, 12, bytes.size - 12), Charsets.UTF_8)
    }

    private fun save(file: AtomicFile, text: String) {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, secret(true))
        cipher.updateAAD(file.baseFile.name.toByteArray())
        val body = cipher.doFinal(text.toByteArray())
        check(cipher.iv.size == 12)
        val output = file.startWrite()
        try {
            output.write(cipher.iv)
            output.write(body)
            file.finishWrite(output)
        } catch (e: Exception) {
            file.failWrite(output)
            throw e
        }
    }

    fun load(): CloudSettings = if (config.baseFile.exists()) CloudSettings.decode(read(config)) else CloudSettings()
    fun write(options: CloudSettings) = save(config, options.encode())
    private fun home(id: String): AtomicFile {
        require(java.util.UUID.fromString(id).toString() == id)
        return AtomicFile(File(approved, "$id.bin"))
    }
    fun install(id: String, value: JSONObject) = save(home(id), value.toString())
    fun remove(id: String) = home(id).delete()
    fun approved(id: String): JSONObject? = home(id).let { if (it.baseFile.exists()) JSONObject(read(it)) else null }
}
