package org.gargantua.browser

import android.util.Xml
import okhttp3.CookieJar
import okhttp3.Credentials
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.xmlpull.v1.XmlPullParser
import java.io.StringReader
import java.util.concurrent.TimeUnit

internal class CloudDAV(target: CloudTarget, private val http: OkHttpClient = client) : CloudTransport {
    private val root = directory(target.location)
    private val auth = Credentials.basic(checkNotNull(target.user), checkNotNull(target.password), Charsets.UTF_8)

    companion object {
        private val client by lazy {
            OkHttpClient.Builder().cookieJar(CookieJar.NO_COOKIES)
                .followRedirects(false).followSslRedirects(false).retryOnConnectionFailure(false)
                .callTimeout(60, TimeUnit.SECONDS).build()
        }
        fun directory(text: String): HttpUrl {
            val url = text.trim().toHttpUrlOrNull()
            if (url == null || !url.isHttps || url.encodedUsername.isNotEmpty() || url.encodedPassword.isNotEmpty() ||
                url.query != null || url.fragment != null || text.contains('\\') || text.any { it.isISOControl() }) {
                throw CloudIssue("認証情報やクエリを含まない HTTPS のフォルダ URL を指定してください。")
            }
            return if (url.encodedPath.endsWith('/')) url else url.newBuilder().addPathSegment("").build()
        }
    }
    private fun request(name: String? = null): Request.Builder {
        require(name == null || syncName.matches(name))
        val url = if (name != null) root.newBuilder().addPathSegment(name).build() else root
        return Request.Builder().url(url).header("Authorization", auth)
    }

    private fun <T> perform(req: Request.Builder, codes: Set<Int>, read: (okhttp3.Response) -> T): T =
        http.newCall(req.build()).execute().use { response ->
            when (response.code) {
                in codes -> read(response)
                401, 403 -> throw CloudIssue("ユーザー名、アプリパスワード、書き込み権限を確認してください。")
                409, 412, 423 -> throw CloudIssue("ファイルが変更されたため再試行します。")
                else -> throw CloudIssue("WebDAV の接続先を確認してください。（HTTP ${response.code}）")
            }
        }

    override fun list(): List<String> {
        val body = """<d:propfind xmlns:d="DAV:"><d:prop><d:getetag/></d:prop></d:propfind>"""
        val req = request().header("Depth", "1").method("PROPFIND", body.toRequestBody("application/xml; charset=utf-8".toMediaType()))
        val xml = perform(req, setOf(207)) { String(it.body.byteStream().bounded(1024 * 1024), Charsets.UTF_8) }
        require(!xml.contains("<!DOCTYPE", true) && !xml.contains("<!ENTITY", true) && '\u0000' !in xml)
        val parser = Xml.newPullParser().apply {
            setFeature(XmlPullParser.FEATURE_PROCESS_NAMESPACES, true)
            setFeature(XmlPullParser.FEATURE_PROCESS_DOCDECL, false)
            setInput(StringReader(xml))
        }
        var rootFound = false
        var response = false
        val names = mutableSetOf<String>()
        while (parser.next() != XmlPullParser.END_DOCUMENT) {
            require(parser.depth < 32)
            if (parser.eventType != XmlPullParser.START_TAG) continue
            val dav = parser.namespace == "DAV:"
            if (parser.depth == 1) rootFound = dav && parser.name == "multistatus"
            if (parser.depth == 2) response = dav && parser.name == "response"
            if (parser.depth == 3 && dav && response && parser.name == "href") {
                val url = root.resolve(parser.nextText().trim()) ?: continue
                val name = url.pathSegments.lastOrNull() ?: continue
                if (syncName.matches(name) && url == root.newBuilder().addPathSegment(name).build()) names += name
            }
        }
        require(rootFound)
        return names.sorted()
    }

    override fun read(name: String) = checkNotNull(readIfChanged(name, null))

    override fun readIfChanged(name: String, tag: String?): CloudFile? {
        val req = request(name)
        if (tag != null) req.header("If-None-Match", tag)
        return perform(req, if (tag == null) setOf(200) else setOf(200, 304)) {
            if (it.code == 304) null else CloudFile(it.body.byteStream().bounded(cloudLimit(name)), it.header("ETag"))
        }
    }

    override fun write(name: String, data: ByteArray, replacing: CloudSignature?) {
        val req = request(name).put(data.toRequestBody("application/octet-stream".toMediaType()))
        val tag = replacing?.strongTag
        if (replacing == null) req.header("If-None-Match", "*")
        else if (tag != null) req.header("If-Match", tag)
        else if (read(name).signature.digest != replacing.digest) throw CloudIssue("変更を検出しました。再試行します。")
        perform(req, setOf(200, 201, 204)) { }
    }
}
