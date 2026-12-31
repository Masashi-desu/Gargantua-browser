package org.gargantua.browser

import android.app.AlertDialog
import android.content.Intent
import androidx.core.net.toUri
import android.text.InputType
import android.text.format.Formatter
import android.widget.EditText
import androidx.lifecycle.lifecycleScope
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch
import org.json.JSONObject

internal class BrowserPanels(private val owner: BrowserActivity, private val model: BrowserModel) {
    private data class Action(val title: String, val run: () -> Unit)
    private var current: AlertDialog? = null
    private var choiceId: String? = null
    private var choiceDialog: AlertDialog? = null
    private fun dialog(title: String): AlertDialog.Builder {
        close()
        return AlertDialog.Builder(owner).setTitle(title)
    }
    private fun choose(title: String, actions: List<Action>, empty: String = "項目はありません。") {
        val builder = dialog(title)
        if (actions.isEmpty()) builder.setMessage(empty)
        else builder.setItems(actions.map { it.title }.toTypedArray()) { _, index -> actions[index].run() }
        current = builder.setNegativeButton("閉じる", null).show()
    }
    private fun confirm(title: String, message: String, action: () -> Unit) {
        current = dialog(title).setMessage(message).setNegativeButton("キャンセル", null)
            .setPositiveButton("削除") { _, _ -> action() }.show()
    }
    private fun input(title: String, hint: String, value: String = "", action: (String) -> Unit) {
        val field = EditText(owner).apply {
            setSingleLine(true)
            inputType = InputType.TYPE_CLASS_TEXT
            this.hint = hint
            setText(value)
            setSelectAllOnFocus(true)
        }
        current = dialog(title).setView(field).setNegativeButton("キャンセル", null)
            .setPositiveButton("保存") { _, _ ->
                field.text.toString().trim().takeIf { it.isNotEmpty() }?.let(action)
            }.show()
    }

    fun menu() {
        val profile = model.profile
        val active = model.active ?: return
        val url = active.committed.takeIf { model.files.path == null }
        choose(profile.name, buildList {
            add(Action("新しいタブ") { model.submit { newTab() } })
            if (!profile.privateMode) add(Action("エージェントタブを開く") { model.submit { openAgentTab() } })
            add(Action("フォルダを開く") { owner.chooseLocalFolder() })
            if (!profile.privateMode) add(Action("ほかの端末のファイル") { devices() })
            add(Action("このタブを閉じる") { model.submit { closeTab(active.tab.id) } })
            add(Action("プロフィール") { profiles() })
            if (!profile.privateMode) add(Action("プライベートで開く") { model.submit { createProfile("プライベート", true) } })
            if (url != null && !profile.privateMode) add(Action("リンクを共有") { share(url) })
            if (url != null && !profile.privateMode) {
                val saved = model.bookmarks.any { it.url == url }
                add(Action(if (saved) "ブックマークを外す" else "ブックマークに追加") { model.submit { toggleBookmark() } })
            }
            add(Action("お気に入り") { library(false) })
            add(Action("ブックマーク") { library(false, bookmarks = true) })
            add(Action("履歴") { library(true) })
            add(Action("ダウンロード") { downloads() })
            add(Action("設定") { settings() })
        })
    }

    fun profiles() {
        choose("プロフィール", buildList {
            model.state.profiles.forEach { p ->
                add(Action((if (p.id == model.profileId) "✓  " else "") + model.state.displayName(p) +
                    (if (p.privateMode) "  •  非公開" else "")) {
                    model.submit { activate(p.id) }
                })
            }
            add(Action("＋  プロフィールを作成") {
                input("プロフィールを作成", "名前") { model.submit { createProfile(it) } }
            })
            add(Action("＋  プライベートで開く") { model.submit { createProfile("プライベート", true) } })
            add(Action("現在のプロフィールを管理") { settings() })
        })
    }

