package org.gargantua.browser

import android.Manifest
import android.app.AlertDialog
import androidx.core.net.toUri
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.lifecycleScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import org.json.JSONObject
import android.webkit.URLUtil
import androidx.activity.result.contract.ActivityResultContracts
import org.mozilla.geckoview.GeckoResult
import org.mozilla.geckoview.GeckoSession.PermissionDelegate
import org.mozilla.geckoview.GeckoSession.PromptDelegate
import org.mozilla.geckoview.WebResponse
import java.io.InputStream

/** A picker answer is valid for exactly one tab, document and activity instance. */
internal class PlatformBroker(private val activity: BrowserActivity, private val model: BrowserModel) {
    private data class Target(val page: EngineSession, val navigationId: String = page.navigationId)
    private fun valid(target: Target) = model.files.path == null && model.active === target.page && target.page.navigationId == target.navigationId &&
        model.screen === activity && !activity.isFinishing && !activity.isDestroyed

    private data class Upload(
        val target: Target, val prompt: PromptDelegate.FilePrompt, val reply: GeckoResult<PromptDelegate.PromptResponse>
    )
    private data class Download(
        val target: Target, val url: String, val name: String, val body: InputStream
    )
    private data class Permission(
        val target: Target, val permissions: List<String>, val callback: PermissionDelegate.Callback
    )
    private var upload: Upload? = null
    private var saving: Download? = null
    private var pendingPermission: Permission? = null
    private class Capture(
        val target: Target, val parameters: JSONObject,
        val video: PermissionDelegate.MediaSource?, val audio: PermissionDelegate.MediaSource?,
        val callback: PermissionDelegate.MediaCallback
    ) {
        var dialog: AlertDialog? = null
        var expiry: Job? = null
    }
    private var capture: Capture? = null

    private val documents = activity.registerForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { uris ->
        val request = upload ?: return@registerForActivityResult
        upload = null
        if (request.prompt.isComplete) return@registerForActivityResult
        val count = if (request.prompt.type == PromptDelegate.FilePrompt.Type.MULTIPLE) 32 else 1
        val selected = uris.filter { it.scheme == "content" }.take(count)
        val response = if (valid(request.target) && selected.isNotEmpty()) {
            request.prompt.confirm(activity.applicationContext, selected.toTypedArray())
        } else request.prompt.dismiss()
        request.reply.complete(response)
    }

    private val destination = activity.registerForActivityResult(
        ActivityResultContracts.CreateDocument("application/octet-stream")
    ) { uri ->
        val job = saving ?: return@registerForActivityResult
        saving = null
        if (uri?.scheme != "content" || !valid(job.target)) {
            job.body.close()
            return@registerForActivityResult
        }
        val resolver = activity.contentResolver
        val page = job.target.page
        model.submit {
            if (!valid(job.target)) { job.body.close(); return@submit }
            val id = uuid()
            val started = System.currentTimeMillis()
            val record = fields("id" to id, "profileID" to page.profile.id, "tabID" to page.tab.id,
                "sourceURL" to job.url, "suggestedFilename" to job.name, "destinationToken" to id,
                "state" to "downloading", "receivedBytes" to 0, "createdAt" to started, "updatedAt" to started)
            // Do not hold the browser mailbox while a content provider or remote server is slow.
            transfer(record, page, job.body, uri, resolver)
        }
    }

