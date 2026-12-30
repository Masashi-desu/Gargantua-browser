package org.gargantua.browser

import android.app.AlertDialog
import android.content.ContentResolver
import android.net.Uri
import android.provider.OpenableColumns
import android.text.InputType
import android.text.format.Formatter
import android.view.ContextMenu
import android.widget.EditText
import android.widget.LinearLayout
import androidx.activity.result.contract.ActivityResultContracts
import androidx.lifecycle.lifecycleScope
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/** Only the current native tab may initiate file operations. Neither Gecko
 * nor a document provider can choose the remote peer or grant. */
internal class DeviceCommands(private val owner: BrowserActivity) {
    private val model get() = owner.model
    private val files get() = model.files
    private val client get() = model.cloud.deviceClient
    private var selection: LocalPath? = null
    private data class PendingSave(val path: LocalPath, val data: DeviceExport)
    private var pendingSave: PendingSave? = null
    private var work: Job? = null
    private var prompt: AlertDialog? = null
    private var progress: AlertDialog? = null

    private val save = owner.registerForActivityResult(ActivityResultContracts.CreateDocument("application/octet-stream")) {
        finishSave(it)
    }
    private val saveFolder = owner.registerForActivityResult(ActivityResultContracts.OpenDocumentTree()) { finishSave(it) }

    private fun finishSave(uri: Uri?) {
        val pending = pendingSave ?: return
        pendingSave = null
        if (uri == null || uri.scheme != ContentResolver.SCHEME_CONTENT || !active(pending.path)) {
            discard(pending.data)
            return
        }
        task(pending.path, "端末に保存中…") {
            try {
                withContext(Dispatchers.IO) { pending.data.save(owner.contentResolver, uri) }
                owner.notice("端末に保存しました。")
            } finally { discard(pending.data) }
        }
    }

    private fun discard(data: DeviceExport) {
        owner.lifecycleScope.launch(Dispatchers.IO) { data.close() }
    }

    private fun export(path: LocalPath, target: LocalPath, version: String?) {
        val device = target.device ?: return
        val preview = files.download?.takeIf { path == target && it.version == version }
        task(path, "端末への保存を準備中…") { update ->
            var data: DeviceExport? = null
            try {
                if (preview != null) data = DeviceExport.preview(preview)
                else withContext(Dispatchers.IO) {
                    data = client.export(device, target.parts.drop(1).map { it.name }, version, target.item.directory, update)
                }
                if (!active(path)) return@task
                pendingSave = PendingSave(path, checkNotNull(data))
                if (target.item.directory) saveFolder.launch(null) else save.launch(target.item.name)
                data = null
            } finally {
                data?.let { pendingSave = null; discard(it) }
            }
        }
    }

    private val pick = owner.registerForActivityResult(ActivityResultContracts.OpenDocument()) { uri ->
        val path = selection
        selection = null
        if (path != null && uri?.scheme == ContentResolver.SCHEME_CONTENT && canWrite(path)) {
            val version = files.download?.version
            if (version == null) upload(path, uri, null)
            else prompt = AlertDialog.Builder(owner)
                .setTitle("PC のファイルを置き換えますか？")
                .setMessage("「" + path.item.name + "」を選択したファイルの内容で上書きします。")
                .setNegativeButton("キャンセル", null)
                .setPositiveButton("置き換える") { _, _ -> upload(path, uri, version) }.show()
        }
    }

    private fun active(path: LocalPath) = path === files.path && path.device != null &&
        model.cloud.devices.enabled && model.ready && !model.profile.privateMode

    private fun canWrite(path: LocalPath) = active(path) && files.writable