    fun incoming(choice: BrowserModel.AddressChoice?) {
        if (choice?.id == choiceId && choiceDialog?.isShowing == true) return
        choiceDialog?.dismiss()
        choiceDialog = null
        choiceId = choice?.id
        if (choice == null) return
        val targets = model.state.profiles.filter { it.id in choice.profiles && !it.privateMode }
        current?.dismiss()
        choiceDialog = AlertDialog.Builder(owner).setTitle("開くプロフィールを選択\n" + choice.origin)
            .setItems(targets.map { model.state.displayName(it) }.toTypedArray()) { _, index ->
                model.submit { resolveIncoming(choice.id, targets[index].id) }
            }
            .setOnCancelListener { model.submit { resolveIncoming(choice.id, null) } }
            .setNegativeButton("開かない") { _, _ -> model.submit { resolveIncoming(choice.id, null) } }
            .show()
    }

    fun tabs() {
        val active = model.active?.tab ?: return
        choose("タブ  ·  " + model.profile.name, buildList {
            add(Action("＋  新しいタブ") { model.submit { newTab() } })
            if (!model.profile.privateMode) add(Action("エージェントタブを開く") { model.submit { openAgentTab() } })
            model.tabs.forEach { tab ->
                val title = if (model.isAgentTab(tab.id)) "エージェント" else
                    model.files.location(tab.id)?.item?.name ?: tab.title.ifBlank { tab.url ?: "新しいタブ" }
                add(Action((if (active.id == tab.id) "✓  " else "") + title.take(96)) { model.submit { selectTab(tab.id) } })
            }
            if (!model.profile.privateMode && model.cloud.options.enabled) {
                add(Action("ほかの端末のタブ") { owner.cloudPanel.show() })
            }
            add(Action("現在のタブを閉じる") { model.submit { closeTab(active.id) } })
        })
    }

    fun library(visits: Boolean, bookmarks: Boolean = false) {
        val profile = model.profile
        val links = if (visits) model.history else if (bookmarks) model.bookmarks else model.favorites
        val label = if (visits) "履歴" else if (bookmarks) "ブックマーク" else "お気に入り"
        choose(label, buildList {
            if (visits && links.isNotEmpty()) add(Action("履歴を削除") {
                confirm("履歴を削除しますか？", profile.name + " の閲覧履歴をすべて削除します。") {
                    model.submit { if (profile.id == profileId) clearHistory() }
                }
            })
            links.forEach { entry ->
                val host = entry.url.toUri().host.orEmpty()
                add(Action(entry.title.take(55) + "\n" + host) {
                    choose(host, buildList {
                        add(Action("開く") { model.submit { if (profileId == profile.id) address(entry.url) } })
                        add(Action("新しいタブで開く") { model.submit { openInProfile(profile.id, entry.url) } })
                        add(Action("リンクを共有") { share(entry.url) })
                        if (!visits) add(Action(label + "から削除") {
                            model.submit { remove(if (bookmarks) "bookmark" else "launcher", entry.id) }
                        })
                    })
                })
            }
        })
    }

