package org.gargantua.browser

import android.net.Uri
import android.os.StatFs
import android.provider.DocumentsContract.Document
import android.util.Base64
import android.webkit.MimeTypeMap
import androidx.core.net.toUri
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import java.io.File
import java.io.InputStream
import java.io.OutputStream
import org.json.JSONArray
import org.json.JSONObject
import java.util.UUID

internal data class DeviceState(
    val enabled: Boolean = false, val code: String = "", val peers: List<Computer> = emptyList()
) {
    companion object {
        fun parse(state: JSONObject): DeviceState {
            val peers = state.getJSONArray("peers").objects().filter { it.getBoolean("desktop") }.map {
                val routes = it.getJSONArray("routes").objects().map { r -> r.getString("network").uppercase() }
                Computer(it.getString("id"), it.getString("name"), routes.distinct().joinToString(" / "))
            }
            return DeviceState(state.getBoolean("enabled"), state.getString("code"), peers)
        }
    }
}

internal data class Computer(val id: String, val name: String, val routes: String)

internal data class DeviceFolder(val peer: String, val share: String, val label: String, val writable: Boolean? = null) {
    fun path(parts: List<String>): Uri {
        val uri = Uri.Builder().scheme("gargantua").authority("devices").appendPath(peer).appendPath(share)
        parts.forEach { uri.appendPath(it) }
        return uri.build()
    }

    fun root() = LocalPath(null, listOf(LocalItem(label, path(emptyList()), Document.MIME_TYPE_DIR)), this)

    fun child(parent: LocalPath, name: String, directory: Boolean, size: Long? = null): LocalItem {
        val mime = if (directory) Document.MIME_TYPE_DIR else
            MimeTypeMap.getSingleton().getMimeTypeFromExtension(name.substringAfterLast('.', "").lowercase())
                ?: "application/octet-stream"
        return LocalItem(name, path(parent.parts.drop(1).map { it.name } + name), mime, size)
    }

    fun resolve(base: LocalPath, input: String): LocalPath {
        require(!input.startsWith('/')) { "このフォルダの外には移動できません。" }
        var result = if (base.item.directory) base else requireNotNull(base.parent)
        val parts = input.split('/')
        parts.forEachIndexed { i, part ->
            result = when {
                i == 0 && part == "~" -> root()
                part.isEmpty() || part == "." -> result
                part == ".." -> requireNotNull(result.parent) { "このフォルダの外には移動できません。" }
                else -> result.child(child(result, part, i < parts.lastIndex))
            }
        }
        return result
    }

    companion object {
        fun parse(text: String, state: DeviceState, selected: DeviceFolder?): LocalPath {
            val uri = text.toUri()
            val message = "同期済みの PC と共有フォルダを確認してください。"
            require(text.length <= 32768 && uri.scheme.equals("gargantua", true) &&
                uri.encodedAuthority.equals("devices", true) && uri.query == null && uri.fragment == null) { message }
            val parts = uri.pathSegments
            require(parts.size in 2..130 && parts.none { it.startsWith('.') || '/' in it || '\\' in it || it.any(Char::isISOControl) }) { message }
            val computer = requireNotNull(state.peers.find { it.id == parts[0] }) { message }
            val share = UUID.fromString(parts[1]).toString()
            val remote = selected?.takeIf { it.peer == computer.id && it.share == share }
                ?: DeviceFolder(computer.id, share, computer.name + " / 共有")
            var path = remote.root()
            parts.drop(2).forEachIndexed { index, name ->
                path = path.child(remote.child(path, name, index < parts.size - 3))
            }
            return path
        }
    }
}

internal data class DeviceDownload(val file: File, val version: String)
internal data class DeviceResponse(
    val network: String, val entries: List<JSONObject>, val download: DeviceDownload?, val version: String
)
internal sealed interface DeviceChange {
    data class Rename(val name: String) : DeviceChange
    data class Move(val share: String, val parts: List<String>) : DeviceChange
    data class Copy(val share: String, val parts: List<String>) : DeviceChange
    data object Trash : DeviceChange

    fun write(transfer: String): JSONObject {
        fun destination(kind: String, share: String, parts: List<String>) =
            fields("kind" to kind, "transfer" to transfer, "destination" to
                fields("share" to share, "parts" to JSONArray(parts)))
        return when (this) {
            is Rename -> fields("kind" to "rename", "transfer" to transfer, "name" to name)
            is Move -> destination("move", share, parts)
            is Copy -> destination("copy", share, parts)
            Trash -> fields("kind" to "trash", "transfer" to transfer)
        }
    }
}
internal typealias TransferProgress = suspend (Long, Long?) -> Unit
private const val BLOCK = 1024 * 1024
private const val RESERVE = 64L * 1024 * 1024

