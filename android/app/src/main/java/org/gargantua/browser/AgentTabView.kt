package org.gargantua.browser

import android.app.AlertDialog
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.text.InputType
import android.text.TextUtils
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.view.ViewGroup.LayoutParams.MATCH_PARENT
import android.view.ViewGroup.LayoutParams.WRAP_CONTENT
import android.view.inputmethod.EditorInfo
import android.widget.ArrayAdapter
import android.widget.CheckBox
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.ListView
import android.widget.LinearLayout.LayoutParams
import android.widget.ScrollView
import android.widget.TextView
import androidx.core.view.isEmpty
import androidx.core.view.isVisible
import androidx.core.widget.doAfterTextChanged
import androidx.lifecycle.Lifecycle

/** Native controls only. Agent output never enters the Gecko session or
 * becomes executable markup. Keep the composer attached between updates. */
internal class AgentTabView(private val owner: BrowserActivity) {
    private val ink = owner.getColor(R.color.text)
    private val muted = owner.getColor(R.color.muted)
    private val accent = owner.getColor(R.color.accent)
    private val surface = owner.getColor(R.color.surface)
    private val tint = (accent and 0xffffff) or 0x19000000
    private fun dp(n: Int) = (n * owner.resources.displayMetrics.density).toInt()
    private fun column() = LinearLayout(owner).apply { orientation = LinearLayout.VERTICAL }
    private fun row() = LinearLayout(owner).apply { gravity = Gravity.CENTER_VERTICAL }
    private fun flex() = LayoutParams(0, WRAP_CONTENT, 1f)
    private fun card(color: Int) = GradientDrawable().apply { setColor(color); cornerRadius = dp(12).toFloat() }
    private fun label(value: String, color: Int = ink, size: Float = 15f, bold: Boolean = false) =
        TextView(owner).apply {
            text = value
            textSize = size
            setTextColor(color)
            if (bold) setTypeface(typeface, Typeface.BOLD)
            setPadding(dp(12), dp(9), dp(12), dp(9))
        }
    private fun action(title: String, enabled: Boolean = true, color: Int = accent, onClick: () -> Unit) =
        label(title, color, 14f, true).apply {
            minHeight = dp(44)
            minWidth = dp(44)
            gravity = Gravity.CENTER_VERTICAL
            ellipsize = TextUtils.TruncateAt.END
            maxLines = 2
            setBackgroundResource(android.R.drawable.list_selector_background)
            setOnClickListener { onClick() }
            isEnabled = enabled
            alpha = if (enabled) 1f else .5f
        }

    private fun icon(provider: AgentProvider, size: Int = 16) = owner.getDrawable(when (provider) {
        AgentProvider.CODEX -> R.drawable.provider_codex
        AgentProvider.GROK -> R.drawable.provider_grok
        AgentProvider.OPENCODE -> R.drawable.provider_opencode
    })?.apply {
        val extent = if (provider.openCode) (size / 4).coerceAtLeast(4) * 4 else size
        setBounds(0, 0, dp(extent * 2), dp(extent * 2))
    }

    private fun TextView.markSource(id: String) {
        gravity = Gravity.CENTER_VERTICAL
        val res = when (id) {
            "opencode" -> R.drawable.provider_opencode
            "openai" -> R.drawable.provider_codex
            "groq" -> R.drawable.provider_groq
            "openrouter" -> R.drawable.provider_openrouter
            // Google and other providers without approved artwork.
            else -> R.drawable.provider_chip
        }
        val image = owner.getDrawable(res)?.apply { setBounds(0, 0, dp(32), dp(32)) }
        setCompoundDrawablesRelative(image, null, null, null)
    }

    private fun TextView.mark(provider: AgentProvider, size: Int = 16) {
        setCompoundDrawablesRelative(icon(provider, size), null, null, null)
    }