    private fun share(url: String) {
        if (!webUrl(url)) return
        val content = Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, url)
        owner.startActivity(Intent.createChooser(content, "リンクを共有"))
    }

    fun downloads() {
        val records = model.state.downloads.filter { it.text("profileID") == model.profileId }.asReversed()
        choose("ダウンロード", records.map { value ->
            val state = when (value.text("state")) {
                "completed" -> "完了"
                "downloading", "pending" -> "保存中"
                "cancelled" -> "中止"
                "paused" -> "一時停止中"
                else -> "失敗"
            }
            val name = value.optString("suggestedFilename")
            val size = Formatter.formatShortFileSize(owner, value.optLong("receivedBytes"))
            Action("$name\n$state  ·  $size") {
                current = dialog(name).setMessage(value.optString("sourceURL")).setPositiveButton("閉じる", null).show()
            }
        })
    }

    fun devices() {
        if (!model.ready || model.profile.privateMode) return
        val state = model.cloud.devices
        if (!state.enabled) {
            current = dialog("ほかの端末のファイル")
                .setMessage("「クラウド同期」でこの端末を PC に登録し、両端末で「外部操作（ファイル・エージェント）」をオンにしてください。")
                .setPositiveButton("クラウド同期") { _, _ -> owner.cloudPanel.show() }
                .setNegativeButton("閉じる", null).show()
            return
        }
        choose("ほかの端末のファイル", buildList {
            state.peers.forEach { computer ->
                val routes = computer.routes.ifEmpty { "共有待ち" }
                add(Action(computer.name + "　" + routes + "\n" + computer.id) {
                    owner.withNetworkPermission { connect(computer) }
                })
            }
            add(Action("今すぐ同期") { model.cloud.synchronize(); owner.cloudPanel.show() })
            add(Action("共有設定と確認コード\n" + state.code) { owner.cloudPanel.show() })
        })
    }

    private fun connect(computer: Computer) {
        val tab = model.active?.tab?.id ?: return
        val progress = dialog(computer.name).setMessage("PC に接続中…")
            .setNegativeButton("キャンセル", null).show()
        current = progress
        val worker = owner.lifecycleScope.launch {
            try {
                val response = model.cloud.deviceClient.fetch(computer.id)
                if (current !== progress || model.profile.privateMode || model.active?.tab?.id != tab) return@launch
                progress.setOnDismissListener(null)
                choose(computer.name + " · " + response.network, response.entries.map { item ->
                    val name = item.getString("name")
                    val writable = item.optBoolean("writable")
                    val folder = DeviceFolder(computer.id, item.getString("share"), computer.name + " / " + name, writable)
                    Action(name + if (writable) "　読み書き" else "　読み取りのみ") { model.submit { if (active?.tab?.id == tab) files.open(folder.root(), true) } }
                }, "PC で自分の端末として登録するか、一時共有を選んでください。")
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (e: Exception) {
                if (current !== progress) return@launch
                progress.setOnDismissListener(null)
                current = dialog(computer.name).setMessage(e.message ?: "接続できません。")
                    .setPositiveButton("再接続") { _, _ -> owner.withNetworkPermission { connect(computer) } }
                    .setNegativeButton("戻る") { _, _ -> devices() }.show()
            }
        }
        progress.setOnDismissListener { worker.cancel() }
    }

    fun settings() {
        val p = model.profile
        val js = p.settings.optJSONObject("settings")?.optBoolean("javascript", true) ?: true
        choose("設定  ·  " + p.name, buildList {
            add(Action((if (model.showsHidden) "✓  " else "") + "隠しファイルを表示") {
                model.showsHidden = !model.showsHidden
                settings()
            })
            add(Action("プロフィール名を変更") {
                input("名前を変更", "名前", p.name) { model.submit { updateProfile(p.id, name = it) } }
            })
            add(Action(if (js) "JavaScript を無効にする" else "JavaScript を有効にする") {
                model.submit { updateProfile(p.id, javascript = !js) }
            })
            if (!p.privateMode) add(Action("クラウド同期") { owner.cloudPanel.show() })
            if (!p.privateMode) add(Action("URL の振り分け") { rules(p) })
            if (p.privateMode || model.state.profiles.count { !it.privateMode } > 1) {
                add(Action("このプロフィールを削除") {
                    confirm("プロフィールを削除しますか？", p.name + " のタブ、サイトデータ、履歴、お気に入りを削除します。") {
                        model.submit { deleteProfile(p.id) }
                    }
                })
            }
            add(Action("Gargantua について") {
                current = dialog("Gargantua " + BuildConfig.VERSION_NAME)
                    .setMessage("GeckoView " + BuildConfig.GECKO_VERSION + "\nGargantua Core  ·  Protocol 1")
                    .setPositiveButton("閉じる", null).show()
            })
        })
    }

    private fun rules(p: Profile) {
        choose("振り分け先  ·  " + p.name, buildList {
            add(Action("＋  ホスト名を追加") {
                input("完全一致するホスト名", "example.org") { model.submit { if (profileId == p.id) setRule(it) } }
            })
            model.state.rules.filter { it.text("profileID") == p.id }.forEach { rule: JSONObject ->
                val host = rule.optJSONObject("pattern")?.optJSONObject("host")?.text("_0") ?: return@forEach
                add(Action(host) {
                    confirm("ルールを削除しますか？", host) { model.submit { remove("rule", rule.getString("id")) } }
                })
            }
        })
    }

    fun close() {
        current?.dismiss()
        current = null
        choiceDialog?.dismiss()
        choiceDialog = null
        choiceId = null
    }
}
