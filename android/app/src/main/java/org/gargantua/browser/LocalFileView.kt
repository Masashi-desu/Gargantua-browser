package org.gargantua.browser

import android.app.AlertDialog
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Intent
import android.graphics.Typeface
import android.os.PersistableBundle
import android.text.InputType
import android.text.TextUtils
import android.text.format.Formatter
import android.view.ContextMenu
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.view.ViewGroup.LayoutParams.MATCH_PARENT
import android.view.ViewGroup.LayoutParams.WRAP_CONTENT
import android.widget.BaseAdapter
import android.widget.EditText
import android.widget.HorizontalScrollView
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.LinearLayout.LayoutParams
import android.widget.LinearLayout.VERTICAL
import android.widget.ListView
import android.widget.ProgressBar
import android.widget.ScrollView
import android.widget.TextView
import androidx.core.content.FileProvider
import androidx.core.view.isVisible
import java.io.File
import kotlin.math.roundToInt

/** Native list and preview, independent of the tab's hidden GeckoView. */
internal class LocalFileView(private val owner: BrowserActivity) {
    private val model get() = owner.model
    private val ink = owner.getColor(R.color.text)
    private val muted = owner.getColor(R.color.muted)
    private val surface = owner.getColor(R.color.surface)
    private val accent get() = owner.getColor(if (model.profile.privateMode) R.color.private_accent else R.color.accent)
    private fun dp(n: Int) = (n * owner.resources.displayMetrics.density).roundToInt()
    private var current: LocalPath? = null
    private var content: LocalContent? = null
    private var showHidden = false
    private var progressText: TextView? = null

    fun updateProgress() {
        val (bytes, size) = model.files.progress ?: return
        val amount = Formatter.formatFileSize(owner, bytes)
        progressText?.text = if (size == null) amount else "$amount / " + Formatter.formatFileSize(owner, size)
    }

    val view = LinearLayout(owner).apply {
        orientation = VERTICAL
        isVisible = false
        setBackgroundColor(surface)
        isSaveFromParentEnabled = false
    }

    fun render() {
        val path = model.files.path
        if (current == path && content === model.files.content && showHidden == model.showsHidden) return
        current = path
        content = model.files.content
        showHidden = model.showsHidden
        progressText = null
        view.removeAllViews()
        view.isVisible = path != null
        if (path == null) return
        var count: Int? = null
        val body = when (val result = content) {
            null -> LinearLayout(owner).apply {
                gravity = Gravity.CENTER
                orientation = VERTICAL
                addView(ProgressBar(owner), LayoutParams(dp(40), dp(40)))
                if (path.device != null) {
                    progressText = label("受信中…", 14f, muted).apply { minHeight = dp(44) }
                    addView(progressText)
                    updateProgress()
                    addView(label("キャンセル", 16f, accent).apply {
                        minHeight = dp(48)
                        setOnClickListener { model.files.cancelDownload() }
                    })
                }
            }
            is LocalContent.Directory -> {
                val items = if (showHidden) result.entries else result.entries.filterNot { it.hidden }
                count = items.size
                if (items.isNotEmpty()) listing(path, items)
                else message(if (result.entries.isEmpty()) "このフォルダは空です" else "隠しファイルのみです", true)
            }
            is LocalContent.Text -> if (result.value.isEmpty()) message("空のファイルです")
                else ScrollView(owner).apply {
                    addView(label(result.value, 15f).apply {
                        typeface = Typeface.MONOSPACE
                        setTextIsSelectable(true)
                        setPadding(dp(16), dp(16), dp(16), dp(16))
                    })
                }
            is LocalContent.Picture -> ImageView(owner).apply {
                setImageBitmap(result.bitmap)
                contentDescription = path.item.name
                scaleType = ImageView.ScaleType.FIT_CENTER
            }
            LocalContent.Unsupported -> message(if (path.device != null)
                "プレビューできません。下のパスを長押しすると、端末に保存できます。"
                else "プレビューできません。下のパスを長押しすると、ほかのアプリで開けます。")
            is LocalContent.Unavailable -> message(result.message, true)
        }
        if (body !is ListView) body.setOnCreateContextMenuListener { menu, _, _ -> actions(menu, path, false) }
        view.addView(body, LayoutParams(MATCH_PARENT, 0, 1f))
        (content as? LocalContent.Text)?.page?.let { page ->
            view.addView(textNavigation(page), LayoutParams(MATCH_PARENT, WRAP_CONTENT))
        }
        view.addView(View(owner).apply { setBackgroundColor(owner.getColor(R.color.page)) }, LayoutParams(MATCH_PARENT, dp(1)))
        view.addView(footer(path, count), LayoutParams(MATCH_PARENT, WRAP_CONTENT))
    }