internal class DeviceClient(private val core: CoreBridge, private val cache: File, private val key: () -> String?) {
    // The app's single browser activity starts this client before restoring tabs.
    fun removeInterrupted() {
        val pattern = Regex("""received-[0-9]+\.tmp""")
        cache.listFiles()?.filter { it.isFile && pattern.matches(it.name) }?.forEach { it.delete() }
        DeviceExport.removeInterrupted(cache)
    }

    private suspend fun page(secret: String, peer: String, query: JSONObject): JSONObject {
        val ticket = core.command("sync.files.start", "key" to secret, "peer" to peer, "query" to query).getString("ticket")
        try {
            while (true) {
                delay(45)
                val response = core.command("sync.files.poll", "ticket" to ticket)
                response.optJSONObject("result")?.let { return it }
            }
        } catch (e: Exception) {
            withContext(NonCancellable) { runCatching { core.command("sync.files.cancel", "ticket" to ticket) } }
            throw e
        }
    }

    private suspend fun <T> connected(block: suspend (String) -> T): T {
        val secret = key() ?: throw CloudIssue("クラウド同期とファイル共有をオンにしてください。")
        return try {
            val result = withContext(Dispatchers.IO) { block(secret) }
            if (secret != key()) throw CloudIssue("共有設定が変更されました。")
            result
        } catch (e: CoreFailure) {
            throw CloudIssue(when (e.kind) {
                "Denied" -> "アクセスできません。PC で共有相手と対象の名前・範囲を確認してください。"
                "PeerReadOnly" -> "読み取り専用です。PC で読み書きを許可してください。"
                "PeerChanged" -> "PC 側の内容が変わりました。再読み込みしてからやり直してください。"
                "PeerMissing" -> "項目が移動または削除されました。"
                "PeerExists" -> "同名の項目があります。別の名前か保存先を選んでください。"
                "PeerTrashUnavailable" -> "PC のゴミ箱に移動できません。完全削除は行いません。"
                "PeerProtectedContents" -> "共有対象外の項目を含むフォルダです。PC で操作してください。"
                "PeerCopiedOnly" -> "コピーは完了しましたが、元の項目を PC のゴミ箱に移動できませんでした。両方の場所を確認してください。"
                "PeerDifferentVolume" -> "この場所へは直接移動できません。コピーを使ってください。"
                "PeerInsideSource" -> "フォルダの中に自分自身を移動・コピーすることはできません。"
                "PeerLowSpace" -> "PC の空き容量が足りません。"
                "PeerUnconfirmed" -> "操作結果を確認できません。PC のフォルダを再読み込みしてください。"
                else -> "PC の Gargantua で共有を開始し、同じ LAN または VPN に接続してから同期してください。"
            })
        }
    }

    suspend fun fetch(peer: String, share: String? = null, parts: List<String> = emptyList(), expected: String? = null,
                      progress: TransferProgress? = null): DeviceResponse {
        var partial: File? = null
        try {
            val result = connected { secret ->
                val base = fields("share" to share, "parts" to JSONArray(parts))
                DeviceStreams.receive(progress, {
                    check(cache.isDirectory || cache.mkdirs())
                    File.createTempFile("received-", ".tmp", cache).also { partial = it }
                }) { offset, version ->
                    page(secret, peer, base.put("offset", offset).put("version", version ?: expected))
                }
            }
            partial = null // caller now owns the temporary copy
            return result
        } finally {
            partial?.delete()
        }
    }

    suspend fun createFolder(device: DeviceFolder, parts: List<String>) = connected { secret ->
        val query = fields("share" to device.share, "parts" to JSONArray(parts),
            "write" to fields("kind" to "createFolder"))
        val reply = page(secret, device.peer, query).getJSONObject("page")
        check(reply.getString("kind") == "written" && reply.getLong("offset") == 0L)
    }

    suspend fun export(device: DeviceFolder, parts: List<String>, version: String?, directory: Boolean,
                       progress: TransferProgress?): DeviceExport =
        DeviceExport.prepare(cache, parts, version, directory) { path, expected ->
            fetch(device.peer, device.share, path, expected, progress)
        }

    suspend fun change(device: DeviceFolder, parts: List<String>, version: String, action: DeviceChange) = connected { secret ->
        require(parts.isNotEmpty() && version.isNotEmpty())
        val id = uuid()
        val query = fields("share" to device.share, "parts" to JSONArray(parts), "version" to version,
            "write" to action.write(id))
        var offset = 0L
        try {
            while (true) {
                currentCoroutineContext().ensureActive()
                val response = page(secret, device.peer, query.put("offset", offset)).getJSONObject("page")
                if (response.getString("kind") == "written" && response.getLong("offset") == 0L) break
                check(response.getString("kind") == "working" && response.getLong("offset") == offset + 1)
                offset++
            }
        } catch (e: Exception) {
            abort(secret, device.peer, query, id)
            throw e
        }
    }