    private val platformPermissions = activity.registerForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) { results ->
        val pending = pendingPermission ?: return@registerForActivityResult
        pendingPermission = null
        if (valid(pending.target) && pending.permissions.all { results[it] == true }) pending.callback.grant()
        else pending.callback.reject()
    }

    fun selectFile(page: EngineSession, prompt: PromptDelegate.FilePrompt): GeckoResult<PromptDelegate.PromptResponse> {
        val response = GeckoResult<PromptDelegate.PromptResponse>()
        if (model.active !== page || upload != null || prompt.type == PromptDelegate.FilePrompt.Type.FOLDER) {
            response.complete(prompt.dismiss())
            return response
        }
        upload = Upload(Target(page), prompt, response)
        val types = prompt.mimeTypes.orEmpty().filter { it.contains('/') }.ifEmpty { listOf("*/*") }
        try { documents.launch(types.toTypedArray()) }
        catch (_: Exception) { upload = null; response.complete(prompt.dismiss()) }
        return response
    }

    fun download(page: EngineSession, response: WebResponse) {
        val body = response.body ?: return
        if (model.active !== page || saving != null || model.transferringProfile != null || page.profile.privateMode) {
            body.close()
            activity.notice("通常プロフィールで 1 件ずつダウンロードしてください。")
            return
        }
        val name = URLUtil.guessFileName(response.uri, response.headers["Content-Disposition"],
            response.headers["Content-Type"]).filterNot {
                it == '/' || it == '\\' || it.isISOControl() || it.category == CharCategory.FORMAT
            }.trim().trim('.').take(70).ifEmpty { "download" }
        saving = Download(Target(page), response.uri, name, body)
        try { destination.launch(name) }
        catch (_: Exception) { saving = null; body.close(); activity.notice("ファイルを保存できません。") }
    }

    fun requestPermissions(page: EngineSession, permissions: List<String>, callback: PermissionDelegate.Callback) {
        val permitted = setOf(Manifest.permission.CAMERA, Manifest.permission.RECORD_AUDIO)
        if (model.active !== page || pendingPermission != null || permissions.isEmpty() || !permissions.all { it in permitted } ||
            page.committed?.toUri()?.scheme != "https") { callback.reject(); return }
        pendingPermission = Permission(Target(page), permissions, callback)
        try { platformPermissions.launch(permissions.toTypedArray()) }
        catch (_: Exception) { pendingPermission = null; callback.reject() }
    }

    fun media(page: EngineSession, uri: String, video: PermissionDelegate.MediaSource?,
              audio: PermissionDelegate.MediaSource?, callback: PermissionDelegate.MediaCallback) {
        val requested = origin(uri)
        if (model.active !== page || capture != null || requested == null || origin(page.committed) != requested ||
            !activity.lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) ||
            (video == null && audio == null) ||
            (video != null && video.source != PermissionDelegate.MediaSource.SOURCE_CAMERA) ||
            (audio != null && audio.source != PermissionDelegate.MediaSource.SOURCE_MICROPHONE)) {
            callback.reject()
            return
        }
        val scopes = listOfNotNull(video?.let { "media.camera" }, audio?.let { "media.microphone" })
        val devices = listOfNotNull(video?.let { "カメラ" }, audio?.let { "マイク" }).joinToString("と")
        val item = Capture(Target(page), page.mediaParameters(requested, scopes), video, audio, callback)
        capture = item
        item.expiry = activity.lifecycleScope.launch {
            delay(25_000)
            finish(item, false)
        }
        model.submit {
            var showing = false
            try {
                if (!validCapture(item)) return@submit
                val reply = bridge.call("session.media.request", item.parameters) as JSONObject
                val promptId = reply.text("promptId") ?: return@submit
                if (!validCapture(item)) return@submit
                item.parameters.put("promptId", promptId)
                var allowed = false
                item.dialog = AlertDialog.Builder(activity)
                    .setTitle(devices + "の使用を許可しますか？")
                    .setMessage(reply.getString("origin"))
                    .setPositiveButton("今回のみ許可") { _, _ -> allowed = true }
                    .setNegativeButton("拒否", null)
                    .setOnDismissListener { answer(item, allowed) }.show()
                showing = true
            } finally {
                if (!showing) finish(item, false)
            }
        }
    }

    private fun origin(url: String?): String? {
        if (url == null || !webUrl(url)) return null
        val value = url.toUri()
        if (value.scheme != "https") return null
        val host = value.host?.lowercase()?.removeSurrounding("[", "]") ?: return null
        val port = if (value.port == -1 || value.port == 443) "" else ":" + value.port
        return "https://" + (if (host.contains(':')) "[$host]" else host) + port
    }

    private fun validCapture(item: Capture) = capture === item && valid(item.target) &&
        activity.lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) &&
        origin(item.target.page.committed) == item.parameters.getString("origin")

    private fun answer(item: Capture, allowed: Boolean) {
        if (capture !== item) return
        model.submit {
            var granted = false
            try {
                if (!validCapture(item)) return@submit
                val parameters = item.parameters.put("approved", allowed)
                val reply = bridge.call("session.media.resolve", parameters) as JSONObject
                val ref = reply.text("grantRef") ?: return@submit
                if (!allowed || !validCapture(item)) return@submit
                val result = bridge.call("session.media.consume", parameters.put("grantRef", ref)) as JSONObject
                granted = result.optBoolean("allowed") && validCapture(item)
            } finally {
                finish(item, granted)
            }
        }
    }

    private fun finish(item: Capture, allowed: Boolean) {
        if (capture !== item) return
        capture = null
        item.expiry?.cancel()
        item.dialog?.setOnDismissListener(null)
        item.dialog?.dismiss()
        if (allowed && valid(item.target)) item.callback.grant(item.video, item.audio)
        else item.callback.reject()
    }

    fun invalidate(page: EngineSession) {
        capture?.takeIf { it.target.page === page }?.let { finish(it, false) }
    }

    fun close() {
        capture?.let { finish(it, false) }
        upload?.let { if (!it.prompt.isComplete) it.reply.complete(it.prompt.dismiss()) }
        upload = null
        saving?.body?.close()
        saving = null
        pendingPermission?.callback?.reject()
        pendingPermission = null
    }
}