    private fun label(value: String, size: Float, tint: Int = ink) = TextView(owner).apply {
        text = value
        textSize = size
        setTextColor(tint)
        gravity = Gravity.CENTER_VERTICAL
    }

    private fun textNavigation(page: DeviceTextPage) = LinearLayout(owner).apply {
        gravity = Gravity.CENTER
        fun button(title: String, description: String, enabled: Boolean = true, action: () -> Unit) {
            addView(label(title, 16f, if (enabled) accent else muted).apply {
                minWidth = dp(48)
                minHeight = dp(48)
                gravity = Gravity.CENTER
                setPadding(dp(10), 0, dp(10), 0)
                contentDescription = description
                isEnabled = enabled
                if (enabled) setOnClickListener { action() }
            })
        }
        button("〈", "前のページ", page.index > 0) { model.files.readTextPage(page.index - 1) }
        val position = "${page.index + 1} / ${page.count}"
        button(position, "$position ページを指定して移動") {
            val field = EditText(owner).apply {
                inputType = InputType.TYPE_CLASS_NUMBER
                hint = "1 〜 ${page.count}"
                isSaveEnabled = false
            }
            AlertDialog.Builder(owner).setTitle("ページを指定").setView(field)
                .setNegativeButton("キャンセル", null)
                .setPositiveButton("移動") { _, _ ->
                    val value = field.text.toString().toLongOrNull() ?: 0
                    if ((model.files.content as? LocalContent.Text)?.page === page && value in 1..page.count) {
                        model.files.readTextPage(value - 1)
                    }
                }.show()
        }
        button("〉", "次のページ", page.index + 1 < page.count) { model.files.readTextPage(page.index + 1) }
    }

    private fun message(value: String, choose: Boolean = false) = LinearLayout(owner).apply {
        gravity = Gravity.CENTER
        orientation = VERTICAL
        setPadding(dp(24), 0, dp(24), 0)
        addView(label(value, 16f, muted).apply { gravity = Gravity.CENTER })
        if (choose) addView(label(if (current?.device == null) "フォルダを開く" else "ほかの端末のファイル", 16f, accent).apply {
            minHeight = dp(48)
            setOnClickListener { if (current?.device == null) owner.chooseLocalFolder() else owner.deviceFolders() }
        })
    }

    private fun listing(path: LocalPath, rows: List<LocalItem>) = ListView(owner).apply {
        adapter = object : BaseAdapter() {
            override fun getCount() = rows.size
            override fun getItem(position: Int) = rows[position]
            override fun getItemId(position: Int) = position.toLong()
            override fun getView(position: Int, convertView: View?, parent: ViewGroup): View {
                val item = rows[position]
                val view = convertView as? LinearLayout ?: LinearLayout(owner).apply {
                    gravity = Gravity.CENTER_VERTICAL
                    minimumHeight = dp(58)
                    setPadding(dp(16), dp(6), dp(16), dp(6))
                    addView(ImageView(owner), LayoutParams(dp(24), dp(24)))
                    addView(label("", 16f).apply {
                        setPadding(dp(12), 0, dp(10), 0)
                        maxLines = 2
                        ellipsize = TextUtils.TruncateAt.END
                    }, LayoutParams(0, WRAP_CONTENT, 1f))
                    addView(label("", 13f, muted))
                }
                (view.getChildAt(0) as ImageView).apply {
                    setImageResource(if (item.directory) R.drawable.ic_folder else R.drawable.ic_file)
                    setColorFilter(if (item.directory) accent else muted)
                }
                (view.getChildAt(1) as TextView).text = item.name
                (view.getChildAt(2) as TextView).text = if (item.directory) "›"
                    else item.size?.let { Formatter.formatShortFileSize(owner, it) }.orEmpty()
                view.alpha = if (item.hidden) 0.65f else 1f
                // Bind both gestures to the displayed row on every reuse.
                // The list's selected position may differ from the row on
                // which an accessibility service opened the context menu.
                view.setOnClickListener { open(path.child(item)) }
                view.setOnCreateContextMenuListener { menu, _, _ ->
                    actions(menu, path.child(item), true)
                }
                return view
            }
        }
        setOnItemClickListener { _, _, index, _ -> open(path.child(rows[index])) }
    }

