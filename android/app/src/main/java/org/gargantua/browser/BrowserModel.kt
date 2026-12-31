package org.gargantua.browser

import android.app.Application
import android.content.Context
import android.net.Uri
import androidx.core.content.edit
import androidx.core.net.toUri
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import org.mozilla.geckoview.GeckoRuntime
import java.io.File
import java.lang.ref.WeakReference
import java.util.concurrent.Executors

/** Owns tabs across activity recreation. Only the active surface belongs to the Activity. */
class BrowserModel(application: Application) : AndroidViewModel(application) {
    private var attached = WeakReference<BrowserActivity>(null)
    internal val screen get() = attached.get()
    internal val bridge = CoreBridge(File(application.noBackupFilesDir, "Gargantua/Browser.sqlite3"))
    internal val cloud: CloudManager = CloudManager(application, bridge, viewModelScope) {
        submit {
            refresh(syncChanges = false)
            for (session in sessions.values) {
                val profile = state.profiles.firstOrNull { it.id == session.profile.id } ?: continue
                val scripts = profile.settings.optJSONObject("settings")?.optBoolean("javascript", true) ?: true
                session.session.settings.setAllowJavascript(scripts)
            }
            screen?.render()
            cloud.onStatus?.invoke()
        }
    }
    internal var approvedHome: JSONObject? = null
        private set
    private var homeOwner: String? = null
    internal val runtime by lazy { GeckoRuntime.getDefault(application) }
    private val selection = application.getSharedPreferences("browser.window", Context.MODE_PRIVATE)
    internal val files = LocalTabs(this, application, viewModelScope)
    private val agents = mutableMapOf<String, AgentWorkspace>()
    internal val agentTab get() = agents[active?.tab?.id]
    internal fun isAgentTab(tab: String) = tab in agents

    internal suspend fun openAgentTab() {
        require(!profile.privateMode) { "通常のプロフィールで開いてください。" }
        val existing = tabs.firstOrNull { it.id in agents }
        if (existing != null) {
            selectTab(existing.id)
            return
        }
        val tab = bridge.call("tab.open", fields("profileId" to profileId, "engineId" to ENGINE_ID,
            "requireAvailable" to true), uuid()) as JSONObject
        agents[tab.getString("id")] = AgentWorkspace(this, viewModelScope, profileId)
        refresh()
        present()
    }

    internal suspend fun leaveAgent(web: Boolean) {
        val page = active ?: return
        val agent = agents.remove(page.tab.id) ?: return
        agent.close()
        if (web) {
            page.session.setActive(true)
            page.renewSurface(true)
            screen?.render()
        }
    }
    internal var showsHidden: Boolean
        get() = selection.getBoolean("showHiddenFiles", false)
        set(value) {
            selection.edit { putBoolean("showHiddenFiles", value) }
            screen?.render()
        }
    private val mailbox = Mutex()
    private val staging = File(application.cacheDir, "gargantua-transfers")
    internal var transferringProfile: String? = null
        private set
    private var transferBody: java.io.InputStream? = null
    private val sessions = mutableMapOf<String, EngineSession>()
    internal lateinit var state: Snapshot
        private set
    internal var active: EngineSession? = null
        private set
    internal var ready = false
        private set
    internal var profileId = ""
        private set
    internal data class AddressChoice(val id: String, val origin: String, val profiles: Set<String>)
    internal var incoming: AddressChoice? = null
        private set
    private var receiver: String? = null
    private var choiceExpiry: Job? = null
    internal val profile get() = state.profiles.first { it.id == profileId }
    internal val tabs get() = state.tabs.filter { it.profile == profileId }
    internal val favorites get() = state.favorites[profileId].orEmpty()
    internal val bookmarks get() = state.bookmarks[profileId].orEmpty()
    internal val history get() = state.history[profileId].orEmpty().asReversed()

