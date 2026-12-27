package org.gargantua.browser

import android.app.AlertDialog
import android.graphics.Typeface
import android.text.InputType
import android.text.format.DateUtils
import android.view.Gravity
import android.view.View
import android.view.WindowManager
import android.widget.Button
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import org.json.JSONObject

/** Native settings only. No browser content or JavaScript can invoke these
 * actions, select a destination, read engine-independent data or see a key. */
internal class CloudPanel(private val owner: BrowserActivity, private val model: BrowserModel) {
    private val sync get() = model.cloud
    private var dialog: AlertDialog? = null
    private var secondary: AlertDialog? = null
    private var rows: LinearLayout? = null
    private fun dp(n: Int) = (n * owner.resources.displayMetrics.density).toInt()
    private fun column() = LinearLayout(owner).apply {
        orientation = LinearLayout.VERTICAL
        setPadding(dp(18), dp(6), dp(18), dp(8))
    }
    private fun LinearLayout.caption(value: String, header: Boolean = false) {
        addView(TextView(owner).apply {
            text = value
            textSize = if (header) 16f else 14f
            if (header) setTypeface(typeface, Typeface.BOLD)
            setPadding(dp(4), dp(if (header) 14 else 5), dp(4), dp(5))
        })
    }
    private fun LinearLayout.action(title: String, run: () -> Unit) {
        addView(Button(owner, null, android.R.attr.borderlessButtonStyle).apply {
            text = title
            isAllCaps = false
            gravity = Gravity.CENTER_VERTICAL or Gravity.START
            setOnClickListener { run() }
        })
    }

    fun show() {
        if (!model.ready || model.profile.privateMode || owner.isFinishing || owner.isDestroyed) return
        if (dialog?.isShowing == true) { refresh(); return }
        val content = column()
        rows = content
        dialog = AlertDialog.Builder(owner).setTitle("クラウド同期")
            .setView(ScrollView(owner).apply { addView(content) })
            .setPositiveButton("閉じる", null)
            .setOnDismissListener { close() }.show()
        sync.onStatus = { refresh() }
        refresh()
    }

    fun close() {
        rows = null
        sync.onStatus = null
        secondary?.dismiss()
        secondary = null
        dialog?.setOnDismissListener(null)
        dialog?.dismiss()
        dialog = null
    }

    private fun refresh() {
        if (!model.ready || model.profile.privateMode) { close(); return }
        val options = sync.options
        rows?.apply {
            removeAllViews()
            action(if (options.enabled) "同期をオフにする" else "同期をオンにする") {
                if (options.enabled) model.submit { cloud.enable(false) }
                else confirm("選んだ同期先と統合しますか？",
                    "通常のプロフィールと選んだ項目を暗号化して送信します。ほかの端末に参加する場合は、先に同じキーを設定してください。",
                    "同期をオンにする") { model.submit { cloud.enable(true) } }
            }
            if (sync.running) caption("同期中…")
            else if (options.enabled) action("今すぐ同期") { sync.synchronize() }
            sync.error?.let { caption(it) }
            caption("同期先", true)
            for (target in options.targets) {
                caption(target.label, true)
                sync.failures[target.id]?.let { caption(it) }
                if (target.completed > 0) caption("前回の同期 " + DateUtils.formatDateTime(owner, target.completed,
                    DateUtils.FORMAT_SHOW_DATE or DateUtils.FORMAT_SHOW_TIME))
                action("この同期先を外す") {
                    confirm("同期先を外しますか？", "暗号化したファイルは同期先に残ります。", "外す") {
                        model.submit { cloud.remove(target) }
                    }
                }
            }
            action("＋  同期フォルダを選択") { owner.chooseCloudFolder() }
            action("＋  WebDAV を追加") { addServer() }
            caption("フォルダ選択に対応するサービスか、HTTPS の WebDAV を使えます。追加した同期先には同じデータを保存します。")
            caption("同期する項目", true)
            action(syncCategories.filterKeys { it in options.sections }.values.joinToString("、").ifEmpty { "項目を選択" }) {
                val keys = syncCategories.keys.toList()
                val checked = BooleanArray(keys.size) { keys[it] in options.sections }
                secondary = AlertDialog.Builder(owner).setTitle("同期する項目")
                    .setMultiChoiceItems(syncCategories.values.toTypedArray(), checked) { _, index, yes -> checked[index] = yes }
                    .setNegativeButton("キャンセル", null)
                    .setPositiveButton("保存") { _, _ ->
                        model.submit { cloud.sections(keys.filterIndexed { i, _ -> checked[i] }.toSet()) }
                    }.show()
            }
            caption("通常のプロフィール名と外観は常に同期します。プライベート閲覧、Cookie、パスワード、権限は含みません。")
            action("端末名  ·  " + options.name) {
                val name = input("端末名").apply { setText(options.name) }
                edit("この端末の名前", name) { model.submit { cloud.name(name.text.toString()) } }
            }
            caption("端末の追加と復元", true)
            if (options.key != null) action("同期キーを表示") {
                val field = TextView(owner).apply {
                    typeface = Typeface.MONOSPACE
                    setTextIsSelectable(true)
                    text = options.key
                    setPadding(dp(20), dp(12), dp(20), dp(12))
                }
                secondary = AlertDialog.Builder(owner).setTitle("同期キー")
                    .setMessage("このキーは他人に渡さず、安全な場所に保管してください。")
                    .setView(field).setPositiveButton("閉じる", null).create().apply {
                        window?.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
                        show()
                    }
            }
            if (!options.enabled) action("別の端末のキーを入力") {
                val field = input("G1-…", secret = true)
                edit("別の端末の同期キー", field) {
                    val key = field.text.toString()
                    if (options.key == null) model.submit { cloud.pair(key) }
                    else confirm("同期キーを切り替えますか？", "元のキーを先に保管してください。この端末のデータは残ります。",
                        "切り替える") { model.submit { cloud.pair(key) } }
                }
            }
            caption("最初の端末では同期をオンにするとキーが作成されます。ほかの端末に参加するときは同期をオフにしてキーを入力してください。")
            if (options.enabled) renderLibrary()
        }
    }

