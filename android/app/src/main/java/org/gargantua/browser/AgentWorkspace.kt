package org.gargantua.browser

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONObject

internal enum class AgentProvider(val key: String, val title: String) {
    CODEX("codex", "Codex"),
    GROK("grok", "Grok Build"),
    OPENCODE("opencode", "OpenCode");

    val openCode get() = this == OPENCODE
}

internal data class AgentSession(val id: String, val title: String, var running: Boolean)
internal data class AgentProject(val id: String, val name: String, val path: String, val sessions: MutableList<AgentSession>)
internal data class AgentMessage(val role: String, val text: String)
internal data class AgentConfirmation(val id: String, val description: String)

internal class AgentFailure(val code: String, provider: AgentProvider) : Exception(when (code) {
    "denied", "Denied" -> "PC で「自分の端末として登録」を選んでください。一時共有ではエージェントを使えません。"
    "notInstalled" -> "PC の「エージェントハーネス」設定で ${provider.title} をインストールしてください。"
    "disabled" -> "PC の「エージェントハーネス」設定で ${provider.title} をオンにしてください。"
    "signIn" -> if (provider.openCode) "PC の「エージェントハーネス」設定で ${provider.title} の接続先を確認してください。"
        else "PC の「エージェントハーネス」設定で ${provider.title} にログインしてください。"
    "unconfirmed", "PeerUnconfirmed" -> "操作結果を確認できません。再送する前に履歴を更新してください。"
    "busy", "Busy" -> "処理中です。少し待ってからもう一度お試しください。"
    "invalidModel" -> "PC のモデル設定を確認し、一覧を更新して選び直してください。"
    "invalidProject" -> "PC でプロジェクトのフォルダを確認してください。"
    "unsupported" -> "PC の「エージェントハーネス」設定で ${provider.title} を更新してください。"
    "stale" -> "セッションが変更されました。一覧を更新してください。"
    else -> "PC の Gargantua と ${provider.title} を確認し、同じ LAN または VPN に接続して同期してください。"
})

/** One tab stores only in-memory presentation state. Rust owns the paired
 * transport and the desktop adapter owns the provider process. */
