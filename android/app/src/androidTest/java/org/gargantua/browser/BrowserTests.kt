package org.gargantua.browser

import android.accessibilityservice.AccessibilityServiceInfo
import android.app.UiAutomation
import android.content.ComponentCallbacks2
import android.net.Uri
import android.os.SystemClock
import android.view.accessibility.AccessibilityNodeInfo
import android.widget.EditText
import android.widget.ListView
import android.widget.TextView
import androidx.core.view.allViews
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.io.File
import java.net.InetAddress
import java.net.ServerSocket
import java.net.SocketException
import java.util.concurrent.CompletableFuture
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import kotlin.concurrent.thread
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class BrowserTests {
    @Test
    fun nativeBridgeRetainsOnlyOrdinaryProfiles() = runBlocking {
        val home = File(InstrumentationRegistry.getInstrumentation().targetContext.cacheDir, uuid())
        val database = File(home, "test.sqlite3")
        val instance = CoreBridge(database)
        try {
            instance.start()
            instance.command("engine.register", "value" to fields(
                "id" to ENGINE_ID, "displayName" to "GeckoView", "version" to BuildConfig.GECKO_VERSION,
                "capabilities" to JSONArray(listOf("storage.profile-persistent", "storage.ephemeral", "surface.native"))
            ))
            val key = uuid()
            val params = fields("name" to "通常", "engineId" to ENGINE_ID)
            val persistent = instance.call("profile.create", params, key)
            assertEquals(persistent.toString(), instance.call("profile.create", params, key).toString())
            val sensitive = "private-" + uuid()
            instance.call("profile.create", fields("name" to sensitive, "engineId" to ENGINE_ID,
                "isEphemeral" to true), uuid())
            val owner = Snapshot.parse(instance.command("state.snapshot")).profiles.first { !it.privateMode }
            val stamp = System.currentTimeMillis()
            val download = fields("id" to uuid(), "profileID" to owner.id, "state" to "downloading",
                "receivedBytes" to 0, "createdAt" to stamp, "updatedAt" to stamp)
            instance.command("download.save", "value" to download)
            assertEquals(2, Snapshot.parse(instance.command("state.snapshot")).profiles.size)
            instance.shutdown()
            assertFalse(database.readBytes().toString(Charsets.UTF_8).contains(sensitive))
            instance.start()
            instance.command("runtime.recover")
            val restored = Snapshot.parse(instance.command("state.snapshot"))
            assertEquals("failed", restored.downloads.single().getString("state"))
            assertEquals(listOf("通常"), restored.profiles.map { it.name })
            assertFalse(restored.profiles.any { it.privateMode })
            assertEquals(persistent.toString(), instance.call("profile.create", params, key).toString())
            Unit
        } finally {
            instance.shutdown()
            home.deleteRecursively()
        }
    }

    @Test
    fun externalIntentsRejectPrivilegedURLs() {
        for (blocked in listOf("javascript:alert(1)", "file:///data/", "content://local/id", "https://user@host/",
                      "data:text/html,test", "intent://test", "https://a\\@b/", "https://a/\n")) {
            assertFalse(blocked, webUrl(blocked))
        }
        assertTrue(webUrl("https://example.org/"))
    }

    @Test
    fun openCodeModelListSeparatesProviderHeadingsFromSelectableModels() {
        val groq = AgentLlmProvider("groq", "Groq")
        val router = AgentLlmProvider("openrouter", "OpenRouter")
        val first = AgentModel("groq/openai/gpt-oss-20b", "GPT-OSS 20B", groq)
        val second = AgentModel("openrouter/openai/gpt-oss-20b", first.name, router)
        val extra = AgentModel("groq/openai/gpt-oss-120b", "GPT-OSS 120B", groq)
        val google = AgentModel("google/gemini-demo", "Gemini", AgentLlmProvider("google", "Google"))
        val dynamic = AgentModel("deepseek/test", "Example", AgentLlmProvider("deepseek", "DeepSeek"))
        val standard = AgentModel("openrouter/example/sample", "Sample", router)
        val tagged = AgentModel("openrouter/example/sample:free", "Sample:free", router)
        ActivityScenario.launch(BrowserActivity::class.java).use { screen ->
            screen.awaitModel("core ready") { ready }
            screen.onActivity { activity ->
                var selected: String? = null
                val dialog = AgentTabView(activity).openCodeModelDialog(
                    listOf(first, second, extra, google, dynamic, standard, tagged), first.id
                ) { selected = it }
                dialog.show()
                try {
                    val views = checkNotNull(dialog.window).decorView.allViews
                    val list = views.filterIsInstance<ListView>().single()
                    val search = views.filterIsInstance<EditText>().single()
                    val rows = list.adapter
                    assertEquals(11, rows.count)
                    search.setText("sample")
                    assertEquals(3, rows.count)
                    for ((index, choice) in listOf(standard, tagged).withIndex()) {
                        assertTrue(rows.isEnabled(index + 1))
                        val name = rows.getView(index + 1, null, list).allViews.filterIsInstance<TextView>().first()
                        assertEquals(choice.name, name.text.toString())
                    }
                    search.setText(":free")
                    assertEquals(2, rows.count)
                    assertEquals(tagged.id, (rows.getItem(1) as AgentModelRow.Choice).model.id)
                    for (choice in listOf(google, dynamic)) {
                        val source = checkNotNull(choice.llmProvider)
                        search.setText(source.name)
                        assertEquals(2, rows.count)
                        val heading = rows.getView(0, null, list).allViews.filterIsInstance<TextView>().first()
                        assertEquals(source.name, heading.text.toString())
                        assertNotNull(heading.compoundDrawablesRelative[0])
                        val name = rows.getView(1, null, list).allViews.filterIsInstance<TextView>().first()
                        assertEquals(choice.name, name.text.toString())
                    }
                    search.setText("20b")
                    assertEquals(4, rows.count)
                    for ((index, item) in listOf(first, second).withIndex()) {
                        val heading = index * 2
                        assertFalse(rows.isEnabled(heading))
                        val title = rows.getView(heading, null, list).allViews.filterIsInstance<TextView>().first()
                        assertEquals(checkNotNull(item.llmProvider).name, title.text.toString())
                        assertTrue(rows.isEnabled(heading + 1))
                        val row = rows.getView(heading + 1, null, list)
                        val name = row.allViews.filterIsInstance<TextView>().first().text.toString()
                        assertEquals(item.name, name)
                        assertEquals(item.id == first.id, row.isSelected)
                    }
                    assertNull(selected)
                    search.setText("openrouter 20b")
                    assertEquals(2, rows.count)
                    list.performItemClick(rows.getView(1, null, list), 1, rows.getItemId(1))
                    assertEquals(second.id, selected)
                    assertFalse(dialog.isShowing)
                } finally {
                    dialog.dismiss()
                }
            }
        }
    }

    @Test
    fun agentTabIsNativeScopedAndRestoresAfterRotation() {
        ActivityScenario.launch(BrowserActivity::class.java).use { screen ->
            screen.awaitModel("core ready") { ready }
            val original = screen.perform { profileId }
            val profile = screen.perform { createProfile("Agent"); profileId }
            val first = screen.perform { checkNotNull(active).tab.id }
            val agent = screen.perform {
                submitAddress("gargantua://agents")
                check(active?.committed == null && tabs.all { it.url == null } && history.isEmpty())
                check(tabs.size == 2 && agentTab != null)
                val workspace = checkNotNull(agentTab)
                val firstModel = fields("id" to "m1", "name" to "First")
                val secondModel = fields("id" to "m2", "name" to "Second")
                workspace.replaceModels(fields("models" to JSONArray(listOf(firstModel, secondModel)), "defaultModel" to "m1"))
                check(workspace.modelName == "First" && workspace.requestedModel == null)
                workspace.chooseModel("m2")
                check(workspace.modelName == "Second")
                workspace.chooseModel("not-listed")
                check(workspace.selectedModel == "m2")
                workspace.replaceModels(fields("models" to JSONArray(listOf(firstModel))))
                check(workspace.selectedModel == null && workspace.modelName == AgentProvider.CODEX.title)
                workspace.chooseModel("m1")
                workspace.filter = "codex only"
                check(AgentProvider.entries.map { it.key } == listOf("codex", "grok", "opencode"))
                workspace.selectProvider(AgentProvider.OPENCODE)
                check(workspace.provider.title == "OpenCode")
                check(workspace.models.isEmpty() && workspace.selectedModel == null && workspace.filter.isEmpty())
                check(workspace.modelName == "モデルを選択")
                val groq = fields("id" to "groq/openai/gpt-oss-20b", "name" to "GPT-OSS 20B",
                    "llmProvider" to fields("id" to "groq", "name" to "Groq"))
                val router = fields("id" to "openrouter/google/gemma-4-31b-it:free", "name" to "Gemma 4 31B:free",
                    "llmProvider" to fields("id" to "openrouter", "name" to "OpenRouter"))
                val same = fields("id" to "openrouter/openai/gpt-oss-20b", "name" to "GPT-OSS 20B",
                    "llmProvider" to fields("id" to "openrouter", "name" to "OpenRouter"))
                val google = fields("id" to "google/gemini-example", "name" to "Gemini Example",
                    "llmProvider" to fields("id" to "google", "name" to "Google"))
                workspace.replaceModels(fields("models" to JSONArray(listOf(groq, router, same, google)),
                    "defaultModel" to groq.getString("id")))
                check(workspace.selectedModel == null && workspace.requestedModel == groq.getString("id"))
                for ((id, choice) in workspace.models) {
                    workspace.chooseModel(id)
                    check(workspace.modelName == choice.name && workspace.provider == AgentProvider.OPENCODE)
                    check(workspace.activeChoice == choice && choice.llmProvider?.id == id.substringBefore('/'))
                    check(workspace.requestedModel == id)
                    check(choice.matches("Gemma :free") == id.contains("gemma"))
                }
                val models = workspace.models.values.toList()
                val rows = modelRows(models, "20b")
                check(rows.filterIsInstance<AgentModelRow.Heading>().map { it.source.name } == listOf("Groq", "OpenRouter"))
                check(rows.filterIsInstance<AgentModelRow.Choice>().map { it.model.id } == listOf(models[0].id, models[2].id))
                check(modelRows(models, "OpenRouter 20b").size == 2)
                check(!AgentModel("groq/openai/gpt-oss-120b", "GPT-OSS 120B").matches("groq 20b"))
                check(AgentModel.hiddenRoute(models[0].id).llmProvider == models[0].llmProvider)
                check(AgentModel.hiddenRoute("google/gemini-example").llmProvider == AgentLlmProvider("google", "Google"))
                check(modelRows(models, "Google Gemini").filterIsInstance<AgentModelRow.Choice>().single().model == models[3])
                check(workspace.models.size == 4)
                workspace.filter = "opencode"
                workspace.selectProvider(AgentProvider.GROK)
                check(workspace.provider == AgentProvider.GROK && workspace.filter.isEmpty())
                check(workspace.selectedModel == null && workspace.models.isEmpty())
                checkNotNull(active).tab.id
            }
            screen.recreate()
            screen.awaitModel("agent tab restored") {
                ready && agentTab?.provider == AgentProvider.GROK && active?.tab?.id == agent
            }
            screen.perform {
                selectTab(first)
                check(agentTab == null)
                openAgentTab()
                check(active?.tab?.id == agent)
                check(runCatching { submitAddress("gargantua://agents?prompt=unsafe") }.isFailure)
                check(runCatching { receive("gargantua://agents") }.isFailure)
                closeTab(agent)
                check(!isAgentTab(agent))
                createProfile("Private", true)
                check(runCatching { openAgentTab() }.isFailure)
                check(agentTab == null)
                closeTab(checkNotNull(active).tab.id)
                activate(original)
                deleteProfile(profile)
            }
        }
    }

    @Test
    fun localNavigationIsScopedToTheTabAndNeverSentToGecko() {
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val folder = File(context.filesDir, "Documents/資料 #" + uuid()).apply { check(mkdirs()) }
        val html = File(folder, "猫 100%.html")
        val script = "<script>document.title='never executed'</script>"
        html.writeText(script)
        File(folder, ".hidden").writeText("hidden")
        File(folder, "Subfolder").mkdir()
        try {
            ActivityScenario.launch(BrowserActivity::class.java).use { screen ->
                screen.awaitModel("core ready") { ready }
                val original = screen.perform { profileId }
                val tab = screen.perform {
                    createProfile("ローカル", true)
                    val id = checkNotNull(active).tab.id
                    check(runCatching { address(html.path) }.isFailure)
                    check(runCatching { submitAddress("/data/data") }.isFailure)
                    check(runCatching { submitAddress("~/../") }.isFailure)
                    submitAddress("~")
                    check(files.path?.parent == null)
                    submitAddress("./" + folder.name)
                    id
                }
                screen.awaitModel("local directory") { files.content is LocalContent.Directory }
                screen.assertFileMenuOnLongPress(html.name)
                screen.perform {
                    val items = (files.content as LocalContent.Directory).entries
                    check(items.first().directory)
                    check(items.single { it.hidden }.name == ".hidden")
                    val saved = showsHidden
                    showsHidden = !saved
                    check(showsHidden != saved)
                    showsHidden = saved
                    submitAddress("./" + html.name)
                }
                screen.awaitModel("inert HTML text") { (files.content as? LocalContent.Text)?.value == script }
                screen.recreate()
                screen.awaitModel("file after rotation") { files.path?.item?.name == html.name }
                screen.perform {
                    check(files.path?.address == "~/" + folder.name + "/" + html.name)
                    files.open(checkNotNull(files.path?.parent))
                    check(files.path?.item?.name == folder.name)
                    files.back()
                    check(files.path?.item?.name == html.name)
                    files.back()
                    submitAddress(html.toURI().toASCIIString())
                    check(!files.canGoForward)
                    val other = run { newTab(); checkNotNull(active).tab.id }
                    check(files.path == null)
                    selectTab(tab)
                    check(files.path?.item?.name == html.name)
                    repeat(3) { files.back() }
                    check(files.path == null && files.canGoForward)
                    files.forward()
                    check(files.path?.address == "~")
                    check(active?.committed == null && history.isEmpty() && tabs.all { it.url == null })
                    closeTab(tab)
                    check(files.location(tab) == null)
                    closeTab(other)
                    activate(original)
                }
            }
        } finally {
            folder.deleteRecursively()
        }
    }

    @Test
    fun stagedTransferSurvivesRotationAndRejectsDeletionUntilCommitted() {
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val destination = File(context.cacheDir, uuid())
        val packet = ByteArray(83_201) { it.toByte() }
        val gate = CountDownLatch(1)
        val body = object : java.io.ByteArrayInputStream(packet) {
            override fun read(bytes: ByteArray, offset: Int, length: Int): Int {
                check(gate.await(15, TimeUnit.SECONDS))
                return super.read(bytes, offset, length)
            }
        }
        try {
            ActivityScenario.launch(BrowserActivity::class.java).use { screen ->
                screen.awaitModel("core ready") { ready }
                val original = screen.perform { profileId }
                val id = uuid()
                val owner = screen.perform {
                    createProfile("保存テスト")
                    val stamp = System.currentTimeMillis()
                    val record = fields("id" to id, "profileID" to profileId, "state" to "downloading",
                        "receivedBytes" to 0, "createdAt" to stamp, "updatedAt" to stamp,
                        "sourceURL" to "https://example.invalid/file", "suggestedFilename" to "file")
                    transfer(record, checkNotNull(active), body, Uri.fromFile(destination), context.contentResolver)
                    check(runCatching { deleteProfile(profileId) }.isFailure)
                    profileId
                }
                screen.recreate()
                screen.awaitModel("transfer still active") { transferringProfile == owner }
                assertFalse(destination.exists())
                gate.countDown()
                screen.awaitModel("transfer finished") {
                    transferringProfile == null && state.downloads.any {
                        it.text("id") == id && it.text("state") == "completed" && it.getInt("receivedBytes") == packet.size
                    }
                }
                assertArrayEquals(packet, destination.readBytes())
                screen.perform { activate(original); deleteProfile(owner) }
            }
        } finally {
            gate.countDown()
            destination.delete()
        }
    }

    @Test
    fun backgroundPressureRecreatesOnlySafeInactivePages() {
        Site().use { site ->
            ActivityScenario.launch(BrowserActivity::class.java).use { screen ->
                screen.awaitModel("core ready") { ready }
                val original = screen.perform { profileId }
                val owner = screen.perform { createProfile("省メモリ"); profileId }
                val saved = screen.perform { address(site.url("write")); active!! }
                screen.awaitModel("committed GET") {
                    history.singleOrNull()?.title == "stored" && tabs.single().replay
                }
                val form = screen.perform { newTab(site.url("form")); active!! }
                screen.awaitModel("form submission") {
                    form.committed == site.url("submitted") && history.firstOrNull()?.title == "submitted" &&
                        tabs.any { it.id == form.tab.id && !it.replay }
                }
                val visits = screen.perform { history.map { it.id } }
                val selected = screen.perform { newTab(); active!! }
                screen.onActivity { it.onTrimMemory(ComponentCallbacks2.TRIM_MEMORY_BACKGROUND) }
                screen.awaitModel("release safe inactive view") {
                    !current(saved) && !saved.session.isOpen && active === selected && current(form)
                }
                screen.perform { selectTab(saved.tab.id) }
                screen.awaitModel("restore without a duplicate visit") {
                    active !== saved && active?.committed == site.url("write") &&
                        active?.loading == false && history.map { it.id } == visits
                }
                screen.perform { selectTab(form.tab.id) }
                screen.awaitModel("retain original POST result") {
                    active === form && form.committed == site.url("submitted")
                }
                assertEquals(1, site.posts.get())
                assertEquals(0, site.repeatedAsGet.get())
                screen.perform { activate(original); deleteProfile(owner) }
            }
        }
    }

    @Test
    fun realGeckoNavigationSurvivesRecreationAndIsolatesProfiles() {
        Site().use { site ->
            ActivityScenario.launch(BrowserActivity::class.java).use { screen ->
                screen.awaitModel("core ready") { ready }
                val original = screen.perform { profileId }
                val first = screen.perform { createProfile("テスト A"); profileId }
                val session = screen.perform { address(site.url("write")); active!!.session }
                screen.awaitModel("first visit") {
                    history.singleOrNull()?.title == "stored" && active?.committed == site.url("write")
                }
                screen.perform { toggleBookmark() }
                screen.recreate()
                screen.awaitModel("reattachment") {
                    active?.session === session && bookmarks.singleOrNull()?.url == site.url("write")
                }
                screen.perform { address(site.url("read")) }
                screen.awaitModel("profile cookie") { history.size == 2 && history.first().title == "present" }
                screen.perform { check(active!!.canGoBack); active!!.session.goBack() }
                screen.awaitModel("go back") { active?.committed == site.url("write") && active?.canGoForward == true }
                val second = screen.perform { createProfile("テスト B"); profileId }
                screen.perform { check(bookmarks.isEmpty()); address(site.url("read")) }
                screen.awaitModel("separate cookie jar") { history.singleOrNull()?.title == "empty" }
                val privateId = screen.perform { createProfile("テスト 非公開", true); profileId }
                screen.perform { address(site.url("read")) }
                screen.awaitModel("private cookie jar") { history.singleOrNull()?.title == "empty" && profile.privateMode }
                val pending = screen.perform {
                    receive(site.url("pending-first"))
                    val choice = checkNotNull(incoming)
                    check(privateId !in choice.profiles)
                    check(!choice.origin.contains("pending-first"))
                    receive(site.url("pending-second"))
                    check(incoming == choice)
                    choice
                }
                screen.recreate()
                screen.awaitModel("pending choice restored") { incoming == pending && profile.privateMode }
                screen.perform {
                    try {
                        resolveIncoming(pending.id, privateId)
                        error("Private profile was offered an external address")
                    } catch (_: CoreFailure) { check(incoming == pending) }
                    resolveIncoming(pending.id, null)
                    val next = checkNotNull(incoming)
                    check(next.id != pending.id)
                    resolveIncoming(pending.id, second)
                    check(incoming == next)
                    resolveIncoming(next.id, second)
                }
                screen.awaitModel("only chosen address opened") {
                    profileId == second && incoming == null &&
                        history.size == 2 && history.first().url == site.url("pending-second")
                }
                screen.perform { activate(privateId); closeTab(active!!.tab.id) }
                screen.awaitModel("private tab cleanup") {
                    state.profiles.none { it.id == privateId } && state.history[privateId] == null
                }
                screen.perform { activate(first); check(bookmarks.size == 1); clearHistory() }
                screen.awaitModel("history removed") { history.isEmpty() }
                screen.perform { activate(original); deleteProfile(first); deleteProfile(second) }
                screen.awaitModel("test cleanup") { profileId == original && state.profiles.none { it.id == first || it.id == second } }
            }
        }
    }

    // The first row is a folder. An accessibility long press on another row
    // must open that file's menu, even if the list selection has not moved.
    private fun ActivityScenario<BrowserActivity>.assertFileMenuOnLongPress(name: String) {
        val runner = InstrumentationRegistry.getInstrumentation()
        val ui = runner.getUiAutomation(UiAutomation.FLAG_DONT_SUPPRESS_ACCESSIBILITY_SERVICES)
        val target = runner.targetContext.packageName
        val info = checkNotNull(ui.serviceInfo)
        val originalFlags = info.flags
        // A system overlay can take focus while the list or its popup is visible.
        info.flags = originalFlags or AccessibilityServiceInfo.FLAG_RETRIEVE_INTERACTIVE_WINDOWS
        ui.serviceInfo = info
        fun find(label: String): AccessibilityNodeInfo {
            val limit = SystemClock.elapsedRealtime() + 20_000
            while (SystemClock.elapsedRealtime() < limit) {
                for (window in ui.windows) {
                    val root = window.root ?: continue
                    if (root.packageName != target) continue
                    root.findAccessibilityNodeInfosByText(label).firstOrNull {
                        it.packageName == target && it.isVisibleToUser && it.text?.toString() == label
                    }?.let { return it }
                }
                SystemClock.sleep(80)
            }
            error("Missing file action or row: $label, active package: ${ui.rootInActiveWindow?.packageName}")
        }
        try {
            var node = find(name)
            while (!node.isLongClickable) node = checkNotNull(node.parent)
            check(node.performAction(AccessibilityNodeInfo.ACTION_LONG_CLICK))
            find("ほかのアプリで開く")
        } finally {
            info.flags = originalFlags
            ui.serviceInfo = info
            onActivity { it.closeContextMenu() }
        }
    }

    private fun <T> ActivityScenario<BrowserActivity>.perform(block: suspend BrowserModel.() -> T): T {
        val value = CompletableFuture<T>()
        onActivity { activity ->
            activity.model.submit {
                try { value.complete(block()) }
                catch (e: Throwable) { value.completeExceptionally(e) }
            }
        }
        return value.get(20, TimeUnit.SECONDS)
    }

    private fun ActivityScenario<BrowserActivity>.awaitModel(description: String, condition: BrowserModel.() -> Boolean) {
        val end = SystemClock.elapsedRealtime() + 20_000
        var observed = ""
        while (SystemClock.elapsedRealtime() < end) {
            var success = false
            onActivity { activity ->
                val m = activity.model
                success = m.condition()
                if (m.ready) observed = "loading=" + m.active?.loading + " title=" + m.active?.title +
                    " history=" + m.history.map { it.title } + " failure=" + m.active?.failure +
                    " replay=" + m.tabs.map { it.replay }
            }
            if (success) return
            SystemClock.sleep(90)
        }
        fail("Timed out waiting for $description. $observed")
    }

    /** Loopback-only origin exercises real engine network and cookie storage. */
    private class Site : AutoCloseable {
        val posts = AtomicInteger()
        val repeatedAsGet = AtomicInteger()
        private val server = ServerSocket(0, 10, InetAddress.getByName("127.0.0.1"))
        private val worker = thread(isDaemon = true, name = "gargantua-test-server") {
            while (!server.isClosed) {
                try {
                    server.accept().use { socket ->
                        socket.soTimeout = 4000
                        val reader = socket.getInputStream().bufferedReader()
                        val request = reader.readLine() ?: return@use
                        var hasCookie = false
                        while (true) {
                            val header = reader.readLine()
                            if (header.isNullOrEmpty()) break
                            if (header.startsWith("Cookie:", true) && header.contains("isolated=yes")) hasCookie = true
                        }
                        val write = request.startsWith("GET /write ")
                        val title = when {
                            request.startsWith("POST /submitted ") -> { posts.incrementAndGet(); "submitted" }
                            request.startsWith("GET /submitted ") -> { repeatedAsGet.incrementAndGet(); "unexpected" }
                            write -> "stored"
                            hasCookie -> "present"
                            else -> "empty"
                        }
                        val body = if (request.startsWith("GET /form ")) {
                            "<form method=post action=/submitted></form><script>document.forms[0].submit()</script>"
                        } else "<html><title>$title</title><body>$title</body></html>"
                        val cookie = if (write) "Set-Cookie: isolated=yes; Path=/; SameSite=Lax\r\n" else ""
                        socket.getOutputStream().write(("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n" + cookie +
                            "Cache-Control: no-store\r\nContent-Length: " + body.length +
                            "\r\nConnection: close\r\n\r\n$body").toByteArray())
                    }
                } catch (_: SocketException) {
                    if (server.isClosed) break
                } catch (_: java.net.SocketTimeoutException) { /* Browser preconnect. */ }
            }
        }
        fun url(path: String) = "http://127.0.0.1:" + server.localPort + "/" + path
        override fun close() { server.close(); worker.join(5000) }
    }
}