    suspend fun upload(device: DeviceFolder, parts: List<String>, version: String?, input: InputStream,
                       size: Long?, progress: TransferProgress? = null) = connected { secret ->
        val id = uuid()
        val base = fields("share" to device.share, "parts" to JSONArray(parts), "version" to version)
        try {
            DeviceStreams.send(input, size) { offset, data, count, last ->
                currentCoroutineContext().ensureActive()
                val write = fields("kind" to "upload", "transfer" to id, "last" to last,
                    "data" to Base64.encodeToString(data, 0, count, Base64.NO_WRAP))
                val reply = page(secret, device.peer, base.put("write", write).put("offset", offset)).getJSONObject("page")
                check(reply.getString("kind") == "written" && reply.getLong("offset") == offset + count)
                progress?.invoke(offset + count, size)
            }
        } catch (e: Exception) {
            abort(secret, device.peer, base, id)
            throw e
        }
    }

    // The host also reaps idle transfers if the link itself went down.
    private suspend fun abort(secret: String, peer: String, query: JSONObject, id: String) {
        withContext(NonCancellable) {
            runCatching {
                withTimeoutOrNull(1800) {
                    val abort = fields("kind" to "abort", "transfer" to id)
                    page(secret, peer, query.put("write", abort).put("offset", 0))
                }
            }
        }
    }
}

internal object DeviceStreams {
    /** A provider may not know the size, or may return short reads. EOF is
     * the commit signal. The offset is never narrowed to an Int. */
    suspend fun send(input: InputStream, size: Long?, emit: suspend (Long, ByteArray, Int, Boolean) -> Unit) {
        val block = ByteArray(BLOCK)
        var offset = 0L
        while (true) {
            var count = 0
            while (count < block.size) {
                currentCoroutineContext().ensureActive()
                val n = input.read(block, count, block.size - count)
                if (n < 0) break
                check(n > 0)
                count += n
            }
            val last = count < BLOCK
            if (size != null && (offset + count > size || last && offset + count != size)) {
                throw CloudIssue("送信中にファイルのサイズが変わりました。")
            }
            currentCoroutineContext().ensureActive()
            emit(offset, block, count, last)
            offset += count
            if (last) return
        }
    }

    // This is a temporary preview. Count currently free bytes only, without
    // requesting eviction of cached data to accommodate a remote file.
    private fun checkSpace(file: File, remaining: Long) {
        val available = try {
            StatFs(file.path).availableBytes
        } catch (_: IllegalArgumentException) {
            throw CloudIssue("一時ファイルの保存先を確認できません。もう一度読み込んでください。")
        }
        if (remaining > available - RESERVE) throw CloudIssue("この端末の空き容量が足りません。")
    }

    suspend fun receive(progress: TransferProgress?, create: () -> File,
                        read: suspend (Long, String?) -> JSONObject): DeviceResponse {
        val entries = mutableListOf<JSONObject>()
        var offset = 0L
        var version: String? = null
        var size: Long? = null
        var output: OutputStream? = null
        var copy: File? = null
        try {
            while (true) {
                currentCoroutineContext().ensureActive()
                val result = read(offset, version)
                val network = result.getString("network").uppercase()
                val page = result.getJSONObject("page")
                val stamp = page.getString("version")
                require(version == null || version == stamp)
                version = stamp
                if (page.getString("kind") == "directory") {
                    require(output == null)
                    val items = page.getJSONArray("entries").objects()
                    entries.addAll(items)
                    require(entries.size <= 32768)
                    if (!page.getBoolean("more")) return DeviceResponse(network, entries, null, stamp)
                    require(items.isNotEmpty())
                    offset = entries.size.toLong()
                    continue
                }
                require(page.getString("kind") == "file" && entries.isEmpty())
                val total = page.getLong("size")
                require(total >= offset && (size == null || size == total))
                if (copy == null) {
                    size = total
                    copy = create()
                    output = copy.outputStream()
                }
                checkSpace(copy, total - offset)
                val block = Base64.decode(page.getString("data"), Base64.NO_WRAP)
                require(block.size.toLong() == minOf(total - offset, BLOCK.toLong()))
                checkNotNull(output).write(block)
                offset += block.size
                progress?.invoke(offset, total)
                if (offset == total) return DeviceResponse(network, emptyList(), DeviceDownload(copy, stamp), stamp)
            }
        } finally {
            output?.close()
        }
    }
}
