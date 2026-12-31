package org.gargantua.browser

import android.os.SystemClock
import android.util.Base64
import android.webkit.WebView
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.google.zxing.BarcodeFormat
import com.google.zxing.qrcode.QRCodeWriter
import kotlinx.coroutines.runBlocking
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import java.io.File
import java.io.InputStream
import java.nio.ByteBuffer
import java.security.KeyStore
import java.security.MessageDigest

@RunWith(AndroidJUnit4::class)
class CloudTests {
    @Test fun historyFollowsRenamedFoldersAndSkipsTrashedLocations() {
        val remote = DeviceFolder("peer", uuid(), "共有", true)
        val root = remote.root()
        val dir = root.child(remote.child(root, "old", true))
        val doc = dir.child(remote.child(dir, "data.txt", false))
        val history = LocalHistory()
        listOf(root, dir, doc, root).forEach(history::visit)
        history.itemChanged(dir, "new")
        history.back()
        assertEquals(remote.path(listOf("new", "data.txt")), history.path?.item?.uri)
        val renamed = checkNotNull(history.path?.parent)
        history.back()
        assertEquals("new", history.path?.item?.name)
        history.itemChanged(renamed, null)
        assertEquals(root, history.path)
        assertFalse(history.canGoForward)
        history.back()
        assertNull(history.path)
    }

    @Test fun deviceChangesCarryAnExplicitDestinationAndSafeNames() {
        val grant = uuid()
        val id = uuid()
        val remote = DeviceFolder("peer", grant, "Projects", true)
        val row = remote.child(remote.root(), "原稿 #1.txt", false)
        assertEquals("原稿 #1 のコピー.txt", row.copyName())
        assertEquals("資料.2026 のコピー", remote.child(remote.root(), "資料.2026", true).copyName())
        for (name in listOf("..", "d/f", "d\\f", ".env", "x ", "C:", "a.", "b\n")) {
            assertTrue(runCatching { deviceName(name) }.isFailure)
        }
        val parts = listOf("資料", row.name)
        for (op in listOf(DeviceChange.Move(grant, parts), DeviceChange.Copy(grant, parts))) {
            val json = op.write(id)
            assertEquals(if (op is DeviceChange.Move) "move" else "copy", json.getString("kind"))
            assertEquals(id, json.getString("transfer"))
            assertEquals(grant, json.getJSONObject("destination").getString("share"))
            assertEquals(row.name, json.getJSONObject("destination").getJSONArray("parts").getString(1))
            assertFalse(json.has("data"))
        }
        assertEquals("trash", DeviceChange.Trash.write(id).getString("kind"))
        assertEquals("new.txt", DeviceChange.Rename("new.txt").write(id).getString("name"))
    }

    private val context get() = InstrumentationRegistry.getInstrumentation().targetContext
    private class MemoryFolder : CloudTransport {
        val files = mutableMapOf<String, ByteArray>()
        var writes = 0
        fun receive(post: JSONObject) {
            files[post.getString("fileName")] = post.getString("payload").toByteArray()
        }
        override fun list() = files.keys.toList()
        override fun read(name: String) = CloudFile(files.getValue(name))
        override fun write(name: String, data: ByteArray, replacing: CloudSignature?) {
            assertTrue(syncName.matches(name))
            assertEquals(files[name]?.let { CloudSignature(it).digest }, replacing?.digest)
            files[name] = data
            writes++
        }
    }

    private fun pcFixture(home: File): JSONObject {
        val assets = InstrumentationRegistry.getInstrumentation().context.assets
        val pc = assets.open("mobile-sync.json").bufferedReader().use { JSONObject(it.readText()) }
        home.mkdirs()
        File(home, "phone.db").writeBytes(Base64.decode(pc.getString("database"), Base64.DEFAULT))
        return pc
    }

    @Test
    fun onlyADeviceRegistrationCanResumeSync() {
        val target = CloudTarget(label = "test", location = "test", completed = 100)
        val settings = CloudSettings(enabled = true, targets = listOf(target))
        val saved = JSONObject(settings.encode()).put("key", "G1-" + "A".repeat(48))
        for (value in listOf(null, "G1-" + "A".repeat(48), "P2-" + "A".repeat(48))) {
            saved.put("registrationKey", value)
            val loaded = CloudSettings.decode(saved.toString())
            assertFalse(loaded.enabled)
            assertNull(loaded.key)
            assertEquals(target.copy(completed = 0), loaded.targets.single())
        }
    }

