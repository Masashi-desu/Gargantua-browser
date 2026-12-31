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
    private var awaitingCamera = false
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
        awaitingCamera = false
        rows = null
        sync.onStatus = null
        secondary?.dismiss()
        secondary = null
        dialog?.setOnDismissListener(null)
        dialog?.dismiss()
        dialog = null
        owner.renderAgents()
    }

    private fun refresh() {
        if (!model.ready || model.profile.privateMode) { close(); return }
        val options = sync.options
        rows?.apply {
            removeAllViews()
            action(if (options.enabled) "同期をオフにする" else "同期をオンにする") {
                if (options.enabled) model.submit { cloud.enable(false) }
                else confirm("選んだ同期先と統合しますか？",
                    "PC で承認後、通常のプロフィールと選んだ項目を暗号化して同期します。",
                    "同期をオンにする") { model.submit { cloud.enable(true) } }
            }
            if (sync.running) caption("同期中…")
            else if (options.enabled) action("今すぐ同期") { sync.synchronize() }
            sync.error?.let { caption(it) }
            caption("この端末の登録", true)
            sync.registration?.let { state ->
                when (state.status) {
                    CloudRegistration.Status.REJECTED -> caption("PC で登録申請が拒否されました。新しい QRコードで申請し直してください。")
                    CloudRegistration.Status.REVOKED -> caption("PC でこの端末のキーが削除されました。再登録には新しい QRコードが必要です。")
                    CloudRegistration.Status.EXPIRED -> caption("登録期限が切れました。同期をオフにして新しい QRコードを読み取ってください。")
                    CloudRegistration.Status.APPROVED -> caption("承認済み　" + state.code)
                    CloudRegistration.Status.PENDING -> {
                        caption("登録確認コード　" + state.code, true)
                        caption(if (options.enabled) "PC の「クラウド同期」で確認コードが一致したら承認してください。"
                            else "同じ同期先を選んで同期をオンにし、PC で承認してください。")
                    }
                }
            }
            if (!options.enabled) {
                action("QRコードを読み取る") { requestScan() }
                action("PC の登録コードを入力") {
                    val field = input("登録コード", secret = true)
                    edit("PC の登録コード", field) {
                        val key = field.text.toString()
                        field.text.clear()
                        if (options.key == null) registerKey(key)
                        else confirmReplacement(key)
                    }
                }
            }
            if (!options.enabled) caption("登録には PC が必要です。PC の「クラウド同期」で QRコードを表示してください。")
            if (options.enabled) {
                caption("外部操作（ファイル・エージェント）", true)
                caption("LAN または接続済みの VPN で PC のファイルを開きます。端末名と公開鍵などを暗号化して同期します。")
                if (sync.devices.enabled) {
                    caption("外部操作の確認コード　" + sync.devices.code)
                    caption("PC でコードを照合し、「自分の端末として登録」を選ぶとファイルの読み書きと PC で有効なエージェントハーネスの操作ができます。一時共有はファイルのみです。")
                    action("ほかの端末のファイル") { close(); owner.deviceFolders() }
                    action("外部操作をオフにする") { model.submit { cloud.fileSharing(false) } }
                } else action("外部操作をオンにする") { model.submit { cloud.fileSharing(true) } }
                sync.deviceIssue?.let { caption(it) }
            }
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
            if (options.enabled) renderLibrary()
        }
    }

    private fun canScan() = dialog?.isShowing == true && model.ready && !model.profile.privateMode &&
        !owner.isFinishing && !owner.isDestroyed && !sync.options.enabled

    private fun requestScan() {
        if (!canScan() || awaitingCamera) return
        awaitingCamera = true
        owner.requestSyncCamera()
    }

    fun cameraPermission(allowed: Boolean) {
        if (!awaitingCamera) return
        awaitingCamera = false
        if (!canScan()) return
        if (!allowed) {
            cameraUnavailable("「設定」で Gargantua のカメラへのアクセスを許可するか、PC の登録コードを手入力してください。")
            return
        }
        secondary = SyncKeyCamera(owner).show { value ->
            if (canScan()) {
                if (value == null) cameraUnavailable("カメラの状態を確認するか、PC の登録コードを手入力してください。")
                else checkScannedKey(value)
            }
        }
    }

    private fun cameraUnavailable(message: String) {
        secondary = AlertDialog.Builder(owner).setTitle("カメラを使用できません")
            .setMessage(message).setPositiveButton("閉じる", null).show()
    }

    private fun checkScannedKey(value: String) {
        val panel = dialog
        model.submit {
            val valid = cloud.validScannedKey(value)
            if (!canScan() || panel !== dialog || screen !== owner || secondary?.isShowing == true) return@submit
            if (!valid) {
                confirm("登録コードを確認できません", "PC の Gargantua で表示した QRコードを 1 つだけ映してください。",
                    "もう一度読み取る") { requestScan() }
            } else if (cloud.options.key != null) confirmReplacement(value)
            else confirm("登録コードを読み取りました", "ご自身の PC に表示したコードであることを確認してください。同じ同期先で同期をオンにし、PC で確認コードを照合して承認してください。",
                "この端末を登録") { registerKey(value) }
        }
    }

    private fun confirmReplacement(key: String) {
        confirm("同期キーを切り替えますか？", "この端末の以前のキーを置き換えます。以前の登録を解除するには、その PC でキーを削除してください。",
            "切り替える") { registerKey(key) }
    }

    private fun registerKey(key: String) {
        if (!canScan()) return
        model.submit {
            cloud.pair(key)
            screen?.notice("同じ同期先で同期をオンにし、PC で登録を承認してください。")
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
            .setNegativeButton("キャンセル", null).setPositiveButton(label) { _, _ -> run() }
            .setOnDismissListener { if (secondary === it) secondary = null }.show()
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