    private fun providerPicker(state: AgentWorkspace) {
        val choices = AgentProvider.entries
        val adapter = object : ArrayAdapter<AgentProvider>(owner, android.R.layout.simple_list_item_single_choice, choices) {
            override fun getView(position: Int, convertView: View?, parent: ViewGroup): View {
                val row = super.getView(position, convertView, parent) as TextView
                row.text = choices[position].title
                row.mark(choices[position], 20)
                return row
            }
        }
        AlertDialog.Builder(owner).setTitle("エージェントハーネス")
            .setSingleChoiceItems(adapter, state.provider.ordinal) { dialog, index ->
                dialog.dismiss()
                if (current === state && !state.busy) state.selectProvider(choices[index])
            }.setNegativeButton("キャンセル", null).show()
    }

    private var current: AgentWorkspace? = null
    private var split = false
    private var shownSession: String? = null
    private val projectPane = column()
    private val conversationPane = column()
    private val heading = row()
    private val providers = row()
    private val list = column()
    private val listScroll = ScrollView(owner).apply { addView(list) }
    private val preferences = column()
    private val title = row()
    private val transcript = column()
    private val chat = ScrollView(owner).apply { addView(transcript) }
    private val confirmation = column()
    private val modelBar = row()
    private val composer = row()
    private val search = EditText(owner).apply {
        hint = "プロジェクト・セッション"
        isSingleLine = true
        isSaveEnabled = false
        textSize = 14f
        setTextColor(ink)
        setHintTextColor(muted)
        doAfterTextChanged { value ->
            current?.let { active ->
                active.filter = value.toString()
                projects(active)
            }
        }
    }
    private val send = action("送信") { current?.let { if (it.turn == null) it.send() else it.interrupt() } }
    private val input = EditText(owner).apply {
        inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_MULTI_LINE
        imeOptions = EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING or EditorInfo.IME_FLAG_NO_EXTRACT_UI
        importantForAutofill = View.IMPORTANT_FOR_AUTOFILL_NO_EXCLUDE_DESCENDANTS
        isSaveEnabled = false
        maxLines = 5
        textSize = 16f
        setTextColor(ink)
        setHintTextColor(muted)
        background = card(surface)
        setPadding(dp(12), dp(12), dp(12), dp(12))
        doAfterTextChanged {
            current?.let { state ->
                state.draft = it.toString()
                sendState(state)
            }
        }
    }

    val view = row().apply {
        isVisible = false
        setBackgroundColor(owner.getColor(R.color.page))
        projectPane.setPadding(dp(8), dp(4), dp(8), dp(4))
        projectPane.setBackgroundColor(surface)
        projectPane.addView(heading)
        projectPane.addView(providers)
        projectPane.addView(search)
        projectPane.addView(listScroll, LayoutParams(MATCH_PARENT, 0, 1f))
        projectPane.addView(preferences)
        conversationPane.setPadding(dp(10), dp(6), dp(10), dp(10))
        conversationPane.addView(title)
        conversationPane.addView(chat, LayoutParams(MATCH_PARENT, 0, 1f))
        conversationPane.addView(confirmation)
        composer.addView(input, flex())
        composer.addView(send)
        conversationPane.addView(modelBar)
        conversationPane.addView(composer)
        addView(projectPane, LayoutParams(MATCH_PARENT, MATCH_PARENT))
        addView(conversationPane, LayoutParams(0, MATCH_PARENT, 1f))
        addOnLayoutChangeListener { _, l, _, r, _, _, _, _, _ ->
            val next = r - l >= dp(660)
            if (split != next) {
                split = next
                current?.let { layoutPanes(it) }
            }
        }
    }

    private fun layoutPanes(state: AgentWorkspace) {
        projectPane.isVisible = split || !state.detail
        conversationPane.isVisible = split || state.detail
        val width = if (split) dp(265) else MATCH_PARENT
        if (projectPane.layoutParams.width != width) projectPane.layoutParams = LayoutParams(width, MATCH_PARENT)
    }

    fun back(): Boolean {
        val state = current ?: return false
        if (split || !state.detail) return false
        state.detail = false
        render(state)
        return true
    }

