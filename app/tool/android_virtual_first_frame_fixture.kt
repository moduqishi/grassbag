package dev.grassbag.grassbag

import android.app.Activity
import android.app.Presentation
import android.content.Context
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.SurfaceTexture
import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import android.provider.Settings
import android.view.Display
import android.os.Bundle
import android.os.SystemClock
import android.util.Base64
import android.util.Log
import android.view.Gravity
import android.view.Surface
import android.view.TextureView
import android.view.View
import android.view.WindowManager
import android.widget.FrameLayout
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference

private const val CHECK = "GBFirstFrameProduct"
private val colors = intArrayOf(0xffcc2858.toInt(), 0xff24a477.toInt(), 0xffe69145.toInt(), 0xff285ad5.toInt())
private const val WIDTH = 480
private const val HEIGHT = 800

/** Isolated build-only QA, never distributed or registered in production. */
class FirstFrameProductFixtureActivity : Activity() {
    private lateinit var frame: FrameLayout
    private var presentation: Presentation? = null
    private var pendingView: Output? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(WindowManager.LayoutParams.FLAG_HARDWARE_ACCELERATED)
        frame = FrameLayout(this)
        setContentView(frame)
        if (savedInstanceState == null) Thread(::exercise).start()
    }

    private inner class Target(context: Context) : View(context) {
        private val brush = Paint()
        val draws = AtomicInteger()
        var dark = false
        override fun onDraw(c: Canvas) {
            draws.incrementAndGet()
            val left = width / 2f
            val top = height / 2f
            val pattern = if (dark) IntArray(4) { Color.BLACK } else colors
            brush.color=pattern[0]; c.drawRect(0f,0f,left,top,brush)
            brush.color=pattern[1]; c.drawRect(left,0f,width.toFloat(),top,brush)
            brush.color=pattern[2]; c.drawRect(0f,top,left,height.toFloat(),brush)
            brush.color=pattern[3]; c.drawRect(left,top,width.toFloat(),height.toFloat(),brush)
        }
    }

    private inner class Output(private val id: Int, private val old: VirtualDisplayController.FrameTicket) {
        lateinit var view: TextureView
        var surface: Surface? = null
        val created = AtomicLong()
        val revealed = AtomicLong()
        var positiveProof = AtomicLong()
        var sawTimestamp = AtomicLong()

        fun attach() {
            ui {
                view = TextureView(this@FirstFrameProductFixtureActivity)
                view.surfaceTextureListener = object : TextureView.SurfaceTextureListener {
                    override fun onSurfaceTextureAvailable(st: SurfaceTexture, w: Int, h: Int) {
                        st.setDefaultBufferSize(WIDTH, HEIGHT)
                        val owned = Surface(st)
                        surface = owned
                        created.set(SystemClock.elapsedRealtimeNanos())
                        check(VirtualDisplayController.attachPreviewSurface(
                            owned, id, onFrameProven = {
                                positiveProof.set(SystemClock.elapsedRealtimeNanos())
                                if (surface === owned && VirtualDisplayController.notePreviewFrame(id, owned, 0)) {
                                    revealed.compareAndSet(0,SystemClock.elapsedRealtimeNanos())
                                }
                            }) { w2, h2 -> view.getBitmap(w2, h2) })
                        check(!VirtualDisplayController.isInputFrameCurrent(old))
                    }
                    override fun onSurfaceTextureUpdated(st: SurfaceTexture) {
                        sawTimestamp.set(st.timestamp)
                        surface?.let {
                            if (VirtualDisplayController.notePreviewFrame(id, it, st.timestamp)) {
                                revealed.compareAndSet(0,SystemClock.elapsedRealtimeNanos())
                            }
                        }
                    }
                    override fun onSurfaceTextureSizeChanged(st: SurfaceTexture, w: Int, h: Int) = Unit
                    override fun onSurfaceTextureDestroyed(st: SurfaceTexture): Boolean {
                        release()
                        return true
                    }
                }
                frame.addView(view, FrameLayout.LayoutParams(WIDTH, HEIGHT).apply { gravity = Gravity.CENTER })
            }
        }

        private fun release() {
            val old = surface ?: return
            surface = null
            VirtualDisplayController.detachPreviewSurface(old)
            old.release()
        }

        fun close() {
            ui {
                if (::view.isInitialized && view.parent === frame) frame.removeView(view)
                release()
            }
        }
    }

    private fun choose(id: Int): Target {
        return ui {
            val manager = getSystemService(DisplayManager::class.java)
            val display = checkNotNull(manager.getDisplay(id))
            val window = Presentation(this, display)
            val target = Target(window.context)
            window.setContentView(target)
            window.window?.setDecorFitsSystemWindows(false)
            window.window?.addFlags(WindowManager.LayoutParams.FLAG_FULLSCREEN)
            window.show()
            window.window?.setLayout(WindowManager.LayoutParams.MATCH_PARENT, WindowManager.LayoutParams.MATCH_PARENT)
            presentation = window
            target
        }
    }

    private fun sample(id: Int): List<Int>? {
        val packet = VirtualDisplayController.captureScreenshotBase64(maxWidth=320, expectedDisplayId=id)
        if (!packet.optBoolean("ok")) return null
        check(packet.getInt("displayId") == id && packet.getString("display") == "virtual")
        val bytes = Base64.decode(packet.getString("base64"), Base64.NO_WRAP)
        val b = checkNotNull(BitmapFactory.decodeByteArray(bytes, 0, bytes.size))
        try {
            return listOf(1 to 1, 3 to 1, 1 to 3, 3 to 3).map { (x,y) ->
                b.getPixel(b.width * x / 4, b.height * y / 4)
            }
        } finally {
            b.recycle()
        }
    }

    private fun maxError(actual: List<Int>, expected: IntArray): Int =
        actual.zip(expected.asList()).maxOf { (a,b) -> maxOf(
            kotlin.math.abs(Color.red(a)-Color.red(b)),
            kotlin.math.abs(Color.green(a)-Color.green(b)),
            kotlin.math.abs(Color.blue(a)-Color.blue(b))) }

    private fun checkBlank(id: Int, case: String) {
        val packet = VirtualDisplayController.captureScreenshotBase64(maxWidth=320, expectedDisplayId=id)
        check(!packet.optBoolean("ok") && !packet.has("base64"))
        check(VirtualDisplayController.inputFrameTicket(id) == null)
        Log.i(CHECK, "gate case=$case result=" + packet.optString("reason"))
    }

    private fun exercise() {
        try {
            val initial = VirtualDisplayController.ensureStarted(applicationContext, false, WIDTH, HEIGHT,320)
            val id = initial.displayId
            check(initial.ok && id > 0)
            Thread.sleep(350)
            checkBlank(id, "empty-display")
            val target = choose(id)
            await("headless capture does not match synthetic card") {
                sample(id)?.let { maxError(it, colors) <= 7 } == true
            }
            check(target.display?.displayId == id)
            val sequence = arrayListOf<Long>()
            for (round in 1..3) {
                Thread.sleep(320)
                val before = checkNotNull(VirtualDisplayController.inputFrameTicket(id))
                val draws = target.draws.get()
                val output = Output(id, before)
                pendingView = output
                output.attach()
                await("no authoritative preview proof in production") { output.revealed.get() > 0 && output.positiveProof.get() > 0 }
                val expected=checkNotNull(VirtualDisplayController.inputFrameTicket(id))
                check(before.epoch == expected.epoch && before.previewEpoch != expected.previewEpoch)
                check(target.draws.get() == draws)
                check(VirtualDisplayController.activeDisplayId() == id)
                val lag = (output.revealed.get() - output.created.get()) / 1_000_000
                sequence.add(lag)
                val actual = checkNotNull(sample(id))
                check(maxError(actual, colors) <= 7)
                Log.i(CHECK, "render round=$round display=$id approvedBuffer=true jpegError=" + maxError(actual, colors) +
                    " lagMs=$lag extraTargetDraws=0 staleTicketRejected=" + !VirtualDisplayController.isInputFrameCurrent(before))
                if (round == 2) {
                    pauseAndResume(id, target, output, expected)
                    ui { output.surface?.release() }
                    checkBlank(id, "invalid-consumer")
                }
                if (round == 3) {
                    ui { target.dark = true; target.invalidate() }
                    await("real dark frame refused in production") {
                        sample(id)?.let { maxError(it, IntArray(4) { Color.BLACK }) <= 2 } == true
                    }
                    Log.i(CHECK, "render trueDarkCurrent=true")
                }
                output.close()
                pendingView = null
                check(!VirtualDisplayController.isInputFrameCurrent(expected))
                checkNotNull(VirtualDisplayController.inputFrameTicket(id))
            }
            ui { target.dark = false; target.invalidate() }
            await("after debug reset the sample is not ready") {
                sample(id)?.let { maxError(it, colors) <= 7 } == true
            }
            proveActualOverlay(id, target)
            VirtualDisplayController.stop(hideMonitor=false)
            checkBlank(id, "stopped-display")
            Log.i(CHECK,"done stableProduction=true staticRemounts=3 latency=$sequence")
        } catch (t: Throwable) {
            Log.e(CHECK, "fixtureFailure", t)
        } finally {
            pendingView?.close()
            ui { presentation?.dismiss() }
            VirtualDisplayController.stop(hideMonitor=false)
        }
    }

    private fun pauseAndResume(id: Int, target: Target, output: Output, old: VirtualDisplayController.FrameTicket) {
        // Access only the test build's own, privately allocated VirtualDisplay.
        // setSurface is Android's public API; no OS settings or other windows.
        val field = VirtualDisplayController::class.java.getDeclaredField("virtualDisplay")
        field.isAccessible = true
        val ourDisplay = field.get(VirtualDisplayController) as VirtualDisplay
        check(ourDisplay.display.displayId == id)
        val stable = checkNotNull(ourDisplay.surface)
        val beforeResumedProof = output.positiveProof.get()
        ourDisplay.surface = null
        await("public virtual display did not pause") { ourDisplay.display.state != Display.STATE_ON }
        checkBlank(id, "native-paused")
        ourDisplay.surface = stable
        await("public virtual display did not resume") { ourDisplay.display.state == Display.STATE_ON }
        ui { target.dark = true; target.invalidate() }
        await("resumed preview wasn't re-proven from live input") {
            output.positiveProof.get() > beforeResumedProof &&
                sample(id)?.let { maxError(it, IntArray(4) { Color.BLACK }) <= 2 } == true
        }
        val live = checkNotNull(VirtualDisplayController.inputFrameTicket(id))
        check(live.epoch != old.epoch && !VirtualDisplayController.isInputFrameCurrent(old))
        Log.i(CHECK, "gate nativePauseInvalid=true newScopeAfterResume=true sameDisplay=true oldTicketRejected=true")
        ui { target.dark = false; target.invalidate() }
        await("real static target didn't return after pause proof") {
            sample(id)?.let { maxError(it, colors) <= 7 } == true
        }
    }

    private fun proveActualOverlay(id: Int, target: Target) {
        check(Settings.canDrawOverlays(this)) { "emulator fixture did not grant the existing display-over permission" }
        val overlay = VirtualDisplayMonitorOverlay.getInstance(applicationContext)
        val standby = VirtualDisplayMonitorOverlay::class.java.getDeclaredField("standbyOverlay")
        standby.isAccessible = true
        try {
            repeat(2) { cycle ->
                val before = checkNotNull(VirtualDisplayController.inputFrameTicket(id))
                Thread.sleep(320L)
                val draws = target.draws.get()
                overlay.show(WIDTH, HEIGHT, appLabel="Synthetic fixture", displayId=id)
                await("native GrassBag popup did not reveal its actual verified frame") {
                    overlay.isVisible() && ui { (standby.get(overlay) as? View)?.visibility == View.GONE }
                }
                check(target.draws.get() == draws)
                check(!VirtualDisplayController.isInputFrameCurrent(before))
                checkNotNull(VirtualDisplayController.inputFrameTicket(id))
                Log.i(CHECK, "actualOverlay cycle=${cycle+1} visible=true standbyGone=true staticDrawsAdded=0")
                overlay.dismiss(immediate=true, displayId=id)
                await("native overlay didn't shut down") { !overlay.isVisible() }
            }
        } finally {
            overlay.dismiss(immediate=true, displayId=id)
        }
    }

    private fun waitForStatus(): Boolean = !isFinishing && !isDestroyed
    private fun await(message: String, condition: () -> Boolean) {
        val limit=SystemClock.elapsedRealtime()+6000
        while (waitForStatus() && SystemClock.elapsedRealtime()<limit) {
            if (condition()) return
            Thread.sleep(40)
        }
        check(condition()) { message }
    }

    private fun <T> ui(operation: () -> T): T {
        val reply=AtomicReference<Result<T>>()
        val ready=CountDownLatch(1)
        runOnUiThread { reply.set(runCatching(operation)); ready.countDown() }
        check(ready.await(2500L, TimeUnit.MILLISECONDS))
        return checkNotNull(reply.get()).getOrThrow()
    }
}