    @Test
    fun noRegistrationMeansNoSyncEvenWithAConfiguredDestination() = runBlocking {
        val home = File(context.cacheDir, uuid())
        val alias = "org.gargantua.browser.tests." + uuid()
        val core = CoreBridge(File(home, "phone.db"))
        val storage = CloudStorage(context, alias)
        try {
            core.start()
            val target = CloudTarget(label = "existing", location = "existing")
            storage.write(CloudSettings(enabled = true, targets = listOf(target)))
            val manager = CloudManager(context, core, this, storage) {}
            manager.start()
            assertFalse(manager.options.enabled)
            assertEquals(listOf(target), manager.options.targets)
            assertNull(storage.load().key)
            assertTrue(runCatching { manager.enable(true) }.isFailure)
            assertFalse(manager.options.enabled)
            assertFalse(manager.devices.enabled)
        } finally {
            core.shutdown()
            home.deleteRecursively()
            File(context.noBackupFilesDir, alias + ".bin").delete()
            KeyStore.getInstance("AndroidKeyStore").apply { load(null); deleteEntry(alias) }
        }
    }

    @Test
    fun registrationUsesASinglePCCodeAndSendsOnlyAnEncryptedRequest() = runBlocking {
        val home = File(context.cacheDir, uuid())
        val alias = "org.gargantua.browser.tests." + uuid()
        val core = CoreBridge(File(home, "phone.db"))
        val storage = CloudStorage(context, alias)
        try {
            core.start()
            val manager = CloudManager(context, core, this, storage) {}
            manager.start()
            // Synthetic invitation with a public X25519 point and a short lifetime.
            val body = ByteBuffer.allocate(36).apply { put(9); position(32) }
                .putInt((System.currentTimeMillis() / 1000 + 300).toInt()).array()
            val data = body + MessageDigest.getInstance("SHA-256").digest(body).copyOf(4)
            val code = "G2-" + Base64.encodeToString(data, Base64.URL_SAFE or Base64.NO_PADDING or Base64.NO_WRAP)
            val size = 360
            val stride = size + 24
            val pixels = QRCodeWriter().encode(code, BarcodeFormat.QR_CODE, size, size)
            val y = ByteArray((size - 1) * stride + size)
            for (row in 0 until size) for (col in 0 until size) {
                y[row * stride + col] = if (pixels[row, size - col - 1]) 0 else -1
            }
            assertEquals(code, SyncKeyCamera.decode(y, size, size, stride))
            assertNull(SyncKeyCamera.decode(y.copyOf(20), size, size, stride))
            assertTrue(manager.validScannedKey(code))
            val root = "G1-" + "A".repeat(48)
            assertFalse(manager.validScannedKey(code + " "))
            for (bad in listOf(root, "https://example.org", code + "!", "G2-" + "A".repeat(54))) {
                assertFalse(manager.validScannedKey(bad))
                assertTrue(runCatching { manager.pair(bad) }.isFailure)
            }
            assertNull(manager.options.key)
            val failure = runCatching { core.command("sync.key.qr", "key" to root) }.exceptionOrNull()
            assertEquals("MethodNotFound", (failure as CoreFailure).kind)
            manager.pair(" " + code + " ") // Manual paste trims surrounding whitespace.
            val key = checkNotNull(manager.options.key)
            assertTrue(key.startsWith("M2-"))
            // The per-installation key survives a restart while approval is pending.
            val saved = storage.load()
            assertTrue(saved.key == key)
            assertFalse(saved.enabled)
            assertFalse(manager.options.enabled)
            assertTrue(checkNotNull(manager.registration).waiting)
            val folder = MemoryFolder()
            val settings = manager.options.copy(enabled = true, targets = listOf(CloudTarget(label = "test", location = "test")))
            val cycle = CloudCycle(core) { folder }
            repeat(2) {
                val result = cycle.run(settings)
                assertTrue(result.successful.isEmpty())
                assertTrue(result.issues.isEmpty())
            }
            assertEquals(1, folder.writes)
            assertTrue(folder.list().single().endsWith(".gfd"))
            val request = String(folder.files.values.single())
            assertTrue(request.startsWith("GPR2."))
            assertFalse(request.contains(key))
            assertFalse(request.contains(code))
            assertFalse(request.contains(settings.name))
            assertTrue(runCatching { core.call("sync.export", settings.params()) }.isFailure)
        } finally {
            core.shutdown()
            home.deleteRecursively()
            File(context.noBackupFilesDir, alias + ".bin").delete()
            KeyStore.getInstance("AndroidKeyStore").apply { load(null); deleteEntry(alias) }
        }
    }

