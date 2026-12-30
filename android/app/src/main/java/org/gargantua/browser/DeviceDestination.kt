package org.gargantua.browser

import android.app.AlertDialog
import android.graphics.Typeface
import android.view.View
import android.view.ViewGroup
import android.widget.ArrayAdapter
import android.widget.Button
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.ListView
import android.widget.TextView
import androidx.lifecycle.lifecycleScope
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlin.math.roundToInt

internal fun LocalItem.copyName(): String {
    val dot = if (directory) -1 else name.lastIndexOf('.')
    return if (dot <= 0) "$name のコピー" else name.take(dot) + " のコピー" + name.substring(dot)
}

/** Navigate writable grants of the same PC, without changing the browser tab. */
internal class DeviceDestination(
    private val owner: BrowserActivity, private val target: LocalPath, private val copy: Boolean,
    private val active: () -> Boolean, private val commit: (DeviceChange) -> Unit
) {
    private data class Location(val share: String? = null, val label: String = "", val parts: List<String> = emptyList())
    private val device = checkNotNull(target.device)
    private val source = Location(device.share, device.label, target.parts.drop(1).dropLast(1).map { it.name })
    private var place = if (owner.model.files.writable) source else Location()
    private val sameFolder get() = source.share == place.share && source.parts == place.parts
    private var loading: Job? = null
    private var suggested = ""
    private val name = EditText(owner).apply { setSingleLine(); isSaveEnabled = false; hint = "名前" }
    private val path = TextView(owner).apply { setTypeface(typeface, Typeface.BOLD); maxLines = 3 }
    private val up = Button(owner).apply { text = "↑ 上の階層へ" }
    private val status = TextView(owner)
    private val folders = ListView(owner)
    private fun dp(value: Int) = (owner.resources.displayMetrics.density * value).roundToInt()

    fun show(): AlertDialog {
        val form = LinearLayout(owner).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(20), dp(10), dp(20), dp(4))
            addView(name)
            if (copy && target.item.directory) addView(TextView(owner).apply {
                text = "共有で表示できるファイルとフォルダをコピーします。"
            })
            addView(up)
            addView(path)
            addView(status)
            addView(folders, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, dp(200)))
        }
        val dialog = AlertDialog.Builder(owner)
            .setTitle(if (copy) "コピー先を選択" else "移動先を選択")
            .setView(form)
            .setNegativeButton("キャンセル", null)
            .setPositiveButton(if (copy) "コピー" else "移動", null)
            .setOnDismissListener { loading?.cancel() }.show()
        dialog.getButton(AlertDialog.BUTTON_POSITIVE).setOnClickListener {
            val share = place.share ?: return@setOnClickListener
            val filename = try { deviceName(name.text.toString()) }
                catch (error: CloudIssue) { name.error = error.message; return@setOnClickListener }
            if (sameFolder && filename == target.item.name) {
                name.error = "別の名前かフォルダを選んでください。"
                return@setOnClickListener
            }
            if (active()) commit(if (copy) DeviceChange.Copy(share, place.parts + filename)
                else DeviceChange.Move(share, place.parts + filename))
        }
        up.setOnClickListener { load(dialog, if (place.parts.isEmpty()) Location() else place.copy(parts = place.parts.dropLast(1))) }
        load(dialog, place)
        return dialog
    }

    private fun load(dialog: AlertDialog, destination: Location) {
        loading?.cancel()
        place = destination
        val button = dialog.getButton(AlertDialog.BUTTON_POSITIVE)
        button.isEnabled = false
        if (name.text.toString() == suggested) {
            suggested = if (copy && sameFolder) target.item.copyName() else target.item.name
            name.setText(suggested)
        }
        up.visibility = if (place.share == null) View.GONE else View.VISIBLE
        path.text = if (place.share == null) "書き込み可能な共有フォルダ" else (listOf(place.label) + place.parts).joinToString(" / ")
        folders.adapter = null
        status.text = "読み込み中…"
        status.setOnClickListener(null)
        loading = owner.lifecycleScope.launch {
            try {
                val result = owner.model.cloud.deviceClient.fetch(device.peer, destination.share, destination.parts)
                result.download?.let { it.file.delete(); throw CloudIssue("フォルダが変更されました。") }
                if (!active() || !dialog.isShowing || place != destination) return@launch
                val options = result.entries.mapNotNull { row ->
                    val label = row.getString("name")
                    when {
                        !row.getBoolean("directory") -> null
                        destination.share == null -> if (row.optBoolean("writable"))
                            Location(row.getString("share"), label) else null
                        target.item.directory && destination.share == device.share &&
                            destination.parts + label == source.parts + target.item.name -> null
                        else -> destination.copy(parts = destination.parts + label)
                    }
                }
                button.isEnabled = destination.share != null
                status.text = when {
                    options.isNotEmpty() -> ""
                    destination.share == null -> "この PC に書き込み可能な共有フォルダがありません。"
                    else -> "下位フォルダはありません。"
                }
                folders.adapter = ArrayAdapter(owner, android.R.layout.simple_list_item_1,
                    options.map { it.parts.lastOrNull() ?: it.label })
                folders.setOnItemClickListener { _, _, index, _ -> load(dialog, options[index]) }
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (error: Exception) {
                val reason = (error as? CloudIssue)?.message ?: "読み込めません。"
                status.text = owner.getString(R.string.load_failed, reason)
                status.setOnClickListener { load(dialog, destination) }
            }
        }
    }
}
