package org.gargantua.browser

import android.os.SystemClock
import android.util.Base64
import android.webkit.WebView
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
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
import java.security.KeyStore

@RunWith(AndroidJUnit4::class)
class CloudTests {
    private val context get() = InstrumentationRegistry.getInstrumentation().targetContext
    private class MemoryFolder : CloudTransport {
        val files = mutableMapOf<String, ByteArray>()
        var writes = 0
        override fun list() = files.keys.toList()
        override fun read(name: String) = CloudFile(files.getValue(name))
        override fun write(name: String, data: ByteArray, replacing: CloudSignature?) {
            assertTrue(syncName.matches(name))
            assertEquals(files[name]?.let { CloudSignature(it).digest }, replacing?.digest)
            files[name] = data
            writes++
        }
    }

    @Test
    fun twoFoldersExchangeEncryptedStateAcrossJniAndSkipDamagedFiles() = runBlocking {
        val home = File(context.cacheDir, uuid())
        val source = CoreBridge(File(home, "a.db"))
        val phone = CoreBridge(File(home, "b.db"))
        try {
            source.start()
            phone.start()
            val key = source.command("sync.key").getString("key")
            val id = source.command("profile.create", "name" to "検証", "engineId" to ENGINE_ID).getString("id")
            source.command("profile.create", "name" to "非公開", "engineId" to ENGINE_ID, "isEphemeral" to true)
            val url = "https://android.example.com/page"
            source.command("tab.open", "profileId" to id, "url" to url)
            source.command("launcher.toggle", "profileId" to id, "url" to url)
            source.command("bookmark.add", "profileId" to id, "url" to url)
            val targets = listOf("first", "second").map { CloudTarget(label = it, location = it) }
            val folders = targets.associate { it.id to MemoryFolder() }
            val options = CloudSettings(enabled = true, key = key, targets = targets)
            val first = CloudCycle(source) { folders.getValue(it.id) }
            val second = CloudCycle(phone) { folders.getValue(it.id) }
            val published = first.run(options)
            assertEquals(2, published.successful.size)
            first.run(options, published.receipts)
            val folder = folders.getValue(targets[0].id)
            assertEquals(1, folder.writes)
            val name = folder.list().single()
            assertFalse(String(folder.files.getValue(name)).contains(url))
            folder.files[name] = "damaged".toByteArray()
            val received = second.run(options)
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
            val remote = source.command("profile.get", "id" to id).put("name", "更新後")
            source.command("profile.update", "value" to remote)
            first.run(options)
            second.run(options)
            val draft = JSONObject(original.toString()).put("settings", fields("javascript" to false))
            val saved = phone.command("profile.update", "original" to original, "value" to draft)
            assertEquals("更新後", saved.getString("name"))
            assertFalse(saved.getJSONObject("settings").getBoolean("javascript"))
        } finally {
            source.shutdown()
            phone.shutdown()
            home.deleteRecursively()
        }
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
            val options = CloudSettings(key = uuid(), targets = listOf(CloudTarget(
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