    fun addTo(menu: ContextMenu, path: LocalPath, target: LocalPath) {
        val copy = files.download
        val content = files.content
        val opened = path == target
        if (!active(path) || files.version == null) return
        if (target.parent != null && (opened || target.parent == path)) {
            val version = if (opened) files.version else target.item.version
            fun valid() = active(path) && files.content === content && work?.isActive != true
            fun command(label: String, run: () -> Unit) {
                menu.add(label).setOnMenuItemClickListener { if (valid()) run(); true }
            }
            command("端末に保存…") { export(path, target, version) }
            if (version != null) {
                fun destination(copying: Boolean) {
                    prompt = DeviceDestination(owner, target, copying, ::valid) { operation ->
                        if (valid()) change(path, target, version, operation)
                    }.show()
                }
                command("コピー…") { destination(true) }
                if (canWrite(path)) {
                    command("移動…") { destination(false) }
                    command("名前を変更…") { rename(path, target, version) }
                    command("PC のゴミ箱に移動…") {
                        val contents = if (target.item.directory) "とその中身" else ""
                        prompt = AlertDialog.Builder(owner)
                            .setTitle("PC のゴミ箱に移動しますか？")
                            .setMessage(checkNotNull(path.device).label + " の「" + target.item.name + "」" + contents +
                                "を PC のゴミ箱へ移動します。")
                            .setNegativeButton("キャンセル", null)
                            .setPositiveButton("ゴミ箱に移動") { _, _ ->
                                if (valid()) change(path, target, version, DeviceChange.Trash)
                            }.show()
                    }
                }
            }
        }
        if (!opened) return
        if (!canWrite(path)) {
            if (content is LocalContent.Directory) menu.add("読み取り専用").isEnabled = false
            return
        }
        if (content is LocalContent.Directory || copy != null) {
            menu.add(if (copy == null) "ファイルを追加…" else "ファイルを置き換える…").setOnMenuItemClickListener {
                if (canWrite(path)) {
                    selection = path
                    pick.launch(arrayOf("*/*"))
                }
                true
            }
        }
        if (content is LocalContent.Directory) {
            menu.add("新規フォルダ").setOnMenuItemClickListener { editor(path, true); true }
            menu.add("新規テキスト").setOnMenuItemClickListener { editor(path, false); true }
        } else if (content is LocalContent.Text && copy != null) {
            menu.add(if (content.page == null) "テキストを編集" else "このページを編集").setOnMenuItemClickListener {
                if (files.content === content && files.download === copy) editor(path, false, content, copy.version)
                true
            }
        }
    }

    private fun upload(path: LocalPath, uri: Uri, version: String?) = perform(path) { device, parts, update ->
        val resolver = owner.contentResolver
        var name: String? = null
        var size: Long? = null
        resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use { cursor ->
            if (cursor.moveToFirst()) {
                val label = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                val length = cursor.getColumnIndex(OpenableColumns.SIZE)
                if (label >= 0) name = cursor.getString(label)
                if (length >= 0 && !cursor.isNull(length)) size = cursor.getLong(length).takeIf { it >= 0 }
            }
        }
        val target = if (version == null) parts + deviceName(name.orEmpty()) else parts
        checkNotNull(resolver.openInputStream(uri)).use { client.upload(device, target, version, it, size, update) }
    }

    private fun editor(path: LocalPath, folder: Boolean, original: LocalContent.Text? = null, version: String? = null) {
        if (!canWrite(path)) return
        val name = EditText(owner).apply {
            hint = if (folder) "フォルダ名" else "ファイル名（例 メモ.txt）"
            setSingleLine()
            isSaveEnabled = false
        }
        val body = EditText(owner).apply {
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_MULTI_LINE or InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS
            minLines = 4
            maxLines = 12
            isSaveEnabled = false
            setText(original?.value.orEmpty())
        }
        val form = LinearLayout(owner).apply {
            orientation = LinearLayout.VERTICAL
            if (version == null) addView(name)
            if (!folder) addView(body)
        }
        val page = original?.page
        val edit = AlertDialog.Builder(owner).setView(form)
            .apply {
                if (page != null) setMessage("${page.index + 1} / ${page.count} ページを編集中です。ほかのページはそのまま保存します。")
            }
            .setTitle(if (version != null) path.item.name else if (folder) "新規フォルダ" else "新規テキスト")
            .setNegativeButton("キャンセル", null)
            .setPositiveButton(if (version == null) "作成" else "上書き保存", null).show()
        prompt = edit
        edit.getButton(AlertDialog.BUTTON_POSITIVE).setOnClickListener {
            val filename = name.text.toString()
            val text = body.text.toString()
            if (original != null && original !== files.content) return@setOnClickListener
            perform(path, page?.index ?: 0) { device, parts, update ->
                val target = if (version == null) parts + deviceName(filename) else parts
                if (folder) client.createFolder(device, target)
                else {
                    val bytes = text.toByteArray()
                    if (page != null) page.Edited(bytes).use {
                        client.upload(device, target, version, it, it.length, update)
                    } else bytes.inputStream().use {
                        client.upload(device, target, version, it, bytes.size.toLong(), update)
                    }
                }
            }
        }
    }

