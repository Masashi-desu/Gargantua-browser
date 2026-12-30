package org.gargantua.browser

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.util.UUID

internal const val ENGINE_ID = "org.gargantua.engine.gecko"
internal fun uuid() = UUID.randomUUID().toString()
internal fun fields(vararg pairs: Pair<String, Any?>) = JSONObject().also { obj ->
    for ((key, value) in pairs) if (value != null) obj.put(key, value)
}
internal fun JSONArray.objects() = List(length()) { getJSONObject(it) }
internal fun JSONObject.text(key: String) = if (isNull(key)) null else getString(key)
internal class CoreFailure(val kind: String, message: String) : Exception(message)

/** An ordered FFI channel. The JNI layer owns no state other than an opaque Rust handle. */
internal class CoreBridge(private val database: File) {
    private external fun open(path: ByteArray): Long
    private external fun exchange(handle: Long, frame: ByteArray): ByteArray
    private external fun close(handle: Long)
    private var handle = 0L
    private val mutex = Mutex()

    companion object {
        init { System.loadLibrary("gargantua_android") }
    }

    suspend fun start() = withContext(Dispatchers.IO) {
        mutex.withLock {
            check(handle == 0L)
            database.parentFile?.let { check(it.isDirectory || it.mkdirs()) }
            handle = open(database.absolutePath.toByteArray())
            try {
                val nonce = uuid()
                val hello = send("system.hello", fields(
                    "nonce" to nonce, "minVersion" to 1, "maxVersion" to 1,
                    "requiredFeatures" to JSONArray(listOf("browser.v1", "surface.generations", "operations",
                        "route.choices", "route.open", "media.one-use", "profiles.private", "recovery.v1", "sync.v1", "sync.pair.v2"))
                )) as JSONObject
                check(hello.getString("nonce") == nonce && hello.getInt("version") == 1)
                Unit
            } catch (error: Exception) {
                close(handle)
                handle = 0L
                throw error
            }
        }
    }

    private fun send(method: String, params: JSONObject, key: String? = null): Any {
        check(handle != 0L)
        val id = uuid()
        val request = fields(
            "jsonrpc" to "2.0", "id" to id, "method" to method, "params" to params,
            "meta" to fields(
                "protocolVersion" to 1, "requestId" to id, "traceId" to uuid(),
                "deadlineUnixMs" to System.currentTimeMillis() + 30_000L, "idempotencyKey" to key
            )
        )
        val response = JSONObject(String(exchange(handle, request.toString().toByteArray()), Charsets.UTF_8))
        check(response.getString("jsonrpc") == "2.0" && response.getString("id") == id)
        response.optJSONObject("error")?.let { fault ->
            throw CoreFailure(fault.getJSONObject("data").getString("kind"), fault.getString("message"))
        }
        return response.get("result")
    }

    suspend fun call(method: String, parameters: JSONObject = JSONObject(), key: String? = null): Any =
        withContext(Dispatchers.IO) { mutex.withLock { send(method, parameters, key) } }

    suspend fun command(method: String, vararg args: Pair<String, Any?>) =
        call(method, fields(*args)) as JSONObject

    suspend fun shutdown() = withContext(Dispatchers.IO) {
        mutex.withLock {
            if (handle != 0L) close(handle)
            handle = 0L
        }
    }
}

internal data class Profile(val id: String, val name: String, val privateMode: Boolean, val settings: JSONObject)
internal data class Tab(val id: String, val profile: String, val engine: String, val title: String, val url: String?, val replay: Boolean)
internal data class Entry(val id: String, val title: String, val url: String)
internal data class Snapshot(
    val profiles: List<Profile>, val tabs: List<Tab>, val selected: Map<String, String>,
    val favorites: Map<String, List<Entry>>, val bookmarks: Map<String, List<Entry>>, val history: Map<String, List<Entry>>,
    val rules: List<JSONObject>, val downloads: List<JSONObject>
) {
    fun displayName(profile: Profile): String {
        val duplicate = profiles.any {
            it.id != profile.id && it.privateMode == profile.privateMode && it.name == profile.name
        }
        return if (duplicate) profile.name + " · " + profile.id.take(8).uppercase() else profile.name
    }

    companion object {
        fun parse(value: JSONObject): Snapshot {
            fun records(key: String) = value.getJSONArray(key).objects()
            fun entries(key: String) = records(key).filterNot { it.isNull("url") }
                .groupBy({ it.getString("profileID") }) {
                    Entry(it.getString("id"), it.getString("title"), it.getString("url"))
                }
            return Snapshot(
                records("profiles").map {
                    Profile(it.getString("id"), it.getString("name"), it.getBoolean("isEphemeral"), it)
                },
                records("tabs").map {
                    Tab(it.getString("id"), it.getString("profileID"), it.getString("engineID"),
                        it.getString("title"), it.text("url"), it.text("replaySafety") == "safeGET")
                },
                records("windows").filterNot { it.isNull("selectedTabID") }.associate {
                    it.getString("profileID") to it.getString("selectedTabID")
                }, entries("launcherItems"), entries("bookmarks"), entries("history"), records("urlRules"), records("downloads")
            )
        }
    }
}
