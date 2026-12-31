package org.gargantua.browser

import android.content.ComponentCallbacks2
import android.content.Intent
import android.content.res.ColorStateList
import android.content.res.Configuration
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.os.Bundle
import android.text.InputType
import android.text.TextUtils
import android.view.Gravity
import android.view.KeyEvent
import android.view.View
import android.view.ViewGroup.LayoutParams.MATCH_PARENT
import android.view.ViewGroup.LayoutParams.WRAP_CONTENT
import android.view.WindowManager
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputMethodManager
import android.widget.EditText
import android.widget.FrameLayout
import android.widget.ImageButton
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.LinearLayout.LayoutParams
import android.widget.ProgressBar
import android.widget.ScrollView
import android.widget.TextView
import android.widget.Toast
import androidx.activity.ComponentActivity
import androidx.activity.addCallback
import androidx.activity.result.contract.ActivityResultContracts
import androidx.activity.viewModels
import androidx.core.view.ViewCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.isVisible
import org.mozilla.geckoview.GeckoView
import kotlin.math.roundToInt

class BrowserActivity : ComponentActivity() {
    internal val model: BrowserModel by viewModels()
    internal lateinit var broker: PlatformBroker
        private set
    internal val cloudPanel by lazy { CloudPanel(this, model) }
    private val syncCamera = registerForActivityResult(ActivityResultContracts.RequestPermission()) {
        cloudPanel.cameraPermission(it)
    }
    internal fun requestSyncCamera() = syncCamera.launch(android.Manifest.permission.CAMERA)
    private val cloudFolder = registerForActivityResult(ActivityResultContracts.OpenDocumentTree()) { uri ->
        if (uri != null) model.submit { cloud.addTree(uri); screen?.cloudPanel?.show() }
    }
    internal fun chooseCloudFolder() { cloudFolder.launch(null) }
    private var pendingConnect: (() -> Unit)? = null
    private val networkPermission = registerForActivityResult(ActivityResultContracts.RequestPermission()) { allowed ->
        val next = pendingConnect
        pendingConnect = null
        if (allowed && model.ready && !model.profile.privateMode) next?.invoke()
        else if (!allowed) notice("PC に接続するにはローカルネットワークへのアクセスを許可してください。")
    }

    internal fun withNetworkPermission(action: () -> Unit) {
        if (!model.ready || model.profile.privateMode) return
        if (android.os.Build.VERSION.SDK_INT >= 37 &&
            checkSelfPermission(android.Manifest.permission.ACCESS_LOCAL_NETWORK) != android.content.pm.PackageManager.PERMISSION_GRANTED) {
            pendingConnect = action
            networkPermission.launch(android.Manifest.permission.ACCESS_LOCAL_NETWORK)
        } else action()
    }

    internal fun deviceFolders() = panels.devices()
    private lateinit var agents: AgentTabView
    internal fun renderAgents() {
        if (::agents.isInitialized && model.ready && !isFinishing && !isDestroyed) agents.render(model.agentTab)
    }

    internal val deviceCommands = DeviceCommands(this)
    internal fun updateFileProgress() {
        if (::local.isInitialized) local.updateProgress()
    }