    @Test
    fun twoFoldersExchangeEncryptedStateAcrossJniAndSkipDamagedFiles() = runBlocking {
        val home = File(context.cacheDir, uuid())
        val pc = pcFixture(home)
        val phone = CoreBridge(File(home, "phone.db"))
        try {
            phone.start()
            val key = pc.getString("key")
            val id = pc.getString("profile")
            val url = "https://example.org/mobile"
            val targets = listOf("first", "second").map { CloudTarget(label = it, location = it) }
            val folders = targets.associate { it.id to MemoryFolder() }
            val options = CloudSettings(enabled = true, key = key, targets = targets)
            val cycle = CloudCycle(phone) { folders.getValue(it.id) }
            for (target in folders.values) {
                target.receive(pc.getJSONObject("approval"))
                target.receive(pc.getJSONObject("initial"))
            }
            val folder = folders.getValue(targets[0].id)
            val name = pc.getJSONObject("initial").getString("fileName")
            assertFalse(String(folder.files.getValue(name)).contains(url))
            folder.files[name] = "damaged".toByteArray()
            val received = cycle.run(options)
            assertEquals(1, received.issues.size)
            assertEquals(1, received.successful.size)
            assertEquals(url, received.library.getJSONArray("groups").getJSONObject(0)
                .getJSONArray("tabs").getJSONObject(0).getString("url"))
            val state = Snapshot.parse(phone.command("state.snapshot"))
            assertEquals(id, state.profiles.single().id)
            assertTrue(state.tabs.isEmpty())
            assertEquals(url, state.bookmarks.getValue(id).single().url)
            assertEquals(url, state.favorites.getValue(id).single().url)
            assertEquals("damaged", String(folder.files.getValue(name)))
            // Saving a preference from a stale UI snapshot must retain the
            // profile name imported during a later network cycle.
            val original = state.profiles.single().settings
            for (target in folders.values) target.receive(pc.getJSONObject("updated"))
            val updated = cycle.run(options)
            assertEquals(2, updated.successful.size)
            cycle.run(options, updated.receipts)
            assertEquals(1, folder.writes)
            val draft = JSONObject(original.toString()).put("settings", fields("javascript" to false))
            val saved = phone.command("profile.update", "original" to original, "value" to draft)
            assertEquals("更新後", saved.getString("name"))
            assertFalse(saved.getJSONObject("settings").getBoolean("javascript"))
            folders.getValue(targets[1].id).receive(pc.getJSONObject("revoked"))
            assertTrue(cycle.run(options).successful.isEmpty())
            assertTrue(cycle.run(options).successful.isEmpty())
            assertEquals("revoked", phone.command("sync.pair.status", "key" to key).getJSONObject("client").getString("status"))
        } finally {
            phone.shutdown()
            home.deleteRecursively()
        }
    }