internal class AgentWorkspace(
    private val model: BrowserModel,
    private val scope: CoroutineScope,
    private val profile: String
) {
    var provider = AgentProvider.CODEX
        private set
    private val savedDrafts = mutableMapOf<AgentProvider, Map<String, String>>()
    val computers get() = if (model.cloud.options.enabled && model.cloud.devices.enabled)
        model.cloud.devices.peers else emptyList()
    var peer: String? = null
        private set
    val catalog = mutableListOf<AgentProject>()
    var hidden = emptySet<String>()
        private set
    var shared = true
        private set
    var managing = false
    var filter = ""
    val collapsed = mutableSetOf<String>()
    var project: AgentProject? = null
        private set
    var session: AgentSession? = null
        private set
    var messages = emptyList<AgentMessage>()
        private set
    var before: String? = null
        private set
    var cursor: String? = null
        private set
    var turn: String? = null
        private set
    var observing = false
        private set
    var approval: AgentConfirmation? = null
        private set
    var problem: String? = null
        private set
    var detail = false
    var models: Map<String, AgentModel> = emptyMap()
        private set
    private var defaultModel: String? = null
    private var currentModel: String? = null
    var selectedModel: String? = null
        private set
    val activeModel get() = selectedModel ?: if (session == null) defaultModel else currentModel
    val requestedModel get() = if (provider.openCode) activeModel else selectedModel
    val activeChoice get() = activeModel?.let {
        models[it] ?: if (provider.openCode) AgentModel.hiddenRoute(it) else AgentModel(it, it)
    }
    val modelName get() = activeChoice?.name ?: if (provider.openCode) "モデルを選択" else provider.title

    fun chooseModel(id: String?) {
        if (!current || busy || turn != null || (id != null && id !in models)) return
        selectedModel = id
        update()
    }

    var draft = ""
    private val drafts = mutableMapOf<String, String>()
    private var older = emptyList<AgentMessage>()
    private var work: Job? = null
    private var following: Job? = null
    var busy = false
        private set
    var loaded = false
        private set
    private val current get() = model.agentTab === this && model.profileId == profile && !model.profile.privateMode
    val canSend get() = (!provider.openCode || activeModel != null) && !busy && problem == null && project != null && turn == null &&
        draft.isNotBlank() && draft.length <= 65_536 && draft.toByteArray().size <= 65_536

    private fun reset() {
        catalog.clear()
        models = emptyMap()
        selectedModel = null
        defaultModel = null
        currentModel = null
        drafts.clear()
        collapsed.clear()
        project = null
        session = null
        messages = emptyList()
        older = emptyList()
        filter = ""
        draft = ""
        turn = null
        observing = false
        before = null
        cursor = null
        approval = null
        detail = false
        hidden = emptySet()
        managing = false
        shared = true
        loaded = false
    }

    fun stopWatching() {
        following?.cancel()
        following = null
    }

    fun selectProvider(value: AgentProvider) {
        if (value == provider || busy) return
        stopWatching()
        choose(null, null)
        savedDrafts[provider] = drafts.toMap()
        provider = value
        reset()
        drafts.putAll(savedDrafts.remove(value).orEmpty())
        problem = null
        if (peer != null) load() else update()
    }

    fun close() {
        savedDrafts.clear()
        stopWatching()
        work?.cancel()
        work = null
        busy = false
        reset()
    }

    fun selectPeer(id: String?) {
        if (id == peer) return
        close()
        peer = id
        problem = null
    }

    private fun update() {
        if (current) model.screen?.renderAgents()
    }

    private suspend fun request(kind: String, vararg args: Pair<String, Any?>): JSONObject {
        val host = peer ?: throw AgentFailure("offline", provider)
        val secret = model.cloud.options.key?.takeIf { computers.any { it.id == host } } ?: throw AgentFailure("offline", provider)
        val action = fields("kind" to kind, *args)
        val request = fields("provider" to provider.key, "action" to action)
        val ticket = model.bridge.command("harness.start", "profileId" to profile, "peer" to host,
            "key" to secret, "request" to request).getString("ticket")
        try {
            while (true) {
                delay(45)
                val page = model.bridge.command("harness.poll", "profileId" to profile, "ticket" to ticket)
                    .optJSONObject("result") ?: continue
                currentCoroutineContext().ensureActive()
                if (peer != host || model.cloud.options.key != secret || computers.none { it.id == host }) {
                    throw AgentFailure("denied", provider)
                }
                page.text("error")?.let { throw AgentFailure(it, provider) }
                return page
            }
        } catch (e: Exception) {
            withContext(NonCancellable) {
                runCatching { model.bridge.command("harness.cancel", "profileId" to profile, "ticket" to ticket) }
            }
            throw e
        }
    }

    private fun fail(error: Exception) {
        val failure = when (error) {
            is CoreFailure -> AgentFailure(error.kind, provider)
            is AgentFailure -> error
            else -> AgentFailure("unavailable", provider)
        }
        if (failure.code in listOf("Denied", "denied", "PeerOffline", "offline", "notInstalled", "disabled", "signIn")) reset()
        problem = failure.message
    }

    private fun perform(action: suspend () -> Unit) {
        if (!current || busy) return
        busy = true
        problem = null
        stopWatching()
        update()
        work = scope.launch {
            try {
                action()
            } catch (cancelled: CancellationException) {
                return@launch
            } catch (e: Exception) {
                fail(e)
            }
            busy = false
            update()
        }
    }

    fun watch() {
        if (busy || following?.isActive == true || turn == null || problem != null || !current) return
        following = scope.launch {
            while (current && turn != null) {
                delay(550)
                try {
                    val page = request("read", "session" to session?.id)
                    if (!applyChat(page, keepHistory = true)) continue
                } catch (cancelled: CancellationException) {
                    return@launch
                } catch (e: Exception) {
                    fail(e)
                    update()
                    break
                }
                update()
            }
        }
    }

    private suspend fun preferences(common: Boolean? = null, item: String? = null) {
        val result = model.bridge.command("harness.visibility", "profileId" to profile, "peer" to peer, "provider" to provider.key,
            "shared" to common, "item" to item, "hidden" to item?.let { it !in hidden })
        currentCoroutineContext().ensureActive()
        shared = result.getBoolean("shared")
        val keys = result.getJSONArray("hidden")
        hidden = (0 until keys.length()).map { keys.getString(it) }.toSet()
        if (project?.id in hidden || session?.let { "s-" + it.id in hidden } == true) choose(null, null)
    }

    fun visibility(common: Boolean? = null, item: String? = null) = perform { preferences(common, item) }

    fun replaceModels(page: JSONObject) {
        models = page.optJSONArray("models")?.objects().orEmpty()
            .associate { it.getString("id") to AgentModel.decode(it) }
        defaultModel = page.text("defaultModel")?.takeIf { it in models }
        if (selectedModel !in models) selectedModel = null
    }

    fun load(more: Boolean = false) = perform {
        preferences()
        val page = request("list", "cursor" to cursor.takeIf { more })
        if (!more) {
            catalog.clear()
            replaceModels(page)
        }
        cursor = page.text("cursor")
        for (record in page.getJSONArray("projects").objects()) {
            val id = record.getString("id")
            val group = catalog.firstOrNull { it.id == id } ?: AgentProject(id, record.getString("name"),
                record.getString("location"), mutableListOf()).also { catalog.add(it) }
            for (row in record.getJSONArray("sessions").objects()) {
                val sid = row.getString("id")
                if (group.sessions.none { it.id == sid }) {
                    group.sessions += AgentSession(sid, row.getString("title"), row.getBoolean("running"))
                }
            }
        }
        loaded = true
        if (!more && project != null) {
            val prior = project
            val selected = catalog.firstOrNull { it.id == prior?.id }
                ?: prior?.takeIf { cursor != null }?.copy(sessions = mutableListOf())?.also { catalog += it }
            val existing = selected?.sessions?.firstOrNull { it.id == session?.id }
                ?: session?.takeIf { cursor != null }?.also { selected?.sessions?.add(it) }
            if (selected == null || (session != null && existing == null)) choose(null, null)
            else {
                project = selected
                session = existing
                if (existing != null) applyChat(request("read", "session" to existing.id))
            }
        }
    }

    private fun choose(group: AgentProject?, chat: AgentSession?) {
        (session?.id ?: project?.id)?.let { key ->
            if (draft.isEmpty()) drafts.remove(key) else drafts[key] = draft
        }
        project = group
        selectedModel = null
        currentModel = null
        session = chat
        draft = drafts.remove(chat?.id ?: group?.id).orEmpty()
        messages = emptyList()
        older = emptyList()
        before = null
        turn = null
        observing = false
        approval = null
        detail = group != null
    }

    fun open(group: AgentProject, chat: AgentSession? = null) {
        if (group.id in hidden || chat?.let { "s-" + it.id in hidden } == true) return
        perform {
            choose(group, chat)
            update()
            if (chat != null) applyChat(request("read", "session" to chat.id))
        }
    }

    private fun rows(page: JSONObject) = page.getJSONArray("messages").objects().map {
        AgentMessage(it.getString("role"), it.getString("text"))
    }

    private fun applyChat(page: JSONObject, keepHistory: Boolean = false): Boolean {
        if (!keepHistory) older = emptyList()
        val pageBefore = if (older.isEmpty()) page.text("before") else before
        val pageMessages = older + rows(page)
        val pageTurn = page.text("turn")
        val readOnly = page.optBoolean("observing")
        val confirmation = page.optJSONObject("approval")?.let { AgentConfirmation(it.getString("id"), it.getString("description")) }
        val modelId = page.text("model")
        val changed = currentModel != modelId || turn != pageTurn || observing != readOnly || before != pageBefore ||
            approval != confirmation || messages != pageMessages
        currentModel = modelId
        before = pageBefore
        messages = pageMessages
        turn = pageTurn
        observing = readOnly
        session?.running = turn != null
        approval = confirmation
        return changed
    }

    fun earlier() = perform {
        val page = request("read", "session" to session?.id, "before" to before)
        val added = rows(page)
        older = added + older
        messages = added + messages
        before = page.text("before")
    }

    fun send() {
        val group = project ?: return
        if (!canSend) return
        val text = draft
        val requested = requestedModel
        perform {
            val page = request("send", "project" to group.id, "session" to session?.id, "text" to text, "model" to requested)
            selectedModel = null
            if (draft == text) draft = ""
            if (session == null) {
                session = AgentSession(page.getString("session"), text.lineSequence().first().take(80), true)
                    .also { group.sessions.add(0, it) }
            }
            applyChat(page)
        }
    }

    fun interrupt() {
        val active = turn ?: return
        if (observing) return
        perform { applyChat(request("interrupt", "session" to session?.id, "turn" to active), keepHistory = true) }
    }

    fun decide(id: String, accept: Boolean) {
        if (approval?.id != id) return
        perform {
            applyChat(request("decide", "session" to session?.id, "approval" to id, "accept" to accept), keepHistory = true)
        }
    }
}
