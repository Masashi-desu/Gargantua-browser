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
internal val syncName = Regex("gargantua-[a-f0-9]{32}-[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}\\.(?:gcs|gfd)")
internal fun cloudLimit(name: String) = if (name.endsWith(".gfd")) 16 * 1024 else CLOUD_LIMIT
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

internal class CloudRegistration(client: JSONObject) {
    val code = client.getString("code").uppercase().chunked(4).joinToString(" ")
    enum class Status { PENDING, APPROVED, REJECTED, REVOKED, EXPIRED }
    val status = Status.valueOf(client.getString("status").uppercase())
    val ended get() = status == Status.REVOKED || status == Status.REJECTED
    val waiting get() = status == Status.PENDING
}

internal class CloudCycle(private val core: CoreBridge, private val open: (CloudTarget) -> CloudTransport) {
    private class Ready(val id: String, val transport: CloudTransport, val own: CloudReceipt?, val cards: Set<String>)
    class Result(val issues: Map<String, String>, val successful: Set<String>, val changed: Boolean,
                 val library: JSONObject, val receipts: CloudReceipts, val deviceIssue: String?)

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
        val client = core.command("sync.pair.status", "key" to options.key).getJSONObject("client")
        val providers = mutableMapOf<String, Pair<CloudTransport, List<String>>>()
        // Read every provider's decision before importing any browsing data.
        // A stale approval must not override a revocation on another provider.
        for (target in options.targets) {
            currentCoroutineContext().ensureActive()
            try {
                val provider = open(target)
                val all = provider.list().filter(syncName::matches)
                val state = registration(options, client, provider, all)
                if (state.ended) { providers.clear(); break }
                if (state.status != CloudRegistration.Status.APPROVED) continue
                providers[target.id] = provider to all
            } catch (e: Exception) {
                currentCoroutineContext().ensureActive()
                issues[target.id] = cloudError(e)
            }
        }
        for (target in options.targets) {
            currentCoroutineContext().ensureActive()
            val (provider, all) = providers[target.id] ?: continue
            try {
                val available = all.filter { it.endsWith(".gcs") }
                val cards = all.filter { it.endsWith(".gfd") && it.startsWith(prefix) }.toSet()
                val names = available.filter { it.startsWith(prefix) }.toSortedSet()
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
                ready.add(Ready(target.id, provider, checked[filename], cards))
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
        var deviceIssue: String? = null
        if (identity.optBoolean("fileExchange")) {
            for (target in ready.filter { it.id in success }) {
                try { exchange(target, options, filename.removeSuffix(".gcs") + ".gfd") }
                catch (e: Exception) {
                    currentCoroutineContext().ensureActive()
                    deviceIssue = cloudError(e)
                }
            }
        }
        Result(issues, success, changed, core.call("sync.library", options.params()) as JSONObject, receipts, deviceIssue)
    }

    private suspend fun registration(options: CloudSettings, client: JSONObject, provider: CloudTransport,
                                     names: List<String>): CloudRegistration {
        val state = CloudRegistration(client)
        if (state.ended) return state
        val request = client.getJSONObject("request")
        val name = request.getString("fileName")
        require(syncName.matches(name) && name.endsWith(".gfd"))
        val body = request.getString("payload")
        if (name in names) {
            val file = provider.read(name)
            require(file.bytes.size <= cloudLimit(name))
            val response = String(file.bytes, Charsets.UTF_8)
            if (body != response) {
                val result = core.command("sync.pair.check", "key" to options.key, "fileName" to name, "payload" to response)
                return CloudRegistration(result.getJSONObject("client"))
            }
        } else if (state.waiting) {
            currentCoroutineContext().ensureActive()
            provider.write(name, body.toByteArray(), null)
        }
        return state
    }

    private suspend fun exchange(target: Ready, options: CloudSettings, own: String) {
        require(target.cards.size < 64 || (target.cards.size == 64 && own in target.cards))
        val cards = JSONArray()
        var previous: CloudSignature? = null
        for (name in target.cards) {
            currentCoroutineContext().ensureActive()
            val file = target.transport.read(name)
            require(file.bytes.size <= cloudLimit(name))
            cards.put(fields("fileName" to name, "payload" to String(file.bytes, Charsets.UTF_8)))
            if (name == own) previous = file.signature
        }
        val result = core.call("sync.files.exchange", options.params().put("files", cards)) as JSONObject
        require(result.getString("fileName") == own)
        currentCoroutineContext().ensureActive()
        result.text("payload")?.let { target.transport.write(own, it.toByteArray(), previous) }
    }
}