    private var choosingFor: String? = null
    private val localFolder = registerForActivityResult(ActivityResultContracts.OpenDocumentTree()) { uri ->
        val target = choosingFor
        choosingFor = null
        if (uri != null && target != null) model.submit {
            if (active?.tab?.id == target) files.choose(uri)
        }
    }
    internal fun chooseLocalFolder() {
        choosingFor = model.active?.tab?.id
        localFolder.launch(null)
    }
    private var localHome: android.webkit.WebView? = null
    private val panels by lazy { BrowserPanels(this, model) }
    private val wide get() = resources.configuration.screenWidthDp >= 720
    private val ink get() = getColor(R.color.text)
    private val muted get() = getColor(R.color.muted)
    private val surface get() = getColor(R.color.surface)
    private val accent get() = getColor(if (model.ready && model.profile.privateMode)
        R.color.private_accent else R.color.accent)
    private fun dp(n: Int) = (n * resources.displayMetrics.density).roundToInt()
    private fun column() = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
    private fun row() = LinearLayout(this).apply { gravity = Gravity.CENTER_VERTICAL }
    private fun card(radius: Int = 18, tint: Int = surface) = GradientDrawable().apply {
        cornerRadius = dp(radius).toFloat()
        setColor(tint)
    }
    private fun label(value: String, size: Float = 15f, tint: Int = ink, bold: Boolean = false) =
        TextView(this).apply {
            text = value
            textSize = size
            setTextColor(tint)
            if (bold) setTypeface(typeface, Typeface.BOLD)
            gravity = Gravity.CENTER_VERTICAL
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
        }
    private fun tool(name: String, icon: Int, action: () -> Unit) = ImageButton(this).apply {
        contentDescription = name
        setImageResource(icon)
        imageTintList = ColorStateList.valueOf(ink)
        setBackgroundResource(android.R.drawable.list_selector_background)
        setOnClickListener { if (model.ready) action() }
        layoutParams = LayoutParams(dp(48), dp(48))
    }
    private fun padded(view: View, x: Int, y: Int) = view.setPadding(dp(x), dp(y), dp(x), dp(y))
    private lateinit var bar: LinearLayout
    private var tools: LinearLayout? = null
    private lateinit var side: LinearLayout
    private lateinit var home: LinearLayout
    private lateinit var welcome: ScrollView
    private lateinit var page: GeckoView
    private lateinit var local: LocalFileView
    private lateinit var error: TextView
    private lateinit var progress: ProgressBar
    private lateinit var address: EditText
    private lateinit var bookmark: ImageButton
    private lateinit var settings: ImageButton
    private lateinit var reload: ImageButton
    private lateinit var profile: ImageButton
    private lateinit var back: ImageButton
    private lateinit var up: ImageButton
    private lateinit var forward: ImageButton
    private lateinit var tabs: TextView
    private var lastProfile: String? = null
    private var lastTab: String? = null
    private var lastPath: LocalPath? = null
    private var lastSnapshot: Snapshot? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        choosingFor = savedInstanceState?.getString("choosingFor")
        broker = PlatformBroker(this, model)
        addOnTrimMemoryListener { level ->
            if (level >= ComponentCallbacks2.TRIM_MEMORY_BACKGROUND) {
                model.submit { releaseInactivePages() }
            }
        }
        val root = row().apply {
            setBackgroundColor(getColor(R.color.page))
            isFocusableInTouchMode = true
        }
        ViewCompat.setOnApplyWindowInsetsListener(root) { view, insets ->
            val area = insets.getInsets(WindowInsetsCompat.Type.systemBars() or
                WindowInsetsCompat.Type.displayCutout() or WindowInsetsCompat.Type.ime())
            view.setPadding(area.left, area.top, area.right, area.bottom)
            insets
        }
        side = column().also { padded(it, 12, 12) }
        if (wide) root.addView(ScrollView(this).apply { addView(side) }, LayoutParams(dp(244), MATCH_PARENT))
        val body = column()
        root.addView(body, LayoutParams(0, MATCH_PARENT, 1f))
        bar = row().also { padded(it, 4, 5) }
        profile = tool("プロフィール", R.drawable.ic_profile) { profiles() }
        up = tool("上のフォルダ", R.drawable.ic_up) { model.submit { files.path?.parent?.let { files.open(it) } } }
        up.isVisible = false
        back = tool("戻る", R.drawable.ic_back) { model.submit { files.back() } }
        forward = tool("進む", R.drawable.ic_forward) { model.submit { files.forward() } }
        if (wide) {
            bar.addView(up)
            bar.addView(back)
            bar.addView(forward)
        } else bar.addView(profile)
        val field = row().apply { background = card(24) }
        address = EditText(this).apply {
            background = null
            hint = "検索、URL またはパスを入力"
            contentDescription = "アドレス"
            setSingleLine(true)
            setSelectAllOnFocus(true)
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_URI
            imeOptions = EditorInfo.IME_ACTION_GO or EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING
            importantForAutofill = View.IMPORTANT_FOR_AUTOFILL_NO
            isSaveEnabled = false
            setTextColor(ink)
            setHintTextColor(muted)
            textSize = 16f
            padded(this, 15, 0)
            setOnFocusChangeListener { _, focused ->
                if (focused && model.ready) model.files.path?.takeIf { it.device != null }?.let {
                    setText(it.address)
                    selectAll()
                }
            }
            setOnEditorActionListener { _, event, key ->
                if (event == EditorInfo.IME_ACTION_GO || key?.let {
                        it.keyCode == KeyEvent.KEYCODE_ENTER && it.action == KeyEvent.ACTION_DOWN
                    } == true) {
                    val input = text.toString().trim()
                    exitEditing()
                    if (input.isNotEmpty() && model.ready) {
                        if (input.startsWith("gargantua://devices/", true) && input.trimEnd('/').length > "gargantua://devices".length) {
                            withNetworkPermission { model.submit { submitAddress(input) } }
                        } else model.submit { submitAddress(input) }
                    }
                    true
                } else false
            }
        }
        field.addView(address, LayoutParams(0, dp(48), 1f))
        reload = tool("再読み込み", R.drawable.ic_reload) {
            if (model.files.path != null) model.files.load() else model.active?.reload()
        }
        field.addView(reload)
        bar.addView(field, LayoutParams(0, WRAP_CONTENT, 1f))
        bookmark = tool("お気に入りに追加", R.drawable.ic_star) { model.submit { toggleFavorite() } }
        bar.addView(bookmark)
        settings = tool("ファイルの設定", R.drawable.ic_settings) {
            if (model.files.path?.device != null) panels.devices() else panels.settings()
        }
        settings.isVisible = false
        bar.addView(settings)
        body.addView(bar)
        progress = ProgressBar(this, null, android.R.attr.progressBarStyleHorizontal).apply { isIndeterminate = true }
        body.addView(progress, LayoutParams(MATCH_PARENT, dp(3)))
        val content = FrameLayout(this)
        body.addView(content, LayoutParams(MATCH_PARENT, 0, 1f))
        page = GeckoView(this).apply { isSaveEnabled = false }
        content.addView(page, FrameLayout.LayoutParams(MATCH_PARENT, MATCH_PARENT))
        home = column().apply { gravity = Gravity.CENTER_HORIZONTAL; padded(this, 20, 22) }
        welcome = ScrollView(this).apply {
            setBackgroundColor(getColor(R.color.page))
            addView(home, FrameLayout.LayoutParams(minOf(dp(590), resources.displayMetrics.widthPixels -
                if (wide) dp(244) else 0), WRAP_CONTENT, Gravity.CENTER_HORIZONTAL))
        }
        content.addView(welcome, FrameLayout.LayoutParams(MATCH_PARENT, MATCH_PARENT))
        error = label("", 15f, ink, true).apply {
            background = card()
            maxLines = 5
            gravity = Gravity.CENTER
            padded(this, 20, 20)
            setOnClickListener { model.active?.reload() }
            isVisible = false
        }
        content.addView(error, FrameLayout.LayoutParams(WRAP_CONTENT, WRAP_CONTENT, Gravity.CENTER))
        local = LocalFileView(this)
        content.addView(local.view, FrameLayout.LayoutParams(MATCH_PARENT, MATCH_PARENT))
        agents = AgentTabView(this)
        content.addView(agents.view, FrameLayout.LayoutParams(MATCH_PARENT, MATCH_PARENT))
        tabs = label("", 15f, ink, true).apply {
            gravity = Gravity.CENTER
            setOnClickListener { if (model.ready) panels.tabs() }
        }
        val menu = tool("メニュー", R.drawable.ic_more) { panels.menu() }
        if (wide) {
            bar.addView(tabs, LayoutParams(dp(42), dp(40)))
            bar.addView(menu)
        } else {
            val newTab = tool("新しいタブ", R.drawable.ic_create) { model.submit { newTab() } }
            tools = row().apply {
                setBackgroundColor(surface)
                padded(this, 6, 3)
                for (button in listOf(up, back, forward, newTab, tabs, menu)) {
                    addView(button, LayoutParams(0, dp(48), 1f))
                }
            }
            body.addView(tools)
        }
        setContentView(root)
        WindowCompat.getInsetsController(window, root).isAppearanceLightNavigationBars =
            resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK != Configuration.UI_MODE_NIGHT_YES
        root.requestFocus()
        onBackPressedDispatcher.addCallback(this) {
            val active = model.active
            when {
                address.hasFocus() -> { exitEditing(); render() }
                model.agentTab != null -> if (!agents.back()) panels.tabs()
                model.files.path != null -> model.submit { files.back() }
                active?.fullScreen == true -> active.session.exitFullScreen()
                active?.canGoBack == true -> model.submit { files.back() }
                else -> moveTaskToBack(true)
            }
        }
        model.attach(this, if (savedInstanceState == null) incoming(intent) else null)
    }

    private fun incoming(value: Intent): String? = value.dataString?.takeIf {
        value.action == Intent.ACTION_VIEW && webUrl(it)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        incoming(intent)?.let { url -> model.submit { receive(url) } }
    }

    private fun exitEditing() {
        address.clearFocus()
        getSystemService(InputMethodManager::class.java)?.hideSoftInputFromWindow(address.windowToken, 0)
    }

    internal fun notice(message: String) {
        if (!model.ready) { progress.isVisible = false; error.text = message; error.isVisible = true }
        else Toast.makeText(this, message, Toast.LENGTH_LONG).show()
    }

    internal fun profiles() = panels.profiles()

    internal fun showIncoming(choice: BrowserModel.AddressChoice?) {
        if (!isFinishing && !isDestroyed) panels.incoming(choice)
    }

    internal fun detachPage() {
        if (page.session != null) page.releaseSession()
    }

    internal fun render() {
        if (!model.ready || isFinishing || isDestroyed) return
        val current = model.active ?: return
        val privateMode = current.profile.privateMode
        if (lastProfile != model.profileId) {
            if (privateMode) cloudPanel.close()
            if (privateMode) window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
            else window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
            profile.setImageResource(if (privateMode) R.drawable.ic_lock else R.drawable.ic_profile)
            profile.imageTintList = ColorStateList.valueOf(accent)
            profile.contentDescription = "プロフィール " + model.state.displayName(model.profile)
            lastProfile = model.profileId
        }
        if (lastTab != current.tab.id) {
            if (address.hasFocus()) exitEditing()
            lastTab = current.tab.id
        }
        val path = model.files.path
        val agent = model.agentTab
        val web = path == null && agent == null
        if (web && page.session !== current.session && current.session.isOpen) {
            detachPage()
            page.setSession(current.session)
        }
        val visibleURL = if (agent != null) "gargantua://agents" else if (path?.device != null) {
            listOfNotNull(model.files.network, path.item.name).joinToString(" · ")
        } else path?.address ?: current.displayAddress.orEmpty()
        if (!address.hasFocus() && address.text.toString() != visibleURL) address.setText(visibleURL)
        val full = web && current.fullScreen && current.failure == null
        val loading = web && current.loading
        bar.isVisible = !full
        tools?.isVisible = !full
        if (wide) (side.parent as View).isVisible = !full
        progress.visibility = if (full || !web) View.GONE else if (loading) View.VISIBLE else View.INVISIBLE
        reload.isVisible = agent == null && (loading || visibleURL.isNotBlank())
        reload.setImageResource(if (loading) R.drawable.ic_stop else R.drawable.ic_reload)
        reload.contentDescription = if (loading) "停止" else "再読み込み"
        settings.isVisible = path != null
        bookmark.isVisible = web && current.committed != null && !privateMode
        val saved = model.favorites.any { it.url == current.committed }
        bookmark.contentDescription = if (saved) "お気に入りから削除" else "お気に入りに追加"
        bookmark.setImageResource(if (saved) R.drawable.ic_bookmarked else R.drawable.ic_star)
        bookmark.imageTintList = ColorStateList.valueOf(if (saved) accent else ink)
        up.isVisible = path != null
        back.isVisible = agent == null
        forward.isVisible = agent == null
        up.isEnabled = path?.parent != null
        up.alpha = if (up.isEnabled) 1f else 0.35f
        back.isEnabled = !web || current.canGoBack
        forward.isEnabled = model.files.canGoForward || (web && current.canGoForward)
        back.alpha = if (back.isEnabled) 1f else 0.35f
        forward.alpha = if (forward.isEnabled) 1f else 0.35f
        tabs.text = getString(R.string.tab_count, model.tabs.size)
        tabs.contentDescription = "タブ " + tabs.text + " 件"
        tabs.background = card(12, (accent and 0x00ffffff) or 0x16000000)
        tabs.setTextColor(accent)
        error.isVisible = web && current.failure != null
        if (error.isVisible) error.text = getString(R.string.load_failed, current.failure)
        welcome.isVisible = web && current.committed == null && !loading && !error.isVisible
        page.isVisible = web && !welcome.isVisible && !error.isVisible
        local.render()
        renderAgents()
        if (wide && (lastSnapshot !== model.state || lastPath != path)) buildSidebar()
        if (lastSnapshot !== model.state) buildHome()
        lastSnapshot = model.state
        lastPath = path
    }

    private fun shortcut(name: String, icon: Int, action: () -> Unit) = column().apply {
        gravity = Gravity.CENTER
        background = card()
        addView(ImageView(this@BrowserActivity).apply {
            setImageResource(icon)
            imageTintList = ColorStateList.valueOf(accent)
        }, LayoutParams(dp(25), dp(25)))
        addView(label(name, 12f, ink, true).apply { gravity = Gravity.CENTER }, LayoutParams(MATCH_PARENT, dp(30)))
        setOnClickListener { action() }
        layoutParams = LayoutParams(0, dp(92), 1f).apply { setMargins(dp(4), dp(12), dp(4), dp(18)) }
    }

    private fun item(title: String, subtitle: String?, selected: Boolean = false, action: () -> Unit) =
        column().apply {
            background = card(14)
            padded(this, 16, 12)
            addView(label(title, 15f, if (selected) accent else ink, selected))
            if (subtitle != null) addView(label(subtitle, 13f, muted))
            setOnClickListener { action() }
            minimumHeight = dp(48)
            layoutParams = LayoutParams(MATCH_PARENT, WRAP_CONTENT).apply { setMargins(dp(4), 0, dp(4), dp(6)) }
        }

    private fun buildHome() {
        val p = model.profile
        home.removeAllViews()
        localHome?.destroy()
        localHome = null
        home.addView(ImageView(this).apply {
            setImageResource(R.drawable.orbit)
            imageTintList = ColorStateList.valueOf(getColor(R.color.home_mark))
        }, LayoutParams(dp(124), dp(124)))
        home.addView(label("Gargantua", 32f, ink, true).apply { gravity = Gravity.CENTER })
        home.addView(label(if (p.privateMode) "プライベートブラウズ" else model.state.displayName(p), 16f, accent, true).apply {
            gravity = Gravity.CENTER
            padded(this, 14, 10)
            setOnClickListener { profiles() }
        })
        home.addView(row().apply {
            addView(shortcut("お気に入り", R.drawable.ic_star) { panels.library(false) })
            addView(shortcut("履歴", R.drawable.ic_history) { panels.library(true) })
            addView(shortcut("ダウンロード", R.drawable.ic_download) { panels.downloads() })
        }, LayoutParams(MATCH_PARENT, WRAP_CONTENT))
        if (p.privateMode) {
            home.addView(label("最後のプライベートタブを閉じると、このプロフィールの履歴とサイトデータが消去されます。",
                14f, muted).apply { maxLines = 5; padded(this, 12, 10) })
        } else {
            home.addView(item("プライベートで開く", "履歴を端末に残さずに閲覧", true) {
                model.submit { createProfile("プライベート", true) }
            })
        }
        fun links(title: String, entries: List<Entry>) {
            if (entries.isEmpty()) return
            home.addView(label(title, 16f, ink, true).apply { padded(this, 6, 12) }, LayoutParams(MATCH_PARENT, WRAP_CONTENT))
            entries.take(5).forEach { link ->
                home.addView(item(link.title, link.url) { model.submit { address(link.url) } })
            }
        }
        if (!p.privateMode) model.approvedHome?.let { packageData ->
            val local = approvedHomeView(this, packageData) { url -> model.submit { openInProfile(p.id, url) } }
            localHome = local
            home.addView(local, LayoutParams(MATCH_PARENT, dp(360)))
            home.addView(item("標準のホームに戻す", null) { model.submit { applyHome(p.id, null) } })
        }
        links("お気に入り", model.favorites)
        links("ブックマーク", model.bookmarks)
        if (!p.privateMode) links("最近見たページ", model.history)
    }

    private fun buildSidebar() {
        side.removeAllViews()
        side.addView(item(model.state.displayName(model.profile), "プロフィール", true) { profiles() })
        side.addView(item("＋  新しいタブ", null) { model.submit { newTab() } })
        if (!model.profile.privateMode) side.addView(item("エージェント", "Codex / Grok Build") { model.submit { openAgentTab() } })
        side.addView(label("タブ", 14f, muted, true).apply { padded(this, 8, 12) })
        for (tab in model.tabs) {
            val path = model.files.location(tab.id)
            side.addView(item(if (model.isAgentTab(tab.id)) "エージェント" else path?.item?.name ?: tab.title.ifBlank { "新しいタブ" },
                path?.address ?: tab.url, model.active?.tab?.id == tab.id) {
                model.submit { selectTab(tab.id) }
            })
        }
    }

    override fun onSaveInstanceState(outState: Bundle) {
        outState.putString("choosingFor", choosingFor)
        super.onSaveInstanceState(outState)
    }

    override fun onStart() {
        super.onStart()
        model.visibility(this, true)
    }

    override fun onStop() {
        cloudPanel.close()
        model.visibility(this, false)
        super.onStop()
    }

    override fun onDestroy() {
        deviceCommands.close()
        model.detach(this)
        panels.close()
        cloudPanel.close()
        localHome?.let { home.removeView(it); it.destroy() }
        localHome = null
        broker.close()
        detachPage()
        super.onDestroy()
    }
}