    private fun rename(path: LocalPath, target: LocalPath, version: String) {
        val input = EditText(owner).apply {
            setSingleLine()
            isSaveEnabled = false
            setText(target.item.name)
            val dot = target.item.name.lastIndexOf('.')
            setSelection(0, if (!target.item.directory && dot > 0) dot else text.length)
        }
        val edit = AlertDialog.Builder(owner).setTitle("名前を変更").setView(input)
            .setNegativeButton("キャンセル", null).setPositiveButton("変更", null).show()
        prompt = edit
        edit.getButton(AlertDialog.BUTTON_POSITIVE).setOnClickListener {
            val next = try { deviceName(input.text.toString()) }
                catch (error: CloudIssue) { input.error = error.message; return@setOnClickListener }
            if (next == target.item.name) edit.dismiss()
            else change(path, target, version, DeviceChange.Rename(next))
        }
    }

    private fun change(path: LocalPath, target: LocalPath, version: String, change: DeviceChange) {
        val device = target.device ?: return
        if (target.parent == null) return
        if (change !is DeviceChange.Copy && !canWrite(path)) return
        task(path, "PC で処理中…") {
            client.change(device, target.parts.drop(1).map { it.name }, version, change)
            prompt?.dismiss()
            if (!active(path)) return@task
            when (change) {
                is DeviceChange.Copy -> if (path != target) files.load()
                is DeviceChange.Rename -> files.itemChanged(target, change.name)
                else -> files.itemChanged(target)
            }
            owner.notice(when (change) {
                is DeviceChange.Copy -> "コピーしました。"
                is DeviceChange.Move -> "移動しました。"
                is DeviceChange.Rename -> "名前を変更しました。"
                DeviceChange.Trash -> "PC のゴミ箱に移動しました。"
            })
        }
    }

    private fun perform(path: LocalPath, textIndex: Long = 0, send: suspend (DeviceFolder, List<String>, TransferProgress) -> Unit) {
        val device = path.device ?: return
        if (!canWrite(path)) return
        task(path, "PC に保存中…") { update ->
            withContext(Dispatchers.IO) {
                currentCoroutineContext().ensureActive()
                send(device, path.parts.drop(1).map { it.name }, update)
            }
            prompt?.dismiss()
            if (files.path === path) files.load(textIndex)
            owner.notice("PC に保存しました。")
        }
    }

    private fun task(path: LocalPath, title: String, run: suspend (TransferProgress) -> Unit) {
        if (!active(path) || work?.isActive == true) return
        val dialog = AlertDialog.Builder(owner).setTitle(title).setMessage(path.item.name)
            .setNegativeButton("キャンセル") { _, _ -> work?.cancel() }
            .setOnCancelListener { work?.cancel() }.show()
        progress = dialog
        work = owner.lifecycleScope.launch {
            try {
                run { bytes, total ->
                    withContext(Dispatchers.Main.immediate) {
                        if (!active(path)) throw CancellationException()
                        val amount = Formatter.formatFileSize(owner, bytes)
                        dialog.setMessage(if (total == null) amount else "$amount / " + Formatter.formatFileSize(owner, total))
                    }
                }
            } catch (cancelled: CancellationException) {
                if (!owner.isFinishing && !owner.isDestroyed) owner.notice("中止しました。保存先を再読み込みして確認できます。")
            } catch (issue: CloudIssue) { owner.notice(issue.message ?: "操作できません。") }
            catch (_: Exception) { owner.notice("ファイルの権限と空き容量を確認してください。") }
            finally {
                dialog.dismiss()
                progress = null
            }
        }
    }

    fun close() {
        work?.cancel()
        pendingSave?.data?.close()
        pendingSave = null
        prompt?.dismiss()
        progress?.dismiss()
    }
}