    @Test
    fun deviceCardsDoNotAffectBrowserSyncAndMobileCannotGrantAccess() = runBlocking {
        val home = File(context.cacheDir, uuid())
        val pc = pcFixture(home)
        val phone = CoreBridge(File(home, "phone.db"))
        try {
            phone.start()
            val key = pc.getString("key")
            val folder = MemoryFolder()
            folder.receive(pc.getJSONObject("approval"))
            val options = CloudSettings(enabled = true, key = key, targets = listOf(CloudTarget(label = "test", location = "test")))
            val receive = CloudCycle(phone) { folder }
            receive.run(options)
            assertEquals(1, folder.list().count { it.endsWith(".gcs") })
            phone.call("sync.files.configure", options.params().put("enabled", true))
            folder.receive(pc.getJSONObject("card"))
            assertNull(receive.run(options).deviceIssue)
            val peers = phone.command("sync.files.state", "key" to key)
            val remote = peers.getJSONArray("peers").getJSONObject(0)
            assertTrue(remote.getBoolean("desktop"))
            assertEquals(0, remote.getJSONArray("routes").length())
            // A registered PC is still listed before it advertises a LAN or VPN route.
            val computer = DeviceState.parse(peers).peers.single()
            assertEquals(remote.getString("id"), computer.id)
            assertTrue(computer.routes.isEmpty())
            val profile = phone.command("profile.create", "name" to "Mobile", "engineId" to ENGINE_ID).getString("id")
            for (provider in AgentProvider.entries) {
                val list = fields("provider" to provider.key, "action" to fields("kind" to "list"))
                val local = runCatching {
                    phone.command("harness.start", "profileId" to profile, "request" to list)
                }.exceptionOrNull()
                assertEquals("Denied", (local as? CoreFailure)?.kind)
                val offline = runCatching {
                    phone.command("harness.start", "profileId" to profile, "request" to list, "key" to key, "peer" to computer.id)
                }.exceptionOrNull()
                assertEquals("PeerOffline", (offline as? CoreFailure)?.kind)
            }
            assertTrue(runCatching {
                phone.command("harness.setup", "profileId" to profile, "provider" to "grok", "operation" to "check")
            }.isFailure)
            for (method in listOf("sync.files.grant", "sync.files.trust")) {
                val denied = runCatching {
                    phone.command(method, "key" to key, "peer" to remote.getString("id"),
                        "home" to true, "writable" to true, "external" to true)
                }.exceptionOrNull()
                assertEquals("Denied", (denied as? CoreFailure)?.kind)
            }
            val cards = folder.list().filter { it.endsWith(".gfd") && it != pc.getJSONObject("approval").getString("fileName") }
            assertEquals(2, cards.size)
            assertFalse(String(folder.files.getValue(cards.first())).contains(options.name))
            folder.files[cards.first()] = "invalid".toByteArray()
            val result = receive.run(options)
            assertNotNull(result.deviceIssue)
            assertEquals(1, result.successful.size)
        } finally {
            phone.shutdown()
            home.deleteRecursively()
        }
    }

    @Test
    fun pagedEditingPreservesUtf8CrlfAndUneditedBytes() {
        val width = DeviceTextPage.WIDTH
        val first = "a".repeat(width - 1)
        val middle = "🪐" + "b".repeat(width - 4)
        val last = "\r\n終わり"
        val original = first + middle + last
        val file = File.createTempFile("pages-", ".txt", context.cacheDir)
        try {
            file.writeText(original)
            val pages = (0L..2L).map { checkNotNull(DeviceTextPage.read(file, it)) }
            assertEquals(listOf(first, middle, last), pages.map { it.value })
            for ((index, edit, expected) in listOf(Triple(0, "", middle + last),
                Triple(1, "変更あり", first + "変更あり" + last), Triple(2, "", first + middle), Triple(2, last, original))) {
                val page = checkNotNull(pages[index].page)
                page.Edited(edit.toByteArray()).use {
                    val bytes = expected.toByteArray()
                    assertEquals(bytes.size.toLong(), it.length)
                    assertArrayEquals(bytes, it.readBytes())
                }
            }
            assertEquals(original, file.readText())
            file.writeText("A".repeat(1_048_576) + "最後のページ")
            val reader = LocalFileReader(context)
            val item = LocalItem("test.txt", android.net.Uri.EMPTY, "text/plain")
            val start = reader.preview(item, file) as LocalContent.Text
            val finish = reader.preview(item, file, checkNotNull(start.page).count - 1) as LocalContent.Text
            assertEquals("最後のページ", finish.value)
            file.writeBytes(byteArrayOf(0, 0xff.toByte()))
            assertNull(DeviceTextPage.read(file, 0))
        } finally {
            file.delete()
        }
    }