    internal fun submit(action: suspend BrowserModel.() -> Unit) {
        viewModelScope.launch {
            try {
                mailbox.withLock { action() }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (e: Exception) {
                if (e !is CoreFailure || e.kind != "StaleContext") {
                    screen?.notice(e.message ?: "操作を完了できませんでした。")
                }
            }
        }
    }

    internal fun attach(activity: BrowserActivity, external: String?) {
        attached = WeakReference(activity)
        submit {
            if (!ready) {
                bridge.start()
                bridge.command("runtime.recover")
                cloud.start()
                withContext(Dispatchers.IO) { staging.listFiles()?.forEach { it.delete() } }
                bridge.command("engine.register", "value" to fields(
                    "id" to ENGINE_ID, "displayName" to "GeckoView",
                    "version" to BuildConfig.GECKO_VERSION,
                    "capabilities" to JSONArray(listOf("surface.native", "storage.profile-persistent",
                        "storage.ephemeral", "downloads", "permissions.media-capture"))
                ))
                refresh()
                if (state.profiles.isEmpty()) addProfile("個人", false)
                val saved = selection.getString("active", null)
                val target = state.profiles.firstOrNull { it.id == saved } ?: state.profiles.first()
                activate(target.id)
                ready = true
            }
            screen?.render()
            if (external != null) receive(external)
        }
    }

    internal fun visibility(activity: BrowserActivity, visible: Boolean) {
        if (!visible && screen === activity) cloud.visibility(false)
        if (!visible) active?.let { activity.broker.invalidate(it) }
        submit {
            if (screen !== activity || !ready) return@submit
            cloud.visibility(visible)
            active?.renewSurface(visible && files.path == null && agentTab == null)
            if (visible) screen?.renderAgents() else agentTab?.stopWatching()
            if (visible && receiver != null) checkIncoming()
        }
    }

    internal fun detach(activity: BrowserActivity) {
        if (screen === activity) attached.clear()
    }

    internal suspend fun refresh(syncChanges: Boolean = true) {
        val value = bridge.command("state.snapshot", "limit" to 2000)
        state = withContext(Dispatchers.Default) { Snapshot.parse(value) }
        files.retain(state.tabs)
        for (id in agents.keys.toList()) if (state.tabs.none { it.id == id }) agents.remove(id)?.close()
        if (syncChanges) cloud.localChange()
    }

    private suspend fun addProfile(name: String, privateMode: Boolean): String {
        val value = bridge.call("profile.create", fields("name" to name.trim(), "engineId" to ENGINE_ID,
            "isEphemeral" to privateMode), uuid()) as JSONObject
        refresh()
        return value.getString("id")
    }

    internal suspend fun createProfile(name: String, privateMode: Boolean = false) {
        activate(addProfile(name, privateMode))
    }

    internal suspend fun activate(id: String) {
        val target = state.profiles.firstOrNull { it.id == id } ?: error("プロフィールがありません。")
        profileId = target.id
        if (!target.privateMode) selection.edit { putString("active", id) }
        if (state.selected[id] == null) newTab() else present()
    }

    internal suspend fun deleteProfile(id: String) {
        check(transferringProfile != id) { "ファイルの保存が終わってから削除してください。" }
        val next = state.profiles.firstOrNull { !it.privateMode && it.id != id }
            ?: error("通常プロフィールを 1 つ以上残してください。")
        if (profileId == id) {
            active?.let { screen?.broker?.invalidate(it) }
            screen?.detachPage()
            active = null
        }
        state.tabs.filter { it.profile == id }.forEach { sessions.remove(it.id)?.dispose() }
        runtime.storageController.clearDataForSessionContext(id)
        cloud.resetHome(id)
        bridge.call("profile.delete", fields("id" to id), uuid())
        if (receiver == id) {
            incoming = null
            receiver = null
            choiceExpiry?.cancel()
            screen?.showIncoming(null)
        }
        refresh()
        if (profileId == id) activate(next.id) else screen?.render()
    }

    internal suspend fun newTab(url: String? = null) {
        bridge.call("tab.open", fields("profileId" to profileId, "engineId" to ENGINE_ID,
            "url" to url, "requireAvailable" to true), uuid())
        refresh()
        present(transition = "link")
    }

    internal suspend fun selectTab(id: String) {
        require(tabs.any { it.id == id })
        bridge.command("tab.select", "tabId" to id)
        refresh()
        present()
    }

    /** Keep the logical tab and cookie jar. A form result may not be reconstructed by GET. */
    internal suspend fun releaseInactivePages() {
        if (!ready) return
        for (tab in state.tabs) {
            val page = sessions[tab.id] ?: continue
            if (page === active || page.loading || tab.profile == transferringProfile || files.location(tab.id) != null) continue
            if (tab.url != page.committed || (tab.url != null && !tab.replay)) continue
            sessions.remove(tab.id)
            page.release()
        }
    }

    internal suspend fun closeTab(id: String) {
        require(tabs.any { it.id == id })
        bridge.call("tab.close", fields("tabId" to id), uuid())
        if (active?.tab?.id == id) {
            active?.let { screen?.broker?.invalidate(it) }
            screen?.detachPage()
            active = null
        }
        sessions.remove(id)?.dispose()
        refresh()
        when {
            tabs.isNotEmpty() -> present()
            profile.privateMode -> deleteProfile(profileId)
            else -> newTab()
        }
    }

    internal suspend fun applyHome(id: String, home: JSONObject?) {
        if (state.profiles.none { it.id == id && !it.privateMode }) return
        if (home == null) cloud.resetHome(id) else cloud.install(home)
        if (profileId == id) {
            approvedHome = cloud.home(id)
            refresh(syncChanges = false)
            screen?.render()
        }
        screen?.notice(if (home == null) "標準のホームに戻しました。" else "ホームを適用しました。")
    }

    private suspend fun present(transition: String? = null) {
        if (homeOwner != profileId) {
            homeOwner = profileId
            approvedHome = if (profile.privateMode) null else runCatching { cloud.home(profileId) }.getOrNull()
        }
        val tab = tabs.first { it.id == state.selected[profileId] }
        check(tab.engine == ENGINE_ID) { "指定されたエンジンをこの端末で開けません。" }
        if (active?.tab?.id != tab.id) {
            agentTab?.stopWatching()
            screen?.detachPage()
            active?.let { previous ->
                screen?.broker?.invalidate(previous)
                previous.session.setActive(false)
                previous.renewSurface(false)
            }
            active = null
            val page = sessions[tab.id] ?: EngineSession.create(this, tab, profile).also { sessions[tab.id] = it }
            val local = files.location(tab.id) != null || tab.id in agents
            if (!page.fresh || local) page.renewSurface(!local)
            active = page
            page.session.setActive(!local)
            if (page.fresh) {
                page.fresh = false
                if (tab.url != null && tab.replay) page.navigate(tab.url, transition)
                else if (tab.url != null) screen?.notice("フォームを自動再送できません。アドレスを確認して開き直してください。")
            }
            files.load()
        } else screen?.render()
    }

    internal suspend fun submitAddress(input: String) {
        try {
            if (input.trim().startsWith("gargantua://agents", ignoreCase = true)) {
                require(input.trim().trimEnd('/').equals("gargantua://agents", ignoreCase = true)) { "エージェントの URL が正しくありません。" }
                openAgentTab()
                return
            }
            if (input.startsWith("gargantua://devices", ignoreCase = true)) {
                require(!profile.privateMode) { "通常のプロフィールで開いてください。" }
                if (input.trimEnd('/').equals("gargantua://devices", true)) screen?.deviceFolders()
                else files.open(DeviceFolder.parse(input, cloud.devices, files.path?.device))
                return
            }
            val result = bridge.command("address.resolve", "text" to input)
            val path = result.text("localPath")
            if (path != null) files.address(path) else openWeb(result.getString("url"))
        } catch (error: Exception) {
            // Do not leave the rejected input above an unrelated page.
            screen?.render()
            throw error
        }
    }

    internal suspend fun address(input: String) {
        openWeb(bridge.call("address.parse", fields("text" to input)) as String)
    }

    private suspend fun openWeb(url: String) {
        val decision = bridge.command("route.resolve", "url" to url, "currentProfileId" to profileId)
        val result = decision.optJSONObject("resolved") ?: error("同じ優先度の URL ルールが競合しています。")
        val target = result.getString("profileID")
        require(result.text("engineID") in listOf(null, ENGINE_ID)) { "指定されたエンジンを利用できません。" }
        if (target == profileId) {
            leaveAgent(web = true)
            files.leave()
            active?.navigate(url)
        } else openInProfile(target, url, "typed")
    }

    internal suspend fun receive(url: String) {
        require(webUrl(url)) { "外部からは HTTP または HTTPS のリンクだけを開けます。" }
        val owner = receiver ?: state.profiles.first { !it.privateMode }.id
        val reply = bridge.command("route.open", "url" to url, "receiverId" to owner)
        val tab = reply.optJSONObject("tab")
        if (tab != null) showOpened(tab, "external")
        else {
            receiver = owner
            checkIncoming()
        }
    }

    private suspend fun showOpened(tab: JSONObject, transition: String) {
        refresh()
        val target = tab.getString("profileID")
        require(state.selected[target] == tab.getString("id"))
        if (!state.profiles.first { it.id == target }.privateMode) selection.edit { putString("active", target) }
        profileId = target
        present(transition)
    }

    private suspend fun checkIncoming() {
        val owner = receiver ?: return
        val head = bridge.command("route.pending", "receiverId" to owner)
        val next = head.text("id")?.let { id ->
            val ids = head.getJSONArray("availableProfileIDs")
            AddressChoice(id, head.getString("origin"), List(ids.length()) { ids.getString(it) }.toSet())
        }
        if (incoming?.id != next?.id || next == null) {
            choiceExpiry?.cancel()
            incoming = next
            if (next == null) receiver = null
            else choiceExpiry = viewModelScope.launch {
                delay(120_000L)
                submit { checkIncoming() }
            }
        }
        screen?.showIncoming(next)
    }

    internal suspend fun resolveIncoming(id: String, target: String?) {
        val owner = receiver ?: return
        if (incoming?.id != id) return
        try {
            if (target == null) bridge.command("route.cancel", "receiverId" to owner, "id" to id)
            else {
                val result = bridge.command("route.choose", "receiverId" to owner, "id" to id,
                    "profileId" to target, "engineId" to ENGINE_ID)
                showOpened(result.getJSONObject("tab"), "external")
            }
        } finally { checkIncoming() }
    }

    internal suspend fun openInProfile(id: String, url: String, transition: String = "link") {
        require(webUrl(url))
        val tab = bridge.call("tab.open", fields("profileId" to id, "engineId" to ENGINE_ID,
            "url" to url, "requireAvailable" to true), uuid()) as JSONObject
        showOpened(tab, transition)
    }

    internal suspend fun toggleFavorite() {
        val current = active ?: return
        if (current.profile.privateMode || files.path != null) return
        val url = current.committed ?: return
        bridge.call("launcher.toggle", fields("profileId" to profileId, "url" to url, "title" to current.title), uuid())
        refresh()
        screen?.render()
    }

    internal suspend fun toggleBookmark() {
        val current = active ?: return
        if (current.profile.privateMode || files.path != null) return
        val url = current.committed ?: return
        bridge.call("bookmark.toggle", fields("profileId" to profileId, "url" to url, "title" to current.title), uuid())
        refresh()
        screen?.render()
    }

    internal suspend fun clearHistory() {
        bridge.command("history.clear", "profileId" to profileId)
        refresh()
        screen?.render()
    }

    internal suspend fun setRule(host: String) {
        val canonical = host.trim().lowercase()
        val address = "https://$canonical"
        require(!profile.privateMode && webUrl(address) && address.toUri().host == canonical) { "ホスト名を確認してください。" }
        val now = System.currentTimeMillis()
        val rule = fields("id" to uuid(), "profileID" to profileId, "engineID" to ENGINE_ID, "priority" to 0,
            "createdAt" to now, "updatedAt" to now, "isEnabled" to true, "wasExplicitlyApproved" to true,
            "pattern" to fields("host" to fields("_0" to canonical, "includeSubdomains" to false)))
        bridge.command("rule.save", "value" to rule, "enableRouting" to true)
        refresh()
        screen?.render()
    }

    internal suspend fun remove(collection: String, id: String) {
        require(collection in setOf("rule", "bookmark", "launcher"))
        bridge.command("$collection.delete", "id" to id)
        refresh()
        screen?.render()
    }

    internal suspend fun updateProfile(id: String, name: String? = null, javascript: Boolean? = null) {
        if (profileId != id) return
        val original = profile.settings
        val value = JSONObject(original.toString()).put("updatedAt", System.currentTimeMillis())
        if (name != null) value.put("name", name.trim())
        if (javascript != null) {
            val settings = value.optJSONObject("settings") ?: JSONObject()
            value.put("settings", settings.put("javascript", javascript))
        }
        bridge.command("profile.update", "value" to value, "original" to original)
        if (javascript != null) {
            sessions.values.filter { it.profile.id == id }.forEach { it.session.settings.setAllowJavascript(javascript) }
            screen?.notice("次の読み込みから設定が反映されます。")
        }
        refresh()
        screen?.render()
    }

    // Keep the stream in the ViewModel across rotations. A failed network transfer must
    // never partially overwrite a document owned by a separate storage provider.
    internal suspend fun transfer(record: JSONObject, page: EngineSession, input: java.io.InputStream,
                                  uri: Uri, resolver: android.content.ContentResolver) {
        val owner = page.profile.id
        try {
            check(current(page) && !page.profile.privateMode && transferringProfile == null)
            bridge.command("download.save", "value" to record)
        } catch (error: Exception) {
            input.close()
            throw error
        }
        transferringProfile = owner
        transferBody = input
        viewModelScope.launch {
            val result = runCatching {
                withContext(Dispatchers.IO) {
                    input.use { source ->
                        check(staging.isDirectory || staging.mkdirs())
                        val file = File.createTempFile("transfer-", ".part", staging)
                        try {
                            val size = file.outputStream().use { source.copyTo(it) }
                            currentCoroutineContext().ensureActive()
                            val output = resolver.openOutputStream(uri, "w") ?: error("保存先を開けません。")
                            output.use { sink -> file.inputStream().use { check(it.copyTo(sink) == size) } }
                            size
                        } finally {
                            file.delete()
                        }
                    }
                }
            }
            submit {
                transferringProfile = null
                transferBody = null
                record.put("updatedAt", System.currentTimeMillis())
                record.put("receivedBytes", result.getOrDefault(0L))
                record.put("state", if (result.isSuccess) "completed" else "failed")
                bridge.command("download.save", "value" to record)
                refresh()
                if (profileId == owner) {
                    screen?.notice(if (result.isSuccess) "ファイルを保存しました。" else "保存に失敗しました。")
                }
            }
        }
        refresh()
    }

    internal fun current(page: EngineSession) = sessions[page.tab.id] === page

    override fun onCleared() {
        files.clearTransfer()
        cloud.visibility(false)
        attached.clear()
        sessions.values.forEach { it.dispose() }
        sessions.clear()
        active = null
        val pending = transferBody
        transferBody = null
        val worker = Executors.newSingleThreadExecutor()
        worker.execute {
            try {
                runCatching { pending?.close() }
                kotlinx.coroutines.runBlocking { bridge.shutdown() }
            }
            finally { worker.shutdown() }
        }
    }
}

internal fun webUrl(text: String?): Boolean {
    if (text.isNullOrBlank() || text.toByteArray().size > 8192 || text.any { it.isISOControl() || it == '\\' }) return false
    val url = text.toUri()
    return url.scheme?.lowercase() in listOf("http", "https") && !url.host.isNullOrEmpty() && url.userInfo == null
}