    private fun LinearLayout.renderLibrary() {
        val profiles = model.state.profiles.filterNot { it.privateMode }.associateBy { it.id }
        if ("tabs" in sync.options.sections) {
            caption("ほかの端末のタブ", true)
            val groups = sync.library.optJSONArray("groups")?.objects().orEmpty()
            if (groups.isEmpty()) caption("共有中のタブはありません。")
            for (group in groups) {
                val p = profiles[group.getString("profileId")] ?: continue
                val tabs = group.getJSONArray("tabs").objects()
                val label = group.getString("deviceName") + "  ·  " + model.state.displayName(p)
                action("$label（${tabs.size}）") {
                    val labels = tabs.map {
                        val selected = if (it.getBoolean("selected")) "●  " else ""
                        selected + it.getString("title").take(60) + "\n" + it.getString("url").take(130)
                    }
                    secondary = AlertDialog.Builder(owner).setTitle(label)
                        .setItems(labels.toTypedArray()) { _, index ->
                            close()
                            model.submit { openInProfile(p.id, tabs[index].getString("url")) }
                        }.setNegativeButton("閉じる", null).show()
                }
            }
        }
        if ("home" in sync.options.sections) {
            caption("カスタムホーム", true)
            val homes = sync.library.optJSONArray("homes")?.objects().orEmpty()
            if (homes.isEmpty()) caption("同期されたホームはありません。")
            for (home in homes) {
                val p = profiles[home.getString("profileId")] ?: continue
                val name = home.getString("name")
                action("${model.state.displayName(p)}  ·  $name（${home.getInt("count")} ファイル）") {
                    applyHome(p.id, home)
                }
            }
        }
        val retired = sync.library.optJSONArray("retiredProfiles") ?: return
        for (i in 0 until retired.length()) {
            profiles[retired.getString(i)]?.let { caption(model.state.displayName(it) + " は他の端末で削除されたため、この端末にのみ保持します。") }
        }
    }

    private fun applyHome(profile: String, home: JSONObject) {
        confirm("ホームを適用しますか？", "信頼する端末のファイルだけを適用してください。HTML と画像、スタイルを表示し、スクリプトと外部通信は無効にします。",
            "適用") { model.submit { applyHome(profile, home) } }
    }

    private fun input(label: String, secret: Boolean = false) = EditText(owner).apply {
        hint = label
        isSingleLine = true
        importantForAutofill = View.IMPORTANT_FOR_AUTOFILL_NO_EXCLUDE_DESCENDANTS
        inputType = InputType.TYPE_CLASS_TEXT or (if (secret) InputType.TYPE_TEXT_VARIATION_PASSWORD else InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS)
    }
    private fun addServer() {
        val url = input("https://example.org/dav/Gargantua/")
        val username = input("ユーザー名")
        val password = input("アプリパスワード", secret = true)
        val form = column().apply {
            caption("作成済みの専用フォルダの URL を指定してください。")
            addView(url)
            addView(username)
            addView(password)
        }
        edit("WebDAV を追加", form) {
            model.submit { cloud.addDAV(url.text.toString(), username.text.toString(), password.text.toString()) }
        }
    }

    private fun confirm(title: String, message: String, label: String, run: () -> Unit) {
        secondary = AlertDialog.Builder(owner).setTitle(title).setMessage(message)
            .setNegativeButton("キャンセル", null).setPositiveButton(label) { _, _ -> run() }.show()
    }
    private fun edit(title: String, form: View, save: () -> Unit) {
        secondary = AlertDialog.Builder(owner).setTitle(title).setView(ScrollView(owner).apply { addView(form) })
            .setNegativeButton("キャンセル", null).setPositiveButton("保存") { _, _ -> save() }
            .create().apply {
                window?.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
                show()
            }
    }
}
