package org.gargantua.browser

import android.app.AlertDialog
import android.graphics.Color
import android.view.ViewGroup
import android.view.WindowManager
import android.widget.FrameLayout
import androidx.camera.core.CameraSelector
import androidx.camera.core.CameraState
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.Preview
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.view.PreviewView
import androidx.core.content.ContextCompat
import com.google.zxing.BinaryBitmap
import com.google.zxing.PlanarYUVLuminanceSource
import com.google.zxing.ReaderException
import com.google.zxing.common.HybridBinarizer
import com.google.zxing.multi.qrcode.QRCodeMultiReader
import java.util.concurrent.Executors

/** Scan locally in the settings dialog. Camera frames never enter Gecko or an external intent. */
internal class SyncKeyCamera(private val owner: BrowserActivity) {
    private val main = ContextCompat.getMainExecutor(owner)
    private val worker = Executors.newSingleThreadExecutor()
    private val preview = Preview.Builder().build()
    private val analysis = ImageAnalysis.Builder()
        .setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST).build()
    private var provider: ProcessCameraProvider? = null

    fun show(result: (String?) -> Unit): AlertDialog {
        val camera = PreviewView(owner).apply {
            implementationMode = PreviewView.ImplementationMode.COMPATIBLE
            scaleType = PreviewView.ScaleType.FIT_CENTER
            setBackgroundColor(Color.BLACK)
        }
        val metrics = owner.resources.displayMetrics
        val height = minOf(metrics.heightPixels / 2, (420 * metrics.density).toInt())
        val panel = FrameLayout(owner).apply { addView(camera, ViewGroup.LayoutParams.MATCH_PARENT, height) }
        val dialog = AlertDialog.Builder(owner)
            .setTitle("QRコードを読み取る")
            .setMessage("PC の Gargantua で「クラウド同期」→「QRコードを表示」を選び、コード全体を映してください。")
            .setView(panel).setNegativeButton("キャンセル", null).create()
        dialog.window?.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        var stopObserving: (() -> Unit)? = null
        dialog.setOnDismissListener {
            stopObserving?.invoke()
            analysis.clearAnalyzer()
            provider?.unbind(preview, analysis)
            worker.shutdown()
        }
        dialog.show()
        fun finish(value: String?) {
            if (!dialog.isShowing) return
            dialog.dismiss()
            result(value)
        }
        val pending = ProcessCameraProvider.getInstance(owner)
        pending.addListener({
            if (!dialog.isShowing) return@addListener
            try {
                val cameras = pending.get()
                provider = cameras
                val lens = if (cameras.hasCamera(CameraSelector.DEFAULT_BACK_CAMERA)) CameraSelector.DEFAULT_BACK_CAMERA
                    else CameraSelector.DEFAULT_FRONT_CAMERA
                preview.setSurfaceProvider(camera.surfaceProvider)
                analysis.setAnalyzer(worker) { frame ->
                    try {
                        val plane = frame.planes.first()
                        val buffer = plane.buffer
                        val bytes = ByteArray(buffer.remaining())
                        buffer.get(bytes)
                        val text = decode(bytes, frame.width, frame.height, plane.rowStride)
                        if (text != null) main.execute { finish(text) }
                    } catch (_: RuntimeException) {
                        main.execute { finish(null) }
                    } finally { frame.close() }
                }
                val info = cameras.bindToLifecycle(owner, lens, preview, analysis).cameraInfo
                val state = info.cameraState
                val errors = androidx.lifecycle.Observer<CameraState> { if (it.error != null) finish(null) }
                stopObserving = { state.removeObserver(errors) }
                state.observe(owner, errors)
            } catch (_: Exception) { finish(null) }
        }, main)
        return dialog
    }

    companion object {
        /** Read just the Y plane. Row padding is common and may be absent on the final row. */
        internal fun decode(bytes: ByteArray, width: Int, height: Int, stride: Int): String? {
            if (width <= 0 || height <= 0 || stride < width || (height - 1L) * stride + width > bytes.size) return null
            val source = PlanarYUVLuminanceSource(bytes, stride, height, 0, 0, width, height, false)
            return try {
                val codes = QRCodeMultiReader().decodeMultiple(BinaryBitmap(HybridBinarizer(source)))
                // No code means keep looking. Multiple codes require another scan.
                if (codes.isEmpty()) null else codes.singleOrNull()?.text.orEmpty()
            } catch (_: ReaderException) { null }
        }
    }
}