    @Test
    fun interruptedTransfersAreRemovedWithoutTouchingOtherFiles() {
        val dir = File(context.cacheDir, uuid())
        try {
            assertTrue(dir.mkdir())
            val leftover = File.createTempFile("received-", ".tmp", dir)
            val unrelated = File(dir, "received-notes.tmp").apply { writeText("keep") }
            DeviceClient(CoreBridge(File(dir, "mobile.db")), dir) { null }.removeInterrupted()
            assertFalse(leftover.exists())
            assertEquals("keep", unrelated.readText())
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun uploadHandlesShortReadsLargeOffsetsAndUnknownLengths() = runBlocking {
        // A virtual zero-filled stream can cross 4 GiB without allocating a large file.
        class Zeros(var remaining: Long) : InputStream() {
            override fun read() = error("Expected a block read")
            override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
                if (remaining == 0L) return -1
                val count = minOf(remaining, length.toLong(), 131071L).toInt()
                remaining -= count
                return count
            }
        }
        for (size in listOf(0L, 1048576L, (1L shl 32) + 29)) {
            var sent = 0L
            var committed = false
            DeviceStreams.send(Zeros(size), null) { offset, _, count, last ->
                assertFalse(committed)
                assertEquals(sent, offset)
                sent += count
                committed = last
            }
            assertEquals(size, sent)
            assertTrue(committed)
        }
        for (wrong in listOf(1L, 3L)) {
            val error = runCatching {
                DeviceStreams.send(Zeros(2), wrong) { _, _, _, _ -> fail("Committed a changed file") }
            }.exceptionOrNull()
            assertTrue(error is CloudIssue)
        }
    }

    @Test
    fun downloadStreamsToDiskAndRejectsChangedVersions() = runBlocking {
        val dst = File.createTempFile("transfer-", ".bin", context.cacheDir)
        val block = ByteArray(1024 * 1024) { 42 }
        val data = Base64.encodeToString(block, Base64.NO_WRAP)
        val size = 17L * block.size + 1
        fun page(offset: Long, version: String) = fields("network" to "vpn", "page" to fields(
            "kind" to "file", "version" to version, "size" to size,
            "data" to if (offset == size - 1) "AQ==" else data))
        try {
            var received = 0L
            val result = DeviceStreams.receive({ count, total ->
                assertEquals(size, total)
                received = count
            }, { dst }) { offset, version ->
                assertEquals(received, offset)
                assertEquals(if (offset == 0L) null else "v1", version)
                page(offset, "v1")
            }
            assertEquals(size, received)
            assertEquals(size, result.download?.file?.length())
            assertEquals("v1", result.download?.version)
            dst.inputStream().use {
                assertEquals(42, it.read())
                assertEquals(size - 2, it.skip(size - 2))
                assertEquals(1, it.read())
            }
            val changed = runCatching {
                DeviceStreams.receive(null, { dst }) { offset, _ -> page(offset, if (offset == 0L) "v1" else "v2") }
            }
            assertTrue(changed.isFailure)

            // Simulate a file larger than the volume without allocating it.
            val tooLarge = runCatching {
                DeviceStreams.receive(null, { dst }) { offset, _ ->
                    check(offset == 0L)
                    page(offset, "v1").also { it.getJSONObject("page").put("size", Long.MAX_VALUE) }
                }
            }.exceptionOrNull()
            assertTrue(tooLarge is CloudIssue)
            assertEquals("この端末の空き容量が足りません。", tooLarge?.message)
            assertEquals(0L, dst.length())

            // A cache file disappearing in flight is distinct from a full disk.
            val removed = runCatching {
                DeviceStreams.receive({ _, _ -> check(dst.delete()) }, { dst }) { offset, _ -> page(offset, "v1") }
            }.exceptionOrNull()
            assertTrue(removed is CloudIssue)
            assertTrue(removed?.message.orEmpty().contains("保存先"))
        } finally {
            dst.delete()
        }
    }

    @Test
    fun devicePathsAreVirtualAndDoNotFallBackToLocalFiles() {
        val pc = Computer("0123456789abcdef", "PC", "LAN")
        val state = DeviceState(true, "local", listOf(pc))
        val remote = DeviceFolder(pc.id, uuid(), "PC / 資料")
        val root = remote.root()
        val target = remote.resolve(root, "./資料/猫 #%?.txt")
        assertEquals(target, DeviceFolder.parse(target.address, state, remote))
        assertEquals(listOf("PC / 資料", "資料", "猫 #%?.txt"), target.parts.map { it.name })
        assertEquals(root, remote.resolve(target, "../"))
        assertTrue(runCatching { remote.resolve(root, "..") }.isFailure)
        for (bad in listOf("/%2f", "/%2e%2e", "?s=1", "#a")) {
            assertTrue(runCatching { DeviceFolder.parse(root.address + bad, state, remote) }.isFailure)
        }
        assertTrue(runCatching { LocalFileReader(context).read(target) }.isFailure)
    }

    @Test
    fun approvedHomeLoadsOnlyPackagedStaticContent() {
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        val html = "<title>Local home</title><script>document.title = 'Ran script'</script><main>Local content</main>"
        val files = fields("index.html" to Base64.encodeToString(html.toByteArray(), Base64.NO_WRAP))
        lateinit var web: WebView
        instrumentation.runOnMainSync {
            web = approvedHomeView(context, fields("files" to files)) { fail("No automatic navigation") }
        }
        try {
            val deadline = SystemClock.elapsedRealtime() + 15_000
            var title: String? = null
            var progress = 0
            do {
                SystemClock.sleep(50)
                instrumentation.runOnMainSync {
                    progress = web.progress
                    title = web.title
                }
            } while ((progress != 100 || title != "Local home") && SystemClock.elapsedRealtime() < deadline)
            assertEquals(100, progress)
            assertEquals("Local home", title)
            instrumentation.runOnMainSync {
                assertFalse(web.settings.javaScriptEnabled)
                assertTrue(web.settings.blockNetworkLoads)
                assertFalse(web.settings.allowContentAccess)
                assertFalse(web.settings.allowFileAccess)
            }
        } finally {
            instrumentation.runOnMainSync { web.destroy() }
        }
    }

    @Test
    fun keystoreProtectsConfigAndDetectsTampering() {
        val alias = "org.gargantua.browser.tests." + uuid()
        val file = File(context.noBackupFilesDir, "$alias.bin")
        try {
            val storage = CloudStorage(context, alias)
            assertFalse(storage.load().enabled)
            val secret = uuid()
            val options = CloudSettings(key = "M2-" + uuid(), targets = listOf(CloudTarget(
                label = "Test", location = "https://example.org/", user = "test", password = secret)))
            storage.write(options)
            assertEquals(options, CloudStorage(context, alias).load())
            assertFalse(file.readText().contains(secret))
            val data = file.readBytes()
            data[15] = (data[15].toInt() xor 1).toByte()
            file.writeBytes(data)
            assertTrue(runCatching { storage.load() }.isFailure)
        } finally {
            file.delete()
            KeyStore.getInstance("AndroidKeyStore").apply { load(null); deleteEntry(alias) }
        }
    }

    @Test
    fun davRequestsNeverFollowProviderHrefsAndIncludePreconditions() {
        val target = CloudTarget(label = "Test", location = "https://example.org/cloud/", user = "test", password = "stub")
        val name = "gargantua-" + "f".repeat(32) + "-" + uuid() + ".gcs"
        val other = "gargantua-" + "a".repeat(32) + "-" + uuid() + ".gcs"
        val methods = mutableListOf<String>()
        val http = OkHttpClient.Builder().addInterceptor { chain ->
            val request = chain.request()
            methods.add(request.method)
            assertEquals("example.org", request.url.host)
            assertNotNull(request.header("Authorization"))
            val builder = Response.Builder().request(request).protocol(Protocol.HTTP_1_1).message("test")
            when (request.method) {
                "PROPFIND" -> {
                    assertEquals("1", request.header("Depth"))
                    val xml = """<d:multistatus xmlns:d="DAV:"><d:response><d:href>/cloud/$name</d:href></d:response>
                        <d:response><d:href>https://elsewhere.org/cloud/$other</d:href></d:response></d:multistatus>"""
                    builder.code(207).body(xml.toResponseBody())
                }
                "GET" -> if (request.header("If-None-Match") == "\"source\"")
                    builder.code(304).body("".toResponseBody())
                else builder.code(200).header("ETag", "\"source\"").body("old".toResponseBody())
                else -> {
                    assertEquals("\"source\"", request.header("If-Match"))
                    builder.code(412).body("changed".toResponseBody())
                }
            }.build()
        }.build()
        val dav = CloudDAV(target, http)
        assertEquals(listOf(name), dav.list())
        val old = dav.read(name).signature
        assertNull(dav.readIfChanged(name, old.strongTag))
        assertNull(CloudSignature("body".toByteArray(), "W/\"weak\"").strongTag)
        assertTrue(runCatching { dav.write(name, "file".toByteArray(), old) }.exceptionOrNull() is CloudIssue)
        assertEquals(listOf("PROPFIND", "GET", "GET", "PUT"), methods)
        assertTrue(runCatching { CloudDAV.directory("http://example.org/") }.isFailure)
        assertTrue(runCatching { CloudDAV.directory("https://secret@example.org/") }.isFailure)
    }
}
