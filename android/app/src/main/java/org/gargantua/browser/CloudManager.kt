package org.gargantua.browser

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.provider.DocumentsContract
import androidx.core.net.toUri
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import org.json.JSONObject

/** Foreground scheduling is independent of the browser's action mailbox.
 * Only CoreBridge serializes the short, local database calls. */
internal class CloudManager(
    context: Context, private val core: CoreBridge, private val scope: CoroutineScope,
    private val store: CloudStorage = CloudStorage(context),
    private val received: () -> Unit
) {
    val resolver = context.contentResolver
    private var foreground = false
    private var receipts: CloudReceipts = emptyMap()
    private var loaded = false
    private var worker: Job? = null
    private var timer: Job? = null
    private var pending: Job? = null
    private val changes = Mutex()
    var options = CloudSettings()
        private set
    var error: String? = null
        private set
    var failures: Map<String, String> = emptyMap()
        private set
    var registration: CloudRegistration? = null
        private set
    var devices = DeviceState()
        private set
    var deviceIssue: String? = null
        private set
    val deviceClient = DeviceClient(core, java.io.File(context.cacheDir, "DeviceFiles")) { if (options.enabled && devices.enabled) options.key else null }
    var library = JSONObject()
        private set
    val running get() = worker?.isActive == true
    var onStatus: (() -> Unit)? = null
    private val flags = Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION

    suspend fun start() {
        if (loaded) return
        try {
            options = withContext(Dispatchers.IO) {
                deviceClient.removeInterrupted()
                store.load()
            }
            loaded = true
            refreshRegistration()
            refreshDevices()
        } catch (_: Exception) { error = "同期設定を開けません。端末のロックと鍵を確認してください。" }
    }

    fun visibility(visible: Boolean) {
        foreground = visible
        if (!visible || !options.enabled) {
            receipts = emptyMap()
            worker?.cancel()
            timer?.cancel()
            pending?.cancel()
            return
        }
        if (timer?.isActive == true) return
        timer = scope.launch {
            while (isActive) {
                synchronize()
                delay(if (registration?.waiting == true) 5_000L else 90_000L)
            }
        }
    }

    fun localChange() {
        if (!foreground || !options.enabled) return
        pending?.cancel()
        pending = scope.launch {
            delay(6_000)
            synchronize()
        }
    }

    private suspend fun save(next: CloudSettings) {
        if (!loaded) throw CloudIssue("端末の同期設定を読み込めません。")
        try { withContext(Dispatchers.IO) { store.write(next) } }
        catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { throw CloudIssue("端末の鍵または同期設定を保存できません。") }
        options = next
    }

    private suspend fun change(block: suspend (CloudSettings) -> CloudSettings) {
        pending?.cancel()
        timer?.cancel()
        worker?.cancelAndJoin()
        try {
            changes.withLock {
                val next = block(options)
                save(next)
                refreshRegistration()
                if (!next.enabled) {
                    core.command("sync.files.reset")
                    devices = DeviceState()
                    deviceIssue = null
                } else refreshDevices()
                receipts = emptyMap()
                library = JSONObject()
                failures = emptyMap()
                error = null
            }
        } finally {
            visibility(foreground)
            onStatus?.invoke()
        }
    }

    private suspend fun refreshRegistration() {
        val key = options.key
        val status = key?.let { core.command("sync.pair.status", "key" to it).optJSONObject("client") }
        if (options.key != key) return
        registration = status?.let(::CloudRegistration)
        if (registration?.ended == true && options.enabled) {
            timer?.cancel()
            pending?.cancel()
            devices = DeviceState()
            receipts = emptyMap()
            library = JSONObject()
            deviceIssue = null
            core.command("sync.files.reset")
            save(options.copy(enabled = false))
        }
    }

    internal suspend fun refreshDevices() {
        val current = options
        if (!current.enabled || current.key == null) return
        try {
            val state = DeviceState.parse(core.command("sync.files.state", "key" to current.key))
            if (options.key == current.key && options.enabled) devices = state
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            if (options.key == current.key && options.enabled) {
                devices = DeviceState()
                deviceIssue = "ファイル共有の設定を開けません。PC でこの端末の登録を確認してください。"
            }
        }
    }

    suspend fun fileSharing(value: Boolean) = change {
        if (!it.enabled || it.key == null) throw CloudIssue("クラウド同期をオンにしてください。")
        core.call("sync.identity", it.params())
        devices = DeviceState.parse(core.call("sync.files.configure", it.params().put("enabled", value)) as JSONObject)
        deviceIssue = null
        it
    }

    suspend fun enable(value: Boolean) = change {
        if (value && it.targets.isEmpty()) throw CloudIssue("同期先を追加してください。")
        if (value && (it.key?.startsWith("M2-") != true || registration?.ended == true || registration?.status == CloudRegistration.Status.EXPIRED)) {
            throw CloudIssue("PC の QRコードを読み取って、この端末を登録してください。")
        }
        it.copy(enabled = value)
    }

    suspend fun name(value: String) = change {
        if (value.isBlank() || value.toByteArray().size > 160 || value.any { c -> c.isISOControl() })
            throw CloudIssue("短い端末名を入力してください。")
        it.copy(name = value.trim())
    }

    // Never create an identity, save a key or change file access while scanning.
    suspend fun validScannedKey(value: String): Boolean {
        if (options.enabled || value.length != 57 || !value.startsWith("G2-")) return false
        return try {
            core.command("sync.key.validate", "code" to value)
            true
        } catch (_: CoreFailure) { false }
    }

    suspend fun pair(key: String) = change {
        if (it.enabled) throw CloudIssue("先に同期をオフにしてください。")
        val secret = try {
            core.command("sync.key.join", "code" to key.trim(), "deviceName" to it.name).getString("key")
        } catch (_: CoreFailure) { throw CloudIssue("登録コードが無効です。PC で新しい QRコードを表示してください。") }
        it.copy(key = secret, targets = it.targets.map { d -> d.copy(completed = 0) })
    }

    suspend fun sections(values: Set<String>) = change {
        require(syncCategories.keys.containsAll(values))
        it.copy(sections = values.toSet())
    }

    suspend fun addTree(uri: Uri) {
        if (options.targets.any { it.location == uri.toString() }) return
        val folder = CloudTree(resolver, uri.toString())
        val label = withContext(Dispatchers.IO) {
            resolver.takePersistableUriPermission(uri, flags)
            try {
                folder.list()
                val id = DocumentsContract.getTreeDocumentId(uri)
                val parent = DocumentsContract.buildDocumentUriUsingTree(uri, id)
                resolver.query(parent, arrayOf(DocumentsContract.Document.COLUMN_DISPLAY_NAME), null, null, null)?.use {
                    if (it.moveToFirst()) it.getString(0) else null
                } ?: "同期フォルダ"
            } catch (e: Exception) {
                runCatching { resolver.releasePersistableUriPermission(uri, flags) }
                throw CloudIssue(cloudError(e))
            }
        }
        try { change { it.copy(targets = it.targets + CloudTarget(label = label, location = uri.toString())) } }
        catch (e: Exception) {
            runCatching { resolver.releasePersistableUriPermission(uri, flags) }
            throw e
        }
    }

    suspend fun addDAV(url: String, user: String, password: String) = change { state ->
        val root = CloudDAV.directory(url)
        if (user.isBlank() || ':' in user || password.isEmpty()) throw CloudIssue("ユーザー名とアプリパスワードを入力してください。")
        if (state.targets.any { it.location == root.toString() && it.user == user })
            throw CloudIssue("この同期先は登録されています。")
        state.copy(targets = state.targets + CloudTarget(label = root.host + root.encodedPath,
            location = root.toString(), user = user, password = password))
    }

    suspend fun remove(target: CloudTarget) {
        change { state ->
            val remaining = state.targets.filterNot { it.id == target.id }
            state.copy(enabled = remaining.isNotEmpty() && state.enabled, targets = remaining)
        }
        if (target.user == null) runCatching { resolver.releasePersistableUriPermission(target.location.toUri(), flags) }
    }

    fun synchronize() {
        if (running || !loaded || !foreground || !options.enabled || options.key?.startsWith("M2-") != true) return
        worker = scope.launch {
            try {
                val current = options
                val cycle = CloudCycle(core) { target ->
                    if (target.user == null) CloudTree(resolver, target.location) else CloudDAV(target)
                }
                val result = try {
                    cycle.run(current, receipts).also { currentCoroutineContext().ensureActive() }
                } catch (e: Exception) {
                    // A previous import may have committed before cancellation.
                    received()
                    throw e
                }
                if (current != options) return@launch
                changes.withLock { if (current == options) refreshRegistration() }
                if (current != options) return@launch
                deviceIssue = result.deviceIssue
                refreshDevices()
                receipts = result.receipts
                library = result.library
                failures = result.issues
                error = null
                if (result.changed) received()
                if (result.successful.isNotEmpty()) changes.withLock {
                    if (current == options) save(current.copy(targets = current.targets.map {
                        if (it.id in result.successful) it.copy(completed = System.currentTimeMillis()) else it
                    }))
                }
            } catch (e: CancellationException) { throw e }
            catch (e: Exception) { error = cloudError(e) }
        }.also { job ->
            job.invokeOnCompletion { scope.launch { if (worker === job) onStatus?.invoke() } }
        }
        onStatus?.invoke()
    }

    suspend fun install(home: JSONObject) {
        if (!options.enabled || "home" !in options.sections) throw CloudIssue("カスタムホームの同期を有効にしてください。")
        val id = home.getString("profileId")
        val version = home.getString("version")
        val current = options
        val data = core.call("sync.home", current.params().put("profileId", id)
            .put("version", version)) as JSONObject
        if (!options.enabled || "home" !in options.sections || current.key != options.key) {
            throw CloudIssue("同期設定が変更されました。もう一度確認してください。")
        }
        withContext(Dispatchers.IO) { store.install(id, data) }
        core.call("sync.home.stage", current.params().put("profileId", id)
            .put("value", data).put("installedVersion", version))
    }

    suspend fun resetHome(id: String) = withContext(Dispatchers.IO) { store.remove(id) }
    suspend fun home(id: String) = withContext(Dispatchers.IO) { store.approved(id) }
}