    fun render(state: AgentWorkspace?) {
        val changed = current !== state
        if (changed) {
            current?.stopWatching()
            shownSession = null
        }
        current = state
        view.isVisible = state != null
        if (state == null) {
            if (changed) {
                input.text.clear()
                search.text.clear()
                transcript.removeAllViews()
                list.removeAllViews()
                title.removeAllViews()
                modelBar.removeAllViews()
                confirmation.removeAllViews()
                heading.removeAllViews()
                providers.removeAllViews()
                preferences.removeAllViews()
            }
            return
        }
        if (state.computers.none { it.id == state.peer }) state.selectPeer(null)
        layoutPanes(state)
        if (search.text.toString() != state.filter) search.setText(state.filter)
        if (input.text.toString() != state.draft) {
            input.setText(state.draft)
            input.setSelection(input.length())
        }
        heading.removeAllViews()
        val host = state.computers.firstOrNull { it.id == state.peer }
        heading.addView(label(host?.name ?: "エージェント", size = 17f, bold = true).apply { maxLines = 1 }, flex())
        if (host != null) {
            heading.addView(action("更新", !state.busy) { connect(state, host) })
            heading.addView(action("PC") { state.selectPeer(null); render(state) }.apply { contentDescription = "接続先を変更" })
        }
        providers.removeAllViews()
        providers.addView(action(state.provider.title + "  ▾", !state.busy) {
            providerPicker(state)
        }.apply {
            mark(state.provider, 18)
            background = card(tint)
            contentDescription = "エージェントハーネスを選択 " + state.provider.title
        }, flex())
        input.hint = state.provider.title + " にメッセージを送る"
        search.isVisible = state.loaded
        projects(state)
        conversation(state)
        if (owner.lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)) {
            if (changed && state.loaded && !state.busy) state.load() else state.watch()
        }
    }

    private fun connect(state: AgentWorkspace, host: Computer) {
        owner.withNetworkPermission {
            if (owner.model.agentTab === state && host in state.computers) {
                state.selectPeer(host.id)
                state.load()
            }
        }
    }

    private fun projects(state: AgentWorkspace) {
        list.removeAllViews()
        preferences.removeAllViews()
        val enabled = !state.busy
        if (state.peer == null) {
            list.addView(label("接続する PC", size = 16f, bold = true))
            for (pc in state.computers) {
                list.addView(action(pc.name + "  ·  " + pc.routes) { connect(state, pc) })
            }
            list.addView(label("両端末で外部操作をオンにし、PC で「自分の端末として登録」を選んでください。一時共有はファイルのみです。", muted))
            list.addView(action("クラウド同期を開く") { owner.cloudPanel.show() })
            return
        }
        if (state.busy) list.addView(label("読み込み中…", muted))
        if (!state.detail) state.problem?.let {
            list.addView(label(it, ink))
            list.addView(action("接続設定") { owner.cloudPanel.show() })
        }
        for (group in state.catalog) {
            if (!state.managing && group.id in state.hidden) continue
            val rows = group.sessions.filter { state.managing || "s-" + it.id !in state.hidden }
            val matches = group.name.contains(state.filter, true)
            if (!matches && rows.none { it.title.contains(state.filter, true) }) continue
            val closed = group.id in state.collapsed && state.filter.isEmpty()
            list.addView(row().apply {
                val fold = if (closed) "›  " else "⌄  "
                addView(action(fold + group.name, enabled, ink) {
                    if (closed) state.collapsed.remove(group.id) else state.collapsed.add(group.id)
                    projects(state)
                }.apply { tooltipText = group.path }, flex())
                if (state.managing) addView(eye(state, group.id))
                else addView(action("＋", enabled) { state.open(group) }.apply { contentDescription = group.name + " で新しいセッション" })
            })
            if (!closed) for (session in rows) {
                if (!matches && !session.title.contains(state.filter, true)) continue
                val active = state.session?.id == session.id
                val key = "s-" + session.id
                list.addView(row().apply {
                    setPadding(dp(16), 0, 0, 0)
                    if (active) background = card(tint)
                    val prefix = if (session.running) "●  " else ""
                    addView(action(prefix + session.title, enabled && !state.managing, if (active) accent else muted) {
                        state.open(group, session)
                    }, flex())
                    if (state.managing) addView(eye(state, key))
                })
            }
        }
        if (list.isEmpty() && state.problem == null) {
            list.addView(label(if (state.catalog.isEmpty()) "PC でプロジェクトを追加してください。"
                else "一致する項目がありません。表示設定も確認してください。", muted))
        }
        if (state.cursor != null) list.addView(action("さらに読み込む", enabled) { state.load(true) })
        if (state.loaded) {
            if (state.managing) {
                preferences.addView(CheckBox(owner).apply {
                    text = "全プロフィールで共通"
                    textSize = 14f
                    setTextColor(ink)
                    minHeight = dp(44)
                    isSaveEnabled = false
                    isEnabled = enabled
                    isChecked = state.shared
                    setOnClickListener { state.visibility(common = isChecked) }
                })
                val scope = if (state.shared) "すべてのプロフィール" else "このプロフィールだけ"
                preferences.addView(label("${scope}の表示を変更します。外部操作の権限は変わりません。", muted, 12f))
            }
            preferences.addView(action(if (state.managing) "完了" else "表示設定", enabled) {
                state.managing = !state.managing
                state.collapsed.clear()
                state.filter = ""
                render(state)
            })
        }
    }

    private fun eye(state: AgentWorkspace, id: String) = action(
        if (id in state.hidden) "表示" else "非表示", !state.busy
    ) { state.visibility(item = id) }

    private fun sendState(state: AgentWorkspace) {
        val running = state.turn != null
        send.text = if (state.observing) "実行中" else if (running) "停止" else "送信"
        send.isEnabled = if (running) !state.busy && !state.observing else state.canSend
        send.alpha = if (send.isEnabled) 1f else .45f
        input.error = if (state.draft.toByteArray().size > 65_536) "メッセージが長すぎます" else null
    }

    private fun modelPicker(state: AgentWorkspace) {
        val choices = state.models.values.toList()
        val provider = state.provider
        val peer = state.peer
        val project = state.project?.id
        val session = state.session?.id
        if (provider.openCode) {
            openCodeModelDialog(choices, state.activeModel) { id ->
                if (current === state && state.provider == provider && peer == state.peer &&
                    project == state.project?.id && session == state.session?.id) state.chooseModel(id)
            }.show()
            return
        }
        val first = if (session == null) "新しい会話の既定値" else "現在のセッションの設定"
        val names = listOf(first) + choices.map { it.name }
        val selected = choices.indexOfFirst { it.id == state.selectedModel } + 1
        AlertDialog.Builder(owner)
            .setIcon(icon(provider)).setTitle("${provider.title} のモデル")
            .setSingleChoiceItems(names.toTypedArray(), selected) { dialog, which ->
                dialog.dismiss()
                if (current === state && state.provider == provider && peer == state.peer &&
                    project == state.project?.id && session == state.session?.id) {
                    state.chooseModel(choices.getOrNull(which - 1)?.id)
                }
            }
            .setNegativeButton("キャンセル", null).show()
    }

    private inner class ModelHeadingView : LinearLayout(owner) {
        private val source = label("", ink, 14f, true)
        private val total = label("", muted, 12f)

        init {
            gravity = Gravity.CENTER_VERTICAL
            background = card(tint)
            if (android.os.Build.VERSION.SDK_INT >= 28) {
                isAccessibilityHeading = true
                isScreenReaderFocusable = true
            }
            addView(source, flex())
            addView(total)
        }

        fun bind(item: AgentModelRow.Heading) {
            source.text = item.source.name
            source.markSource(item.source.id)
            total.text = owner.getString(R.string.agent_model_count, item.count)
        }
    }

    private inner class ModelOptionView : LinearLayout(owner) {
        private val name = label("", size = 14f)
        private val namespace = label("", muted, 12f).apply { setPadding(dp(12), 0, dp(12), dp(6)) }
        private val tick = label("✓", accent, 16f, true)

        init {
            gravity = Gravity.CENTER_VERTICAL
            minimumHeight = dp(48)
            addView(column().apply { addView(name); addView(namespace) }, flex())
            addView(tick)
        }

        fun bind(model: AgentModel, selected: Boolean) {
            name.text = model.name
            name.setTextColor(if (selected) accent else ink)
            namespace.text = model.namespace
            namespace.isVisible = model.namespace != null
            tick.isVisible = selected
            contentDescription = listOfNotNull(model.llmProvider?.name, model.name, model.namespace).joinToString("、")
            isSelected = selected
        }
    }

    fun openCodeModelDialog(models: List<AgentModel>, selected: String?, choose: (String) -> Unit): AlertDialog {
        val compact = owner.resources.configuration.screenHeightDp < 540
        val search = EditText(owner).apply {
            hint = if (compact) "OpenCode のモデルを検索" else "モデル名、提供元、ID で検索"
            if (compact) mark(AgentProvider.OPENCODE)
            setSingleLine()
            imeOptions = EditorInfo.IME_ACTION_DONE or EditorInfo.IME_FLAG_NO_EXTRACT_UI
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS
        }
        val body = column().apply { setPadding(dp(16), dp(8), dp(16), 0) }
        val count = label("", muted, 12f).apply {
            if (compact) setPadding(dp(6), dp(2), dp(6), dp(6))
        }
        val list = ListView(owner)
        val adapter = object : ArrayAdapter<AgentModelRow>(owner, android.R.layout.simple_list_item_1) {
            override fun getViewTypeCount() = 2
            override fun getItemViewType(position: Int) = if (getItem(position) is AgentModelRow.Heading) 0 else 1
            override fun areAllItemsEnabled() = false
            override fun isEnabled(position: Int) = getItem(position) is AgentModelRow.Choice
            override fun getView(position: Int, convertView: View?, parent: ViewGroup): View {
                return when (val item = requireNotNull(getItem(position))) {
                    is AgentModelRow.Heading -> (convertView as? ModelHeadingView ?: ModelHeadingView()).apply {
                        bind(item)
                    }
                    is AgentModelRow.Choice -> (convertView as? ModelOptionView ?: ModelOptionView()).apply {
                        bind(item.model, item.model.id == selected)
                    }
                }
            }
        }
        list.adapter = adapter
        fun filter(query: String) {
            val items = modelRows(models, query)
            adapter.setNotifyOnChange(false)
            adapter.clear()
            adapter.addAll(items)
            adapter.notifyDataSetChanged()
            list.setSelection(0)
            val matches = items.count { it is AgentModelRow.Choice }
            count.text = if (matches == 0) "一致するモデルがありません。" else
                "$matches 件　選んだ提供元に会話履歴を送信します。料金はモデルと契約によって異なります。"
        }
        search.doAfterTextChanged { filter(it.toString()) }
        filter("")
        val dialog = AlertDialog.Builder(owner).setView(body).apply {
            if (!compact) setTitle("OpenCode のモデル").setIcon(icon(AgentProvider.OPENCODE)).setNegativeButton("キャンセル", null)
        }.create()
        if (compact) {
            body.addView(row().apply {
                addView(search, flex())
                addView(action("閉じる") { dialog.dismiss() })
            })
        } else {
            body.addView(search)
        }
        body.addView(count)
        // Shrink only the scrollable list in landscape or while the keyboard is open.
        body.addView(list, LayoutParams(MATCH_PARENT, dp(340), 1f))
        list.setOnItemClickListener { _, _, index, _ ->
            val choice = adapter.getItem(index) as? AgentModelRow.Choice ?: return@setOnItemClickListener
            dialog.dismiss()
            choose(choice.model.id)
        }
        return dialog
    }

    private fun openCodeSelection(state: AgentWorkspace) {
        val selected = state.activeChoice
        val interactive = state.models.isNotEmpty() && state.turn == null
        val name = if (selected == null && !interactive) "PC の設定でモデルを表示してください" else state.modelName
        val button = row().apply {
            minimumHeight = dp(48)
            if (interactive) {
                background = card(tint)
                isFocusable = true
                setOnClickListener { if (current === state) modelPicker(state) }
                isEnabled = !state.busy
            }
        }
        val details = column().apply {
            selected?.llmProvider?.let { source ->
                addView(label(source.name, muted, 12f).apply {
                    setPadding(dp(12), dp(4), dp(6), 0)
                    markSource(source.id)
                })
            }
            addView(label(name, if (interactive) accent else muted, 14f, true).apply {
                setPadding(dp(12), 0, dp(6), dp(4))
                maxLines = 1
                ellipsize = TextUtils.TruncateAt.MIDDLE
            })
            selected?.namespace?.let { addView(label(it, muted, 12f).apply { setPadding(dp(12), 0, dp(6), dp(4)) }) }
        }
        button.addView(details, flex())
        if (interactive) button.addView(label("▾", accent))
        button.contentDescription = listOfNotNull(if (interactive) "モデルを選択" else null,
            selected?.llmProvider?.name, name, selected?.namespace).joinToString("、")
        modelBar.addView(button, flex())
    }

    private fun conversation(state: AgentWorkspace) {
        title.removeAllViews()
        confirmation.removeAllViews()
        val atBottom = shownSession != state.session?.id || !chat.canScrollVertically(1)
        shownSession = state.session?.id
        transcript.removeAllViews()
        composer.isVisible = state.project != null
        modelBar.removeAllViews()
        modelBar.isVisible = state.project != null && (state.models.isNotEmpty() || state.modelName != state.provider.title)
        if (modelBar.isVisible && state.provider.openCode) {
            openCodeSelection(state)
        } else if (modelBar.isVisible && (state.models.isEmpty() || state.turn != null)) {
            modelBar.addView(label(state.modelName, muted, 13f).apply {
                mark(state.provider)
                maxLines = 1
                ellipsize = TextUtils.TruncateAt.END
            }, flex())
        } else if (modelBar.isVisible) {
            modelBar.addView(action(state.modelName + "  ▾", !state.busy) {
                modelPicker(state)
            }.apply {
                mark(state.provider)
                contentDescription = "モデルを選択 " + state.modelName
                maxLines = 1
            }, flex())
        }
        if (!split) title.addView(action("戻る") { back() })
        val name = state.session?.title ?: state.project?.name ?: state.provider.title
        title.addView(label(name, ink, 16f, true).apply {
            if (state.project == null) mark(state.provider, 18)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
        }, flex())
        val group = state.project
        if (group == null) {
            transcript.addView(label("プロジェクトを選び、新しい会話を始めるか、既存のセッションを開いてください。", muted))
            return
        }
        title.addView(action("新規", !state.busy) { state.open(group) })
        if (state.before != null) transcript.addView(action("以前のメッセージを読み込む", !state.busy) { state.earlier() })
        if (state.session == null) transcript.addView(label(group.path, muted, 13f))
        for (message in state.messages) {
            val user = message.role == "user"
            val style = message.role == "assistant" || user
            val bubble = label(message.text, if (style) ink else muted, if (style) 16f else 13f).apply {
                setTextIsSelectable(true)
                if (user) background = card(tint)
                setLineSpacing(dp(3).toFloat(), 1f)
            }
            transcript.addView(bubble, LayoutParams(WRAP_CONTENT, WRAP_CONTENT).apply {
                gravity = if (user) Gravity.END else Gravity.START
                topMargin = dp(6)
                if (user) marginStart = dp(24)
            })
        }
        if (state.turn != null) {
            val status = if (state.observing) "別の端末で実行中" else if (state.approval != null) "承認待ち" else "実行中"
            transcript.addView(label("${state.provider.title}  ·  $status", muted, 13f).apply { mark(state.provider) })
        }
        if (atBottom || state.messages.lastOrNull()?.role == "user") {
            chat.post { if (current === state) chat.scrollTo(0, transcript.height) }
        }
        state.problem?.let {
            confirmation.addView(label(it, ink, 14f))
            confirmation.addView(action("再読み込み") { state.load() })
        }
        state.approval?.let { approval ->
            confirmation.addView(action("${state.provider.title} からの確認を開く", !state.busy) {
                AlertDialog.Builder(owner).setIcon(icon(state.provider)).setTitle("${state.provider.title} からの確認").setMessage(approval.description)
                    .setNegativeButton("拒否") { _, _ -> state.decide(approval.id, false) }
                    .setPositiveButton("今回のみ許可") { _, _ -> state.decide(approval.id, true) }
                    .show()
            }.apply { mark(state.provider) })
        }
        sendState(state)
    }
}
