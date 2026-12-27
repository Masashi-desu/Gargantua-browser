package org.gargantua.browser

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.security.MessageDigest

internal const val CLOUD_LIMIT = 20 * 1024 * 1024
internal val syncName = Regex("gargantua-[a-f0-9]{32}-[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}\\.gcs")
internal fun InputStream.bounded(limit: Int = CLOUD_LIMIT): ByteArray {
    val output = ByteArrayOutputStream()
    val buffer = ByteArray(32768)
    while (true) {
        val n = read(buffer)
        if (n < 0) return output.toByteArray()
        if (output.size() + n > limit) throw CloudIssue("同期ファイルの上限を超えています。")
        output.write(buffer, 0, n)
    }
}

internal class CloudFile(val bytes: ByteArray, val tag: String? = null) {
    init { require(bytes.isNotEmpty() && bytes.size <= CLOUD_LIMIT) }
    val signature: CloudSignature get() = CloudSignature(bytes, tag)
}

internal class CloudSignature(bytes: ByteArray, tag: String? = null) {
    val digest: String = android.util.Base64.encodeToString(
        MessageDigest.getInstance("SHA-256").digest(bytes), android.util.Base64.NO_WRAP
    )
    val strongTag = tag?.takeIf { value ->
        value.length in 2..256 && value.startsWith('"') && value.endsWith('"') &&
            value.drop(1).dropLast(1).all { it.code in 33..126 && it != '"' }
    }
}

internal interface CloudTransport {
    fun list(): List<String>
    fun read(name: String): CloudFile
    fun readIfChanged(name: String, tag: String?): CloudFile? = read(name)
    fun write(name: String, data: ByteArray, replacing: CloudSignature?)
}

internal fun CloudSettings.params() = fields(
    "key" to checkNotNull(key), "sections" to JSONArray(sections.toList()), "deviceName" to name
)

internal class CloudReceipt(val signature: CloudSignature, val version: String)
internal typealias CloudReceipts = Map<String, Map<String, CloudReceipt>>

internal class CloudCycle(private val core: CoreBridge, private val open: (CloudTarget) -> CloudTransport) {
    private class Ready(val id: String, val transport: CloudTransport, val own: CloudReceipt?)
    class Result(val issues: Map<String, String>, val successful: Set<String>, val changed: Boolean,
                 val library: JSONObject, val receipts: CloudReceipts)

    suspend fun run(options: CloudSettings, previous: CloudReceipts = emptyMap()): Result = withContext(Dispatchers.IO) {
        require(options.enabled && options.targets.isNotEmpty())
        val identity = core.call("sync.identity", options.params()) as JSONObject
        val filename = identity.getString("fileName")
        val prefix = identity.getString("prefix")
        val ready = mutableListOf<Ready>()
        val issues = mutableMapOf<String, String>()
        val versions = mutableMapOf<String, String>()
        val receipts = mutableMapOf<String, MutableMap<String, CloudReceipt>>()
        val success = mutableSetOf<String>()
        var changed = false
        for (target in options.targets) {
            currentCoroutineContext().ensureActive()
            try {
                val provider = open(target)
                val available = provider.list().filter(syncName::matches)
                val names = available.filter { it.startsWith(prefix) }.toSortedSet()
                if (names.isEmpty() && available.isNotEmpty()) throw CloudIssue("別の端末の同期キーを入力してください。")
                if (names.size > 64 || (names.size == 64 && filename !in names)) {
                    throw CloudIssue("同期ファイルが多すぎます。専用フォルダを使用してください。")
                }
                val checked = mutableMapOf<String, CloudReceipt>()
                for (name in names) {
                    currentCoroutineContext().ensureActive()
                    val known = previous[target.id]?.get(name)
                    val tag = known?.signature?.strongTag
                    val file = provider.readIfChanged(name, tag)
                    if (file == null) {
                        check(known != null && tag != null)
                        checked[name] = known
                        continue
                    }
                    currentCoroutineContext().ensureActive()
                    val signature = file.signature
                    val fingerprint = name + signature.digest
                    if (known?.signature?.digest == signature.digest) versions[fingerprint] = known.version
                    if (fingerprint !in versions) {
                        val input = options.params().put("fileName", name).put("payload", String(file.bytes, Charsets.UTF_8))
                        val receipt = core.call("sync.import", input) as JSONObject
                        changed = changed || receipt.getBoolean("changed")
                        versions[fingerprint] = receipt.getString("version")
                    }
                    checked[name] = CloudReceipt(signature, versions.getValue(fingerprint))
                }
                receipts[target.id] = checked
                ready.add(Ready(target.id, provider, checked[filename]))
            } catch (e: Exception) {
                currentCoroutineContext().ensureActive()
                issues[target.id] = cloudError(e)
            }
        }
        if (ready.isNotEmpty()) {
            try {
                val output = core.call("sync.export", options.params()) as JSONObject
                check(output.getString("fileName") == filename)
                val payload = output.getString("payload").toByteArray()
                val version = output.getString("version")
                val uploaded by lazy { CloudReceipt(CloudSignature(payload), version) }
                for (target in ready) {
                    currentCoroutineContext().ensureActive()
                    try {
                        if (target.own?.version != version) {
                            target.transport.write(filename, payload, target.own?.signature)
                            receipts.getValue(target.id)[filename] = uploaded
                        }
                        success.add(target.id)
                    } catch (e: Exception) {
                        currentCoroutineContext().ensureActive()
                        issues[target.id] = cloudError(e)
                    }
                }
            } catch (e: Exception) {
                currentCoroutineContext().ensureActive()
                for (target in ready) issues[target.id] = cloudError(e)
            }
        }
        Result(issues, success, changed, core.call("sync.library", options.params()) as JSONObject, receipts)
    }
}
