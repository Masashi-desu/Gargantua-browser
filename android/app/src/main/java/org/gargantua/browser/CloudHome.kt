package org.gargantua.browser

import android.content.Context
import android.util.Base64
import android.webkit.MimeTypeMap
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebView
import android.webkit.WebViewClient
import org.json.JSONObject
import java.io.ByteArrayInputStream

private const val HOME = "https://home.gargantua.invalid/"
private const val DOCUMENT = HOME + "index.html"
private const val POLICY = "default-src 'none'; script-src 'none'; img-src 'self' data:; style-src 'self' 'unsafe-inline'; font-src 'self' data:; form-action 'none'; base-uri 'none'"

// No JavaScript, native bindings, file: or content: access. Every resource
// resolves to a validated package member or a local failure response.
internal fun approvedHomeView(context: Context, home: JSONObject, open: (String) -> Unit): WebView {
    val files = home.getJSONObject("files")
    return WebView(context).apply {
        settings.apply {
            allowFileAccess = false
            allowContentAccess = false
            javaScriptEnabled = false
            domStorageEnabled = false
            blockNetworkLoads = true
        }
        isLongClickable = false
        setOnLongClickListener { true }
        webViewClient = object : WebViewClient() {
            override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean {
                val url = request.url.toString()
                if (request.isForMainFrame && request.hasGesture() && !url.startsWith(HOME) && webUrl(url)) open(url)
                return true
            }

            override fun shouldInterceptRequest(view: WebView, request: WebResourceRequest): WebResourceResponse {
                fun deny() = WebResourceResponse("text/plain", "utf-8", 403, "Forbidden", emptyMap(), null)
                if (!request.url.toString().startsWith(HOME) || request.method != "GET" ||
                    (request.isForMainFrame && request.url.toString() != DOCUMENT)) return deny()
                val path = request.url.path?.removePrefix("/") ?: return deny()
                val body = files.text(path) ?: return deny()
                val content = Base64.decode(body, Base64.DEFAULT)
                val mime = MimeTypeMap.getSingleton().getMimeTypeFromExtension(path.substringAfterLast('.').lowercase())
                    ?: "application/octet-stream"
                val headers = mapOf("Content-Security-Policy" to POLICY, "Cache-Control" to "no-store",
                    "X-Content-Type-Options" to "nosniff", "Referrer-Policy" to "no-referrer")
                return WebResourceResponse(mime, if (mime.startsWith("text/")) "UTF-8" else null, 200, "OK",
                    headers, ByteArrayInputStream(content))
            }
        }
        loadUrl(DOCUMENT)
    }
}