    private fun footer(path: LocalPath, count: Int?) = LinearLayout(owner).apply {
        gravity = Gravity.CENTER_VERTICAL
        setBackgroundColor(owner.getColor(R.color.page))
        setPadding(dp(10), 0, dp(14), 0)
        val crumbs = LinearLayout(owner).apply { gravity = Gravity.CENTER_VERTICAL }
        path.parts.forEachIndexed { index, item ->
            if (index > 0) crumbs.addView(label("›", 18f, muted))
            val last = index == path.parts.lastIndex
            val destination = path.copy(parts = path.parts.take(index + 1))
            crumbs.addView(label(item.name, 14f, if (last) ink else muted).apply {
                gravity = Gravity.CENTER
                minHeight = dp(48)
                minWidth = dp(44)
                maxWidth = dp(218)
                setSingleLine(true)
                ellipsize = TextUtils.TruncateAt.MIDDLE
                setPadding(dp(8), 0, dp(8), 0)
                if (last) setTypeface(typeface, Typeface.BOLD)
                else setOnClickListener { open(destination) }
                setOnCreateContextMenuListener { menu, _, _ -> actions(menu, destination, !last) }
            })
        }
        addView(HorizontalScrollView(owner).apply {
            isHorizontalScrollBarEnabled = false
            addView(crumbs)
            post { scrollTo(crumbs.width, 0) }
        }, LayoutParams(0, WRAP_CONTENT, 1f))
        if (count != null) addView(label(count.toString() + " 項目", 12f, muted).apply {
            setPadding(dp(12), 0, 0, 0)
        })
        if (path.device != null && (model.files.download != null || count != null)) {
            addView(label(if (count != null && model.files.writable) "＋" else "⋯", 23f, accent).apply {
                gravity = Gravity.CENTER
                minHeight = dp(48)
                minWidth = dp(48)
                contentDescription = "PC のファイル操作"
                setOnClickListener { showContextMenu() }
                setOnCreateContextMenuListener { menu, _, _ -> actions(menu, path, false) }
            })
        }
        setOnCreateContextMenuListener { menu, _, _ -> actions(menu, path, false) }
    }

    private fun open(target: LocalPath) {
        val origin = current
        model.submit { if (files.path === origin) files.open(target) }
    }

    private fun actions(menu: ContextMenu, target: LocalPath, visit: Boolean) {
        if (target.device != null) menu.setHeaderTitle(target.item.name)
        if (visit) menu.add("開く").setOnMenuItemClickListener { open(target); true }
        if (target.device != null && (target == current || target.parent == current)) {
            model.files.path?.takeIf { it === current }?.let { owner.deviceCommands.addTo(menu, it, target) }
        }
        if (target.device == null && !target.item.directory) {
            menu.add("ほかのアプリで開く").setOnMenuItemClickListener {
                try {
                    val uri = if (target.tree != null) target.item.uri else FileProvider.getUriForFile(
                        owner, owner.packageName + ".documents", File(checkNotNull(target.item.uri.path))
                    )
                    val intent = Intent(Intent.ACTION_VIEW).setDataAndType(uri, target.item.mime)
                        .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    owner.startActivity(Intent.createChooser(intent, "ほかのアプリで開く"))
                } catch (_: Exception) {
                    owner.notice("外部のアプリで開けませんでした。")
                }
                true
            }
        }
        menu.add("パスをコピー").setOnMenuItemClickListener {
            val clip = ClipData.newPlainText("パス", target.address)
            clip.description.extras = PersistableBundle().apply { putBoolean("android.content.extra.IS_SENSITIVE", true) }
            owner.getSystemService(ClipboardManager::class.java)?.setPrimaryClip(clip)
            true
        }
    }
}
