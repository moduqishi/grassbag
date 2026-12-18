package dev.grassbag.grassbag

import android.graphics.Bitmap
import android.graphics.SurfaceTexture
import android.opengl.EGL14
import android.opengl.EGLConfig
import android.opengl.EGLContext
import android.opengl.EGLDisplay
import android.opengl.EGLSurface
import android.opengl.GLES11Ext
import android.opengl.GLES20
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import android.view.PixelCopy
import android.view.Surface
import androidx.core.graphics.createBitmap
import java.io.Closeable
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.FloatBuffer
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference

/**
 * A VirtualDisplay has one producer Surface for its lifetime. An optional
 * TextureView is just a GPU output. Connecting a new output can draw the
 * current producer buffer once without forcing the virtual app to repaint.
 * No idle timer and no CPU readback unless a screenshot is requested, apart
 * from tiny first-buffer evidence on a new output / producer epoch.
 */
internal class VirtualDisplayFrameRelay private constructor(
    private val width: Int,
    private val height: Int,
    private val onSourceFrame: (VirtualDisplayFrameRelay, Long) -> Long?,
) : Closeable {
    internal class Preview(val surface: Surface, val onProof: () -> Unit) {
        val confirmedEpoch = AtomicLong(NO_EPOCH)
        // These fields only live on the GL handler.
        var copyingEpoch = NO_EPOCH
        var copiesThisEpoch = 0
        var copiedForEpoch = NO_EPOCH
    }

    private data class ProducerFrame(val epoch: Long, val timestamp: Long)

    private val worker = HandlerThread("gb-vdisp-gl").apply { start() }
    val handler = Handler(worker.looper)
    private val closed = AtomicBoolean(false)
    private val healthy = AtomicBoolean(true)
    private val wantedEpoch = AtomicLong(NO_EPOCH)
    private val selected = AtomicReference<Preview?>()

    // GL objects, source frames and presentation run only on this thread.
    private var egl = EGL14.EGL_NO_DISPLAY
    private var eglInitialized = false
    private var context = EGL14.EGL_NO_CONTEXT
    private lateinit var config: EGLConfig
    private var idle = EGL14.EGL_NO_SURFACE
    private var output = EGL14.EGL_NO_SURFACE
    private var screenshot = EGL14.EGL_NO_SURFACE
    private var screenshotSize = 0 to 0
    private var bound: Preview? = null
    private lateinit var source: SurfaceTexture
    lateinit var producer: Surface
        private set
    private var program = 0
    private var textureName = 0
    private var positionAttribute = 0
    private var uvAttribute = 0
    private var transformUniform = 0
    private var frameUniform = 0
    private val matrix = FloatArray(16)
    private val clip: FloatBuffer = floats(-1f, -1f, 1f, -1f, -1f, 1f, 1f, 1f)
    private val coords: FloatBuffer = floats(0f, 0f, 1f, 0f, 0f, 1f, 1f, 1f)
    private var enabledEpoch = NO_EPOCH
    private var lastTimestamp = 0L
    private var frame: ProducerFrame? = null

    fun setProducerEpoch(generation: Long?) {
        val next = generation ?: NO_EPOCH
        if (wantedEpoch.getAndSet(next) == next) return
        selected.get()?.confirmedEpoch?.set(NO_EPOCH)
        if (Looper.myLooper() == handler.looper) applyProducerEpoch(next)
        else handler.post { applyProducerEpoch(next) }
    }

    private fun applyProducerEpoch(next: Long) {
        if (closed.get() || wantedEpoch.get() != next || enabledEpoch == next) return
        // The retained texture is never evidence across pause / resume.
        frame = null
        enabledEpoch = next
    }

    fun attach(preview: Preview) {
        if (closed.get()) return
        selected.getAndSet(preview)?.confirmedEpoch?.set(NO_EPOCH)
        handler.post {
            if (!isSelected(preview)) return@post
            releaseOutput()
            // Unlike a window screenshot, copy only from this exact preview
            // Surface. A fresh unsubmitted Surface must not contain a frame.
            verifyBuffer(preview, null) { status ->
                if (status != PixelCopy.ERROR_SOURCE_NO_DATA || !isSelected(preview)) return@verifyBuffer
                runCatching {
                    output = EGL14.eglCreateWindowSurface(egl, config, preview.surface, NONE, 0)
                    check(output != EGL14.EGL_NO_SURFACE)
                    bound = preview
                    drawPreview()
                }.onFailure { releaseOutput() }
            }
        }
    }

    fun detach(preview: Preview) {
        selected.compareAndSet(preview, null)
        preview.confirmedEpoch.set(NO_EPOCH)
        handler.post { if (bound === preview) releaseOutput() }
    }

    fun hasPreviewProof(preview: Preview, generation: Long): Boolean =
        generation != NO_EPOCH && hasSource(generation) &&
            isSelected(preview) && preview.confirmedEpoch.get() == generation

    fun hasSource(generation: Long): Boolean =
        healthy.get() && !closed.get() && wantedEpoch.get() == generation && producer.isValid

    private fun isSelected(preview: Preview): Boolean =
        !closed.get() && selected.get() === preview && preview.surface.isValid

    private fun isCurrent(image: ProducerFrame): Boolean =
        !closed.get() && healthy.get() && wantedEpoch.get() == image.epoch && enabledEpoch == image.epoch

    private fun drawPreview() {
        val preview = bound ?: return
        val image = frame ?: return
        if (!isSelected(preview) || !isCurrent(image) || output == EGL14.EGL_NO_SURFACE) return
        check(current(output))
        try {
            draw(width, height)
            check(EGL14.eglSwapBuffers(egl, output))
        } finally {
            check(current(idle))
        }
        if (preview.copiedForEpoch != image.epoch) {
            preview.copiedForEpoch = image.epoch
            preview.copiesThisEpoch = 0
        }
        if (preview.confirmedEpoch.get() != image.epoch && preview.copyingEpoch != image.epoch &&
            preview.copiesThisEpoch < 3
        ) {
            // One probe normally suffices. Only another genuine source frame,
            // never a timer, may retry a transient copy; keep unavailable if
            // the target cannot prove that it got a current producer buffer.
            preview.copiesThisEpoch++
            preview.copyingEpoch = image.epoch
            verifyBuffer(preview, image) { status ->
                if (preview.copyingEpoch == image.epoch) preview.copyingEpoch = NO_EPOCH
                if (status == PixelCopy.SUCCESS && isSelected(preview) && isCurrent(image) &&
                    preview.confirmedEpoch.getAndSet(image.epoch) != image.epoch
                ) preview.onProof()
            }
        }
    }

    private fun verifyBuffer(preview: Preview, image: ProducerFrame?, result: (Int) -> Unit) {
        if (!isSelected(preview) || image?.let { !isCurrent(it) } == true) return
        val evidence = createBitmap(2, 2)
        try {
            PixelCopy.request(preview.surface, evidence, { status ->
                evidence.recycle()
                result(status)
            }, handler)
        } catch (_: RuntimeException) {
            evidence.recycle()
            result(PixelCopy.ERROR_SOURCE_INVALID)
        }
    }

    fun capture(generation: Long, w: Int, h: Int): Bitmap? {
        if (!hasSource(generation)) return null
        val result = AtomicReference<Bitmap?>()
        val finished = CountDownLatch(1)
        val cancelled = AtomicBoolean(false)
        if (!handler.post {
                val bitmap = if (cancelled.get()) null else runCatching { captureOnGl(generation, w, h) }.getOrNull()
                synchronized(result) {
                    if (cancelled.get()) bitmap?.recycle() else result.set(bitmap)
                }
                finished.countDown()
            }
        ) return null
        val completed = try {
            finished.await(375, TimeUnit.MILLISECONDS)
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
            false
        }
        return synchronized(result) {
            cancelled.set(true)
            if (completed) result.getAndSet(null)
            else {
                result.getAndSet(null)?.recycle()
                null
            }
        }
    }

    private fun captureOnGl(generation: Long, w: Int, h: Int): Bitmap? {
        val image = frame?.takeIf { it.epoch == generation && isCurrent(it) } ?: return null
        if (screenshot == EGL14.EGL_NO_SURFACE || screenshotSize != (w to h)) {
            check(current(idle))
            if (screenshot != EGL14.EGL_NO_SURFACE) EGL14.eglDestroySurface(egl, screenshot)
            screenshot = pbuffer(w, h)
            screenshotSize = w to h
        }
        check(current(screenshot))
        val data = ByteBuffer.allocateDirect(w * h * 4)
        try {
            draw(w, h)
            GLES20.glReadPixels(0, 0, w, h, GLES20.GL_RGBA, GLES20.GL_UNSIGNED_BYTE, data)
            check(GLES20.glGetError() == GLES20.GL_NO_ERROR)
        } finally {
            check(current(idle))
        }
        if (!isCurrent(image)) return null
        // GL rows are bottom-up. Copy out an oriented, private RGB bitmap at
        // the requested dimensions without saving any image to disk.
        val pixels = IntArray(w * h)
        for (row in 0 until h) {
            var i = (h - 1 - row) * w * 4
            val base = row * w
            for (column in 0 until w) {
                val r = data.get(i++).toInt() and 255
                val g = data.get(i++).toInt() and 255
                val b = data.get(i++).toInt() and 255
                i++
                pixels[base + column] = (255 shl 24) or (r shl 16) or (g shl 8) or b
            }
        }
        return Bitmap.createBitmap(pixels, w, h, Bitmap.Config.ARGB_8888)
    }

    private fun initGl() {
        egl = EGL14.eglGetDisplay(EGL14.EGL_DEFAULT_DISPLAY)
        check(egl != EGL14.EGL_NO_DISPLAY)
        eglInitialized = EGL14.eglInitialize(egl, IntArray(1), 0, IntArray(1), 0)
        check(eglInitialized)
        val attributes = intArrayOf(
            EGL14.EGL_RED_SIZE, 8, EGL14.EGL_GREEN_SIZE, 8, EGL14.EGL_BLUE_SIZE, 8,
            EGL14.EGL_ALPHA_SIZE, 8, EGL14.EGL_SURFACE_TYPE, EGL14.EGL_WINDOW_BIT or EGL14.EGL_PBUFFER_BIT,
            EGL14.EGL_RENDERABLE_TYPE, EGL14.EGL_OPENGL_ES2_BIT, EGL14.EGL_NONE,
        )
        val choices = arrayOfNulls<EGLConfig>(1)
        val count = IntArray(1)
        check(EGL14.eglChooseConfig(egl, attributes, 0, choices, 0, 1, count, 0) && count[0] == 1)
        config = checkNotNull(choices[0])
        context = EGL14.eglCreateContext(egl, config, EGL14.EGL_NO_CONTEXT,
            intArrayOf(EGL14.EGL_CONTEXT_CLIENT_VERSION, 2, EGL14.EGL_NONE), 0)
        check(context != EGL14.EGL_NO_CONTEXT)
        idle = pbuffer(1, 1)
        check(current(idle))
        program = makeProgram()
        positionAttribute = GLES20.glGetAttribLocation(program, "position")
        uvAttribute = GLES20.glGetAttribLocation(program, "uv")
        transformUniform = GLES20.glGetUniformLocation(program, "transform")
        frameUniform = GLES20.glGetUniformLocation(program, "frame")
        val names = IntArray(1)
        GLES20.glGenTextures(1, names, 0)
        textureName = names[0]
        check(textureName != 0)
        GLES20.glBindTexture(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, textureName)
        GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_MIN_FILTER, GLES20.GL_LINEAR)
        GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_MAG_FILTER, GLES20.GL_LINEAR)
        GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_WRAP_S, GLES20.GL_CLAMP_TO_EDGE)
        GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_WRAP_T, GLES20.GL_CLAMP_TO_EDGE)
        source = SurfaceTexture(textureName)
        source.setDefaultBufferSize(width, height)
        producer = Surface(source)
        source.setOnFrameAvailableListener({ surfaceTexture ->
            if (closed.get()) return@setOnFrameAvailableListener
            runCatching {
                check(current(idle))
                surfaceTexture.updateTexImage()
                val timestamp = surfaceTexture.timestamp
                if (timestamp <= lastTimestamp) return@runCatching
                lastTimestamp = timestamp
                // The controller also checks the current native Display state
                // at image arrival. This lets a real resumed frame be the
                // first proof even if a DisplayManager callback is still queued.
                surfaceTexture.getTransformMatrix(matrix)
                acceptSourceFrame(timestamp)
            }.onFailure {
                healthy.set(false)
                selected.get()?.confirmedEpoch?.set(NO_EPOCH)
                releaseOutput()
            }
        }, handler)
    }

    private fun acceptSourceFrame(timestamp: Long) {
        val epoch = onSourceFrame(this, timestamp) ?: return
        if (epoch == NO_EPOCH || wantedEpoch.get() != epoch) return
        // This callback can be queued ahead of the worker's apply runnable.
        // Apply the already-published generation inline on GL before accepting
        // its first proven buffer. The later runnable must not clear it again.
        applyProducerEpoch(epoch)
        if (closed.get() || enabledEpoch != epoch || wantedEpoch.get() != epoch) return
        frame = ProducerFrame(epoch, timestamp)
        runCatching { drawPreview() }.onFailure { releaseOutput() }
    }

    private fun draw(w: Int, h: Int) {
        GLES20.glViewport(0, 0, w, h)
        GLES20.glUseProgram(program)
        GLES20.glEnableVertexAttribArray(positionAttribute)
        GLES20.glEnableVertexAttribArray(uvAttribute)
        clip.position(0)
        coords.position(0)
        GLES20.glVertexAttribPointer(positionAttribute, 2, GLES20.GL_FLOAT, false, 0, clip)
        GLES20.glVertexAttribPointer(uvAttribute, 2, GLES20.GL_FLOAT, false, 0, coords)
        GLES20.glUniformMatrix4fv(transformUniform, 1, false, matrix, 0)
        GLES20.glActiveTexture(GLES20.GL_TEXTURE0)
        GLES20.glBindTexture(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, textureName)
        GLES20.glUniform1i(frameUniform, 0)
        GLES20.glDrawArrays(GLES20.GL_TRIANGLE_STRIP, 0, 4)
        check(GLES20.glGetError() == GLES20.GL_NO_ERROR)
    }

    private fun pbuffer(w: Int, h: Int): EGLSurface = EGL14.eglCreatePbufferSurface(
        egl, config, intArrayOf(EGL14.EGL_WIDTH, w, EGL14.EGL_HEIGHT, h, EGL14.EGL_NONE), 0,
    ).also { check(it != EGL14.EGL_NO_SURFACE) }

    private fun current(s: EGLSurface) = EGL14.eglMakeCurrent(egl, s, s, context)

    private fun releaseOutput() {
        bound?.confirmedEpoch?.set(NO_EPOCH)
        if (output != EGL14.EGL_NO_SURFACE) {
            if (idle != EGL14.EGL_NO_SURFACE) current(idle)
            EGL14.eglDestroySurface(egl, output)
            output = EGL14.EGL_NO_SURFACE
        }
        bound = null
    }

    override fun close() {
        if (!closed.compareAndSet(false, true)) return
        wantedEpoch.set(NO_EPOCH)
        selected.getAndSet(null)?.confirmedEpoch?.set(NO_EPOCH)
        handler.post {
            releaseOutput()
            if (::producer.isInitialized) producer.release()
            if (::source.isInitialized) {
                source.setOnFrameAvailableListener(null)
                source.release()
            }
            // Balance only our successful initialization. This EGL display
            // may also be used by the app's normal Android/Flutter renderer.
            if (eglInitialized) {
                EGL14.eglMakeCurrent(egl, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_CONTEXT)
                if (screenshot != EGL14.EGL_NO_SURFACE) EGL14.eglDestroySurface(egl, screenshot)
                if (idle != EGL14.EGL_NO_SURFACE) EGL14.eglDestroySurface(egl, idle)
                if (context != EGL14.EGL_NO_CONTEXT) EGL14.eglDestroyContext(egl, context)
                EGL14.eglTerminate(egl)
            }
            EGL14.eglReleaseThread()
            worker.quitSafely()
        }
    }

    private fun makeProgram(): Int {
        fun shader(type: Int, code: String): Int {
            val s = GLES20.glCreateShader(type)
            GLES20.glShaderSource(s, code)
            GLES20.glCompileShader(s)
            val ok = IntArray(1)
            GLES20.glGetShaderiv(s, GLES20.GL_COMPILE_STATUS, ok, 0)
            check(ok[0] == GLES20.GL_TRUE)
            return s
        }
        val vertex = shader(GLES20.GL_VERTEX_SHADER, """
            attribute vec4 position;
            attribute vec2 uv;
            uniform mat4 transform;
            varying vec2 sampleAt;
            void main() { gl_Position = position; sampleAt = (transform * vec4(uv,0.,1.)).xy; }
        """.trimIndent())
        val fragment = shader(GLES20.GL_FRAGMENT_SHADER, """
            #extension GL_OES_EGL_image_external : require
            precision mediump float;
            uniform samplerExternalOES frame;
            varying vec2 sampleAt;
            void main() { gl_FragColor = texture2D(frame, sampleAt); }
        """.trimIndent())
        val p = GLES20.glCreateProgram()
        GLES20.glAttachShader(p, vertex)
        GLES20.glAttachShader(p, fragment)
        GLES20.glLinkProgram(p)
        GLES20.glDeleteShader(vertex)
        GLES20.glDeleteShader(fragment)
        val linked = IntArray(1)
        GLES20.glGetProgramiv(p, GLES20.GL_LINK_STATUS, linked, 0)
        check(linked[0] == GLES20.GL_TRUE)
        return p
    }

    companion object {
        private const val NO_EPOCH = -1L
        private val NONE = intArrayOf(EGL14.EGL_NONE)

        fun create(w: Int, h: Int, onSourceFrame: (VirtualDisplayFrameRelay, Long) -> Long?): VirtualDisplayFrameRelay? {
            val relay = VirtualDisplayFrameRelay(w, h, onSourceFrame)
            val latch = CountDownLatch(1)
            val ok = AtomicBoolean(false)
            relay.handler.post {
                try {
                    ok.set(runCatching { relay.initGl() }.isSuccess)
                } finally {
                    latch.countDown()
                }
            }
            val finished = try {
                latch.await(800, TimeUnit.MILLISECONDS)
            } catch (_: InterruptedException) {
                Thread.currentThread().interrupt()
                false
            }
            return if (finished && ok.get()) relay else null.also { relay.close() }
        }

        private fun floats(vararg v: Float): FloatBuffer =
            ByteBuffer.allocateDirect(v.size * 4).order(ByteOrder.nativeOrder()).asFloatBuffer()
                .apply { put(v); position(0) }
    }
}
