package org.gargantua.browser

import androidx.core.net.toUri
import org.json.JSONArray
import org.json.JSONObject
import org.mozilla.geckoview.AllowOrDeny
import org.mozilla.geckoview.GeckoResult
import org.mozilla.geckoview.GeckoSession
import org.mozilla.geckoview.GeckoSessionSettings
import org.mozilla.geckoview.WebRequestError
import org.mozilla.geckoview.WebResponse
import org.mozilla.geckoview.GeckoSession.NavigationDelegate.LoadRequest
import org.mozilla.geckoview.GeckoSession.PermissionDelegate
import org.mozilla.geckoview.GeckoSession.PromptDelegate

/** All GeckoView-specific callbacks are translated here. A session never changes profile. */
internal class EngineSession private constructor(
    private val model: BrowserModel,
    val tab: Tab,
    val profile: Profile,
    private val binding: JSONObject
) : GeckoSession.NavigationDelegate, GeckoSession.ProgressDelegate, GeckoSession.ContentDelegate,
    PermissionDelegate, PromptDelegate {
    companion object {
        suspend fun create(model: BrowserModel, tab: Tab, profile: Profile): EngineSession {
            val token = model.bridge.command("session.bind", "tabId" to tab.id,
                "profileId" to profile.id, "engineId" to ENGINE_ID)
            return EngineSession(model, tab, profile, token)
        }
    }

    val session = GeckoSession(GeckoSessionSettings.Builder()
        .contextId(profile.id)
        .usePrivateMode(profile.privateMode)
        .allowJavascript(profile.settings.optJSONObject("settings")?.optBoolean("javascript", true) ?: true)
        .useTrackingProtection(true)
        .build())
    var fresh = true
    var title = tab.title
        private set
    var committed: String? = null
        private set
    var navigationId = uuid()
        private set
    var loading = false
        private set
    var canGoBack = false
        private set
    var canGoForward = false
        private set
    var fullScreen = false
        private set
    var failure: String? = null
        private set
    private var requested: String? = null
    private var provisional: String? = null
    private var requestedTransition: String? = null
    private var transition: String? = null
    private var documentCommitted = false
    private var trackingWebLoad = false
    val displayAddress get() = requested ?: provisional ?: committed ?: tab.url
    private var replay = false
    private var generation = binding.getLong("surfaceGeneration")
    private var sequence = 0L
    private var closed = false
    private val visible get() = !closed && model.active === this && model.files.path == null
    private val screen get() = model.screen?.takeIf { visible }

    init {
        session.navigationDelegate = this
        session.progressDelegate = this
        session.contentDelegate = this
        session.permissionDelegate = this
        session.promptDelegate = this
        session.open(model.runtime)
    }

    private fun context() = fields(
        "tabId" to tab.id, "profileId" to profile.id, "engineId" to tab.engine,
        "sessionId" to binding.getString("sessionId"), "generation" to binding.getLong("generation"),
        "surfaceGeneration" to generation
    )

    fun mediaParameters(origin: String, scopes: List<String>): JSONObject = context()
        .put("navigationId", navigationId).put("origin", origin).put("scopes", JSONArray(scopes))

    suspend fun renewSurface(attached: Boolean = true) {
        if (closed) return
        val method = if (attached) "surface.acquire" else "surface.detach"
        val response = model.bridge.call(method, context()) as JSONObject
        generation = response.getLong("surfaceGeneration")
    }

    fun navigate(url: String, transition: String? = "typed") {
        require(!closed && webUrl(url)) { "HTTP または HTTPS の URL を指定してください。" }
        if (!session.isOpen) session.open(model.runtime)
        requested = url
        requestedTransition = transition
        failure = null
        loading = true
        session.loadUri(url)
        screen?.render()
    }

    fun reload() {
        if (!session.isOpen) {
            val url = committed
            if (url != null && replay) navigate(url)
            else screen?.notice("アドレスを確認して開き直してください。")
        } else if (loading) {
            requested = null
            requestedTransition = null
            session.stop()
            if (!trackingWebLoad) {
                loading = false
                screen?.render()
            }
        } else session.reload()
    }

    suspend fun release() {
        dispose()
        model.bridge.call("session.close", context())
    }

    fun dispose() {
        screen?.broker?.invalidate(this)
        closed = true
        session.contentDelegate = null
        session.navigationDelegate = null
        session.permissionDelegate = null
        session.promptDelegate = null
        session.progressDelegate = null
        if (session.isOpen) session.close()
    }

    override fun onLoadRequest(session: GeckoSession, request: LoadRequest): GeckoResult<AllowOrDeny> {
        val valid = !closed && webUrl(request.uri)
        if (valid && request.target == GeckoSession.NavigationDelegate.TARGET_WINDOW_NEW) {
            if (request.hasUserGesture && visible) model.submit {
                if (active === this@EngineSession && files.path == null) newTab(request.uri)
            }
            return GeckoResult.fromValue(AllowOrDeny.DENY)
        }
        if (valid && visible && request.hasUserGesture && model.files.canGoForward) {
            model.submit { if (active === this@EngineSession && files.path == null) files.leave() }
        }
        return GeckoResult.fromValue(if (valid) AllowOrDeny.ALLOW else AllowOrDeny.DENY)
    }

    override fun onPageStart(session: GeckoSession, url: String) {
        // Gecko can finish its internal startup documents after loadUri().
        // Their stop callbacks carry no URL and must not consume a pending GET.
        trackingWebLoad = !closed && webUrl(url)
        if (!trackingWebLoad) return
        loading = true
        title = ""
        failure = null
        provisional = url
        replay = requested == url
        transition = if (replay) requestedTransition else "link"
        requested = null
        requestedTransition = null
        documentCommitted = false
        beginDocument()
        screen?.render()
    }

    private fun beginDocument() {
        screen?.broker?.invalidate(this)
        navigationId = uuid()
        val id = navigationId
        val seq = ++sequence
        model.submit {
            if (current(this@EngineSession)) bridge.call("session.begin",
                context().put("navigationId", id).put("eventSequence", seq))
        }
    }

    override fun onLocationChange(session: GeckoSession, url: String?,
                                  perms: List<PermissionDelegate.ContentPermission>, hasUserGesture: Boolean) {
        if (closed || !webUrl(url)) return
        if (!loading && committed != url) {
            // History API and fragment changes need a new document event ID,
            // otherwise the new address would overwrite the previous visit.
            transition = "historyNavigation"
            beginDocument()
        }
        provisional = null
        committed = url
        documentCommitted = true
        if (sequence > 0) publish(if (loading) "interactive" else "complete")
        screen?.render()
    }

    override fun onPageStop(session: GeckoSession, success: Boolean) {
        if (closed || !trackingWebLoad) return
        trackingWebLoad = false
        if (requested != null) return
        loading = false
        provisional = null
        if (success) publish("complete")
        screen?.render()
    }

    private fun publish(state: String) {
        val url = committed ?: return
        if (closed || sequence == 0L || !documentCommitted) return
        val id = navigationId
        val seq = ++sequence
        val pageTitle = title.ifBlank { url.toUri().host ?: url }
        val visit = transition
        val safety = if (replay) "safeGET" else "requiresUserConfirmation"
        model.submit {
            if (!current(this@EngineSession)) return@submit
            val event = context().put("navigationId", id).put("eventSequence", seq).put("url", url)
                .put("title", pageTitle).put("loadingState", state).put("replaySafety", safety)
            if (state == "complete" && visit != null) event.put("transition", visit)
            else event.put("historyPolicy", "suppress")
            bridge.call("session.event", event)
            if (state != "interactive") {
                refresh()
                screen?.render()
            }
        }
    }

    override fun onTitleChange(session: GeckoSession, title: String?) {
        val updated = title.orEmpty().take(4096)
        if (updated == this.title) return
        this.title = updated
        if (!loading && !closed && failure == null) publish("complete")
        screen?.render()
    }

    override fun onLoadError(session: GeckoSession, uri: String?, error: WebRequestError): GeckoResult<String>? {
        if (closed || (requested != null && uri != requested)) return null
        requested = null
        requestedTransition = null
        loading = false
        failure = "ページを読み込めませんでした（" + error.code + "）"
        screen?.render()
        return null
    }

    override fun onCanGoBack(session: GeckoSession, canGoBack: Boolean) {
        this.canGoBack = canGoBack
        screen?.render()
    }
    override fun onCanGoForward(session: GeckoSession, canGoForward: Boolean) {
        this.canGoForward = canGoForward
        screen?.render()
    }
    override fun onCrash(session: GeckoSession) {
        if (closed) return
        requested = null
        requestedTransition = null
        trackingWebLoad = false
        loading = false
        screen?.broker?.invalidate(this)
        failure = "ページの処理が終了しました。"
        publish("crashed")
        screen?.render()
    }
    override fun onKill(session: GeckoSession) = onCrash(session)
    override fun onCloseRequest(session: GeckoSession) {
        if (visible) model.submit { closeTab(tab.id) }
    }
    override fun onFullScreen(session: GeckoSession, fullScreen: Boolean) {
        this.fullScreen = fullScreen
        screen?.render()
    }
    override fun onExternalResponse(session: GeckoSession, response: WebResponse) {
        val broker = screen?.broker
        if (broker == null || !webUrl(response.uri)) response.body?.close()
        else broker.download(this, response)
    }
    override fun onFilePrompt(session: GeckoSession, prompt: PromptDelegate.FilePrompt): GeckoResult<PromptDelegate.PromptResponse>? =
        screen?.broker?.selectFile(this, prompt)

    override fun onAndroidPermissionsRequest(session: GeckoSession, permissions: Array<out String>?,
                                             callback: PermissionDelegate.Callback) {
        screen?.broker?.requestPermissions(this, permissions.orEmpty().toList(), callback) ?: callback.reject()
    }
    override fun onMediaPermissionRequest(session: GeckoSession, uri: String,
        video: Array<out PermissionDelegate.MediaSource>?, audio: Array<out PermissionDelegate.MediaSource>?,
        callback: PermissionDelegate.MediaCallback) {
        screen?.broker?.media(this, uri, video?.firstOrNull(), audio?.firstOrNull(), callback) ?: callback.reject()
    }
}
