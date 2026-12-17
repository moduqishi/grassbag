package dev.grassbag.grassbag

import android.Manifest
import android.app.Activity
import android.app.Dialog
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Color
import android.graphics.ImageFormat
import android.graphics.Matrix
import android.os.Handler
import android.os.Looper
import android.util.Size
import android.view.Gravity
import android.view.ViewGroup.LayoutParams.MATCH_PARENT
import android.view.WindowManager
import android.widget.Button
import android.widget.FrameLayout
import androidx.camera.core.CameraSelector
import androidx.camera.core.ImageCapture
import androidx.camera.core.ImageCaptureException
import androidx.camera.core.ImageProxy
import androidx.camera.core.Preview
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.view.PreviewView
import androidx.lifecycle.LifecycleOwner
import java.io.ByteArrayOutputStream
import java.util.concurrent.Executor

/** A single user-initiated capture. No activity result, output URI or file. */
internal class TemporaryCamera(private val activity: Activity, private val background: Executor) {
    private class Shot(val ticket: String, val reply: (Any?) -> Unit) {
        var dialog: Dialog? = null
        var preview: Preview? = null
        var capture: ImageCapture? = null
        var provider: ProcessCameraProvider? = null
        var taking = false
        var timeout: Runnable? = null
    }

    private val handler = Handler(Looper.getMainLooper())
    private val main = Executor { runnable -> activity.runOnUiThread(runnable) }
    private var active: Shot? = null
    private var permissionFor: String? = null

