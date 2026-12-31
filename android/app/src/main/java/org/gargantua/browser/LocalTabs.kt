package org.gargantua.browser

import android.app.Application
import android.net.Uri
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/** Local locations sit above the tab's live Gecko session. Only the active
 * tab keeps a decoded preview. No file paths are part of the core snapshot. */
internal class LocalTabs(
    private val model: BrowserModel,
    app: Application,
    private val scope: CoroutineScope
) {
    private val reader = LocalFileReader(app)
    private val histories = mutableMapOf<String, LocalHistory>()
    private var reading: Job? = null
    private val history get() = histories[model.active?.tab?.id]
    val path get() = history?.path
    val canGoForward get() = history?.canGoForward == true
    var download: DeviceDownload? = null
        private set
    var writable = false
        private set
    var version: String? = null
        private set
    var progress: Pair<Long, Long?>? = null
        private set
    var network: String? = null
        private set
    var content: LocalContent? = null
        private set

    fun location(tab: String) = histories[tab]?.path
    fun retain(tabs: List<Tab>) {
        if (histories.isNotEmpty()) histories.keys.retainAll(tabs.map { it.id }.toSet())
    }

    suspend fun choose(tree: Uri) {
        val root = withContext(Dispatchers.IO) { reader.root(tree) }
        open(root, replaceRoot = true)
    }

    suspend fun address(text: String) {
        val current = path ?: history?.root
        if (current?.device != null && !text.startsWith('/')) open(current.device.resolve(current, text))
        else open(withContext(Dispatchers.IO) { reader.resolve(current?.takeIf { it.device == null }, text) })
    }

    suspend fun open(next: LocalPath, replaceRoot: Boolean = false) {
        val page = model.active ?: return
        if (next.device != null && (model.profile.privateMode || !model.cloud.devices.enabled)) {
            throw CloudIssue("通常のプロフィールで外部操作をオンにしてください。")
        }
        model.leaveAgent(web = false)
        val entering = path == null
        if (replaceRoot || history?.root?.device != next.device) histories.remove(page.tab.id)
        histories.getOrPut(page.tab.id) { LocalHistory() }.visit(next)
        if (entering) setWebVisible(page, false)
        load()
    }

    suspend fun back() {
        val page = model.active ?: return
        if (path == null) {
            if (page.canGoBack) {
                histories.remove(page.tab.id)
                page.session.goBack()
            }
            return
        }
        history?.back()
        if (path == null) setWebVisible(page, true)
        load()
    }

    suspend fun forward() {
        val page = model.active ?: return
        if (canGoForward) {
            val entering = path == null
            history?.forward()
            if (entering) setWebVisible(page, false)
            load()
        } else if (path == null && page.canGoForward) page.session.goForward()
    }

    suspend fun leave() {
        val page = model.active ?: return
        val previous = histories.remove(page.tab.id)
        if (previous?.path != null) {
            setWebVisible(page, true)
            load()
        }
    }

    private suspend fun setWebVisible(page: EngineSession, visible: Boolean) {
        if (!visible) {
            model.screen?.broker?.invalidate(page)
            model.screen?.detachPage()
        }
        page.session.setActive(visible)
        page.renewSurface(visible)
    }

    fun clearTransfer() {
        reading?.cancel()
        reading = null
        progress = null
        writable = false
        version = null
        download?.file?.delete()
        download = null
    }

    fun cancelDownload() {
        if (path?.device == null || content != null) return
        clearTransfer()
        content = LocalContent.Unavailable("転送を中止しました。")
        model.screen?.render()
    }

    fun readTextPage(index: Long) {
        val previous = content as? LocalContent.Text ?: return
        val copy = download ?: return
        val page = previous.page ?: return
        if (index !in 0 until page.count || index == page.index) return
        reading?.cancel()
        reading = scope.launch {
            val next = withContext(Dispatchers.IO) { runCatching { DeviceTextPage.read(copy.file, index) }.getOrNull() }
            if (download !== copy || content !== previous) return@launch
            if (next == null) model.screen?.notice("このページを UTF-8 で表示できません。「端末に保存」でファイル全体を保存できます。")
            else {
                content = next
                model.screen?.render()
            }
        }
    }

    fun itemChanged(target: LocalPath, renamedTo: String? = null) {
        history?.itemChanged(target, renamedTo)
        load()
    }

    fun load(textIndex: Long = 0) {
        clearTransfer()
        content = null
        network = null
        model.screen?.render()
        val current = path ?: return
        reading = scope.launch {
            val result = try {
                if (current.device != null) {
                    val remote = current.device
                    val client = model.cloud.deviceClient
                    val allowed = remote.writable ?: client.fetch(remote.peer).entries.firstOrNull {
                        it.text("share") == remote.share
                    }?.optBoolean("writable") ?: false
                    val response = client.fetch(remote.peer, remote.share, current.parts.drop(1).map { it.name }) { bytes, total ->
                        withContext(Dispatchers.Main.immediate) {
                            if (path === current) {
                                progress = bytes to total
                                model.screen?.updateFileProgress()
                            }
                        }
                    }
                    val copy = response.download
                    try {
                        val body = withContext(Dispatchers.IO) {
                            if (copy == null) LocalContent.Directory(response.entries.map {
                                remote.child(current, it.getString("name"), it.getBoolean("directory"), it.getLong("size"))
                                    .copy(version = it.text("version"))
                            }) else reader.preview(current.item, copy.file, textIndex)
                        }
                        if (path !== current) return@launch
                        download = copy
                        version = response.version
                        writable = allowed
                        network = response.network
                        body
                    } finally {
                        if (download !== copy) copy?.file?.delete()
                    }
                } else withContext(Dispatchers.IO) { reader.read(current) }
            } catch (error: CloudIssue) {
                LocalContent.Unavailable(error.message ?: "端末に接続できません。")
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                LocalContent.Unavailable("項目を開けません。場所とアクセス権を確認してください。")
            }
            if (path !== current) return@launch
            if (current.device != null && result !is LocalContent.Unavailable) {
                history?.correctKind(result is LocalContent.Directory)
            }
            progress = null
            content = result
            model.screen?.render()
        }
    }
}