    fun open(ticket: String?, reply: (Any?) -> Unit) {
        if (ticket == null || !ticket.matches(Regex("[a-zA-Z0-9_-]{24}")) ||
            active != null || permissionFor != null || activity.isDestroyed || activity.isFinishing
        ) {
            reply(mapOf("error" to "camera_unavailable"))
            return
        }
        val shot = Shot(ticket, reply)
        active = shot
        runCatching {
            if (!activity.packageManager.hasSystemFeature(PackageManager.FEATURE_CAMERA_ANY)) {
                finish(shot, failure("no_camera"))
            } else if (activity.checkSelfPermission(Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED) {
                permissionFor = shot.ticket
                activity.requestPermissions(arrayOf(Manifest.permission.CAMERA), REQUEST)
            } else show(shot)
        }.onFailure {
            permissionFor = null
            finish(shot, failure())
        }
    }

    fun permission(request: Int, permissions: Array<out String>, results: IntArray): Boolean {
        if (request != REQUEST) return false
        val ticket = permissionFor ?: return true
        permissionFor = null
        val shot = active?.takeIf { it.ticket == ticket } ?: return true
        if (permissions.singleOrNull() != Manifest.permission.CAMERA ||
            results.singleOrNull() != PackageManager.PERMISSION_GRANTED
        ) {
            finish(shot, failure("permission_denied"))
        } else {
            runCatching { show(shot) }.onFailure { finish(shot, failure()) }
        }
        return true
    }

    fun cancel(ticket: String?) {
        val shot = active ?: return
        if (ticket == shot.ticket) finish(shot, null)
    }

    fun stop() {
        active?.let { finish(it, null) }
    }

    private fun failure(reason: String = "camera_unavailable") = mapOf("error" to reason)

    private fun finish(shot: Shot, value: Any?) {
        if (active !== shot) return
        active = null
        shot.timeout?.let(handler::removeCallbacks)
        runCatching {
            val owned = listOfNotNull(shot.preview, shot.capture)
            if (owned.isNotEmpty()) shot.provider?.unbind(*owned.toTypedArray())
        }
        runCatching { shot.dialog?.dismiss() }
        shot.dialog = null
        shot.provider = null
        shot.preview = null
        shot.capture = null
        shot.reply(value)
    }

    private fun show(shot: Shot) {
        val owner = activity as? LifecycleOwner ?: return finish(shot, failure())
        if (active !== shot || activity.isDestroyed || activity.isFinishing) return finish(shot, null)
        val dialog = Dialog(activity, android.R.style.Theme_Material_NoActionBar)
        shot.dialog = dialog
        dialog.window?.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        val root = FrameLayout(activity).apply { setBackgroundColor(Color.BLACK) }
        val scale = activity.resources.displayMetrics.density
        val preview = PreviewView(activity).apply {
            scaleType = PreviewView.ScaleType.FIT_CENTER
        }
        root.addView(preview, FrameLayout.LayoutParams(MATCH_PARENT, MATCH_PARENT).apply {
            bottomMargin = (108 * scale).toInt()
        })
        val close = Button(activity).apply {
            text = "取消"
            setOnClickListener { finish(shot, null) }
        }
        root.addView(close, FrameLayout.LayoutParams(-2, -2, Gravity.BOTTOM or Gravity.START).apply {
            marginStart = (18 * scale).toInt()
            bottomMargin = (30 * scale).toInt()
        })
        val shutter = Button(activity).apply {
            text = "拍照"
            isEnabled = false
            setOnClickListener {
                isEnabled = false
                capture(shot)
            }
        }
        root.addView(shutter, FrameLayout.LayoutParams(-2, -2, Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL).apply {
            bottomMargin = (30 * scale).toInt()
        })
        dialog.setContentView(root)
        dialog.setOnDismissListener { finish(shot, null) }
        dialog.show()
        shot.timeout = Runnable { finish(shot, failure()) }.also { handler.postDelayed(it, 15_000L) }
        val future = ProcessCameraProvider.getInstance(activity)
        future.addListener({
            if (active !== shot || !dialog.isShowing) return@addListener
            runCatching {
                val provider = future.get()
                val back = CameraSelector.DEFAULT_BACK_CAMERA
                val selector = if (provider.hasCamera(back)) back else CameraSelector.DEFAULT_FRONT_CAMERA
                if (!provider.hasCamera(selector)) {
                    finish(shot, failure("no_camera"))
                    return@addListener
                }
                val live = Preview.Builder().build()
                live.setSurfaceProvider(preview.surfaceProvider)
                @Suppress("DEPRECATION")
                val still = ImageCapture.Builder()
                    .setTargetResolution(Size(1920,1080))
                    .setCaptureMode(ImageCapture.CAPTURE_MODE_MINIMIZE_LATENCY)
                    .build()
                shot.provider = provider
                shot.preview = live
                shot.capture = still
                provider.bindToLifecycle(owner, selector, live, still)
                shot.timeout?.let(handler::removeCallbacks)
                shot.timeout = null
                shutter.isEnabled = true
            }.onFailure { finish(shot, failure()) }
        }, main)
    }

    private fun capture(shot: Shot) {
        if (active !== shot || shot.taking) return
        val still = shot.capture ?: return finish(shot, failure())
        shot.taking = true
        shot.timeout = Runnable { finish(shot, failure()) }.also { handler.postDelayed(it, 10_000L) }
        runCatching {
            still.targetRotation = shot.dialog?.window?.decorView?.display?.rotation ?: 0
            still.takePicture(main, object : ImageCapture.OnImageCapturedCallback() {
                override fun onError(exception: ImageCaptureException) {
                    finish(shot, failure())
                }

                override fun onCaptureSuccess(image: ImageProxy) {
                    if (active !== shot) {
                        runCatching { image.close() }
                        return
                    }
                    try {
                        background.execute {
                            val bytes = runCatching {
                                try { TemporaryPhotoPixels.encode(image) } finally { image.close() }
                            }.getOrNull()
                            // Cancellation, detach and timeout are all terminal. Never send
                            // a late frame to a newer request, even in the same Activity.
                            main.execute publish@{
                                if (active !== shot) return@publish
                                if (bytes == null) finish(shot, failure())
                                else finish(shot, mapOf("ticket" to shot.ticket, "bytes" to bytes))
                            }
                        }
                    } catch (_: Throwable) {
                        runCatching { image.close() }
                        finish(shot, failure())
                    }
                }
            })
        }.onFailure { finish(shot, failure()) }
    }

    companion object {
        private const val REQUEST = 4197
    }
}

internal object TemporaryPhotoPixels {
    fun encode(image: ImageProxy): ByteArray? {
        if (image.format != ImageFormat.JPEG) return null
        val raw = image.planes.singleOrNull()?.buffer?.duplicate() ?: return null
        raw.rewind()
        if (raw.remaining() !in 1..16 * 1024 * 1024) return null
        val bytes = ByteArray(raw.remaining())
        raw.get(bytes)
        val rotation = image.imageInfo.rotationDegrees
        if (rotation !in listOf(0, 90, 180, 270)) return null
        val info = BitmapFactory.Options().also { it.inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(bytes, 0, bytes.size, info)
        val edge = maxOf(info.outWidth, info.outHeight)
        if (edge !in 1..16384) return null
        val options = BitmapFactory.Options().apply { inSampleSize = 1 }
        while (edge > 2048 * options.inSampleSize) options.inSampleSize *= 2
        val pixels = BitmapFactory.decodeByteArray(bytes, 0, bytes.size, options) ?: return null
        try {
            // Physically rotate before stripping EXIF. An unrotated JPEG + EXIF flag
            // would display sideways once the private metadata filter runs.
            val upright = if (rotation == 0) pixels else Bitmap.createBitmap(
                pixels, 0, 0, pixels.width, pixels.height,
                Matrix().apply { setRotate(rotation.toFloat()) }, true
            )
            try {
                val out = ByteArrayOutputStream()
                if (!upright.compress(Bitmap.CompressFormat.JPEG, 87, out) ||
                    out.size() !in 1..4 * 1024 * 1024) return null
                return out.toByteArray()
            } finally {
                if (upright !== pixels) upright.recycle()
            }
        } finally {
            pixels.recycle()
            bytes.fill(0)
        }
    }
}
