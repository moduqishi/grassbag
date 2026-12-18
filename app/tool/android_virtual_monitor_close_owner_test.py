#!/usr/bin/env python3
"""Emit a pure JVM regression using the actual close and TextureView methods.

Usage: script.py OVERLAY_KT CONTROLLER_KT [--baseline|--bad-rebind]
The JVM uses fake windows and an in-memory preview/worker, never Android.
"""
from pathlib import Path
import re
import sys

overlay, controller = [Path(p).read_text(encoding="utf-8") for p in sys.argv[1:3]]
baseline = "--baseline" in sys.argv[3:]
bad_rebind = "--bad-rebind" in sys.argv[3:]


def excerpt(src, first, last, offset=0):
    start = src.index(first, offset)
    return src[start:src.index(last, start)]


if not baseline:
    assert len(re.findall(r"displayLifecycle = lifecycle\n +publishedMonitorUiOwner = MonitorUiOwner\(dispId\)", controller)) == 2
    assert len(re.findall(r"publishedMonitorUiOwner = null\n +(?:currentDisplayId|observeDisplayStateLocked)", controller)) == 2
    assert overlay.count("val monitorOwner = VirtualDisplayController.monitorUiOwner(displayId) ?: return") == 2
    assert overlay.count("displayReleased = true") == 1

print(r"""
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference

private object Display { const val INVALID_DISPLAY = -1; const val DEFAULT_DISPLAY = 0 }
private enum class MonitorFramePhase { WAITING, MISSING, VERIFIED }
private class SurfaceTexture(val timestamp: Long = 1) {
    var releases = 0
    fun setDefaultBufferSize(w: Int, h: Int) = Unit
}
private class Surface(val texture: SurfaceTexture) {
    var releases = 0
    val isValid get() = releases == 0
    fun release() { releases++ }
}
private class TextureView {
    interface SurfaceTextureListener {
        fun onSurfaceTextureAvailable(st: SurfaceTexture, width: Int, height: Int)
        fun onSurfaceTextureSizeChanged(st: SurfaceTexture, width: Int, height: Int)
        fun onSurfaceTextureDestroyed(st: SurfaceTexture): Boolean
        fun onSurfaceTextureUpdated(st: SurfaceTexture)
    }
    lateinit var surfaceTextureListener: SurfaceTextureListener
    var surfaceTexture: SurfaceTexture? = null
        private set
    fun getBitmap(w: Int, h: Int) = Unit
    fun ready(st: SurfaceTexture) {
        surfaceTexture = st
        surfaceTextureListener.onSurfaceTextureAvailable(st, 720, 1560)
    }
    fun update(st: SurfaceTexture) = surfaceTextureListener.onSurfaceTextureUpdated(st)
    fun destroy(st: SurfaceTexture) {
        if (surfaceTexture === st) surfaceTexture = null
        check(surfaceTextureListener.onSurfaceTextureDestroyed(st))
        st.releases++
    }
}
private class Animator
private open class AnimatorListenerAdapter { open fun onAnimationEnd(animation: Animator) = Unit }
private class DecelerateInterpolator
private class Animation {
    private var listener: AnimatorListenerAdapter? = null
    fun cancel() = Unit
    fun alpha(v: Float) = this
    fun scaleX(v: Float) = this
    fun scaleY(v: Float) = this
    fun setDuration(v: Long) = this
    fun setInterpolator(v: DecelerateInterpolator) = this
    fun setListener(v: AnimatorListenerAdapter) = apply { listener = v }
    fun start() { listener?.onAnimationEnd(Animator()) }
}
private class WindowManager {
    class LayoutParams(var flags: Int = 0) {
        companion object { const val FLAG_NOT_TOUCHABLE = 1 }
    }
    fun updateViewLayout(v: Any, lp: LayoutParams) = Unit
    fun removeViewImmediate(v: Any) = Unit
    fun removeView(v: Any) = Unit
}
private object LiquidGlassOverlayKit {
    object EdgeSlotRegistry { var virtualMonitorDockSlot: Any? = null }
    class LiquidGlassSurfaceView { fun animate() = Animation() }
    class ConcentricDiscButton {
        private var click: (() -> Unit)? = null
        fun setOnClickListener(fn: () -> Unit) { click = fn }
        fun tap() = checkNotNull(click).invoke()
    }
    var haptics = 0
    fun performTickHaptic(btn: ConcentricDiscButton, heavy: Boolean) { haptics++ }
}
private object MainHudPauseGeneration {
    val shared = this
    fun setLatch(target: AtomicBoolean, pressed: Boolean) = target.set(pressed)
}
private val worker = ArrayDeque<() -> Unit>()
private val ui = ArrayDeque<() -> Unit>()
private object WorkerState { var running = false }
private class Thread(private val body: () -> Unit, val name: String) {
    var isDaemon = false
    fun start() { worker.addLast(body) }
}
private class Handler { fun post(fn: () -> Unit) { ui.addLast(fn) } }
private fun workOne() {
    WorkerState.running = true
    try { worker.removeFirst().invoke() } finally { WorkerState.running = false }
}
private fun drain() {
    while (worker.isNotEmpty()) workOne()
    while (ui.isNotEmpty()) ui.removeFirst().invoke()
}
private object VirtualDisplayController {
    private val lock = Any()
    private class DisplayLifecycle(val removed: Boolean = false)
    private var displayLifecycle: DisplayLifecycle? = null
    var currentDisplayId = Display.INVALID_DISPLAY
        private set
    var activePreviewSurface: Surface? = null
        private set
    val released = mutableListOf<Int>()
    val detached = mutableListOf<Surface>()
    var detachAttempts = 0
    var notifications = 0
    var legacyDismiss: ((Int) -> Unit)? = null
    private fun activeDisplayId() = currentDisplayId
    private fun notifyStateChanged() { notifications++ }
    fun attachPreviewSurface(
        surface: Surface, displayId: Int, onFrameProven: (() -> Unit)?, bitmapProvider: (Int, Int) -> Unit,
    ): Boolean = synchronized(lock) {
""")
print(excerpt(controller, "        if (displayId <= Display.DEFAULT_DISPLAY || activeDisplayId() != displayId || !surface.isValid)", "        val relay = frameRelay", controller.index("    fun attachPreviewSurface(")))
print(r"""
        activePreviewSurface = surface
        true
    }
    fun notePreviewFrame(id: Int, surface: Surface, time: Long): Boolean =
        id == currentDisplayId && surface === activePreviewSurface && surface.isValid && time > 0
    fun detachPreviewSurface(surface: Surface) {
        synchronized(lock) {
            detachAttempts++
""")
print(excerpt(controller, "            if (activePreviewSurface !== surface) return", "            val relay = frameRelay", controller.index("    fun detachPreviewSurface(")))
print(r"""
            detached += surface
            activePreviewSurface = null
        }
    }
    fun install(id: Int) = synchronized(lock) {
        activePreviewSurface = null
        currentDisplayId = id
        displayLifecycle = DisplayLifecycle()
        publishedMonitorUiOwner = MonitorUiOwner(id)
    }
    fun reset() {
        currentDisplayId = Display.INVALID_DISPLAY; displayLifecycle = null
        activePreviewSurface = null; publishedMonitorUiOwner = null; legacyDismiss = null
        released.clear(); detached.clear(); detachAttempts = 0; notifications = 0
    }
    private fun releaseDisplayLocked(releaseRemote: Boolean): Int {
        check(releaseRemote && WorkerState.running)
        val oldId = currentDisplayId
        if (oldId > Display.DEFAULT_DISPLAY) released += oldId
        currentDisplayId = Display.INVALID_DISPLAY; displayLifecycle = null
        activePreviewSurface = null; publishedMonitorUiOwner = null
        return oldId
    }
    fun stop(hideMonitor: Boolean) {
        val id = synchronized(lock) { releaseDisplayLocked(true) }
        if (hideMonitor && id > Display.DEFAULT_DISPLAY) ui.addLast { legacyDismiss?.invoke(id) }
        notifyStateChanged()
    }
    fun whileWorkerLockHeld(fn: () -> Unit): Boolean {
        val held = CountDownLatch(1)
        val release = CountDownLatch(1)
        val finished = CountDownLatch(1)
        val thrown = AtomicReference<Throwable>()
        val workerStandIn = java.lang.Thread {
            synchronized(lock) { held.countDown(); check(release.await(10, TimeUnit.SECONDS)) }
        }
        val simulatedMain = java.lang.Thread {
            try { fn() } catch (e: Throwable) { thrown.set(e) } finally { finished.countDown() }
        }
        workerStandIn.start()
        return try {
            check(held.await(4, TimeUnit.SECONDS)); simulatedMain.start()
            finished.await(2, TimeUnit.SECONDS)
        } finally {
            release.countDown(); simulatedMain.join(4000); workerStandIn.join(4000)
            check(!simulatedMain.isAlive && !workerStandIn.isAlive)
            thrown.get()?.let { throw it }
        }
    }
""")
if baseline:
    print(r"""
    class MonitorUiOwner(val displayId: Int)
    private var publishedMonitorUiOwner: MonitorUiOwner? = null
    fun monitorUiOwner(id: Int) = publishedMonitorUiOwner?.takeIf { it.displayId == id }
""")
else:
    print(excerpt(controller, "    internal class MonitorUiOwner", "    private var lifecycleManager"))
    print(excerpt(controller, "    internal fun stopFromMonitorUi(", "    fun stop(hideMonitor"))

print(r"""
}
private class Fixture {
    private val mainHandler = Handler()
    private var container: LiquidGlassOverlayKit.LiquidGlassSurfaceView? = null
    private var attachedWm: WindowManager? = null
    private var layoutParams: WindowManager.LayoutParams? = null
    private var headerCloseBtn: LiquidGlassOverlayKit.ConcentricDiscButton? = null
    private var boundDisplayId = Display.INVALID_DISPLAY
    private var boundMonitorOwner: VirtualDisplayController.MonitorUiOwner? = null
    var textureView: TextureView? = null
        private set
    private var ownedSurface: PreviewSurface? = null
    private var taskOwner: Any? = null
    private var completedFlag = false
    private val virtualW = 720
    private val virtualH = 1560
    var framePhase = MonitorFramePhase.WAITING
        private set
    private val interactiveMode = AtomicBoolean(false)
    private val stepCount = AtomicInteger(0)
    private fun markFrameVerified() { framePhase = MonitorFramePhase.VERIFIED }
    private fun refreshChromeState() = Unit
    private fun cancelTimers() = Unit
    private fun clearSubViewRefs() { headerCloseBtn = null }
    val visible get() = container != null
    val wrapper get() = checkNotNull(ownedSurface).surface
    init {
        VirtualDisplayController.legacyDismiss = { id ->
            if (id == boundDisplayId) animateAndDismissOnMain()
        }
    }
    fun show(id: Int, ready: Boolean = true): LiquidGlassOverlayKit.ConcentricDiscButton {
        checkNotNull(bindMonitorUiOwner(checkNotNull(VirtualDisplayController.monitorUiOwner(id))))
        headerCloseBtn?.let { return it }
        container = LiquidGlassOverlayKit.LiquidGlassSurfaceView()
        attachedWm = WindowManager()
        layoutParams = WindowManager.LayoutParams()
        val tv = mountTexture(id)
        if (ready) tv.ready(SurfaceTexture())
        return LiquidGlassOverlayKit.ConcentricDiscButton().apply {
""")
print(excerpt(overlay, "            setOnClickListener", "        }\n        headerCloseBtn", overlay.index('contentDescription = "关闭虚拟屏"')))
print(r"""
        }.also { headerCloseBtn = it }
    }
    private fun mountTexture(displayId: Int): TextureView {
        val tv = TextureView()
""")
print(excerpt(overlay, "        tv.surfaceTextureListener = object", "        frame.addView(tv)"))
print(r"""
        return tv
    }
""")
if baseline:
    print(r"""
    private fun bindMonitorUiOwner(owner: VirtualDisplayController.MonitorUiOwner): Boolean {
        val changed = boundDisplayId != owner.displayId
        if (changed && container != null) dismissImmediateOnMain()
        boundDisplayId = owner.displayId
        return changed
    }
""")
else:
    binding = excerpt(overlay, "    private fun bindMonitorUiOwner", "    fun dock(")
    if bad_rebind:
        assert binding.count("dismissImmediateOnMain()") == 1
        binding = binding.replace("dismissImmediateOnMain()", "dismissImmediateOnMain(displayReleased = true)")
    print(binding)
    print(excerpt(overlay, "    private fun closeFromMonitorUi", '    @SuppressLint("ClickableViewAccessibility")\n    private fun buildMiniPhoneViewport'))
print(excerpt(overlay, "    private class PreviewSurface", "    @Volatile"))
print(excerpt(overlay, "    private fun dismissImmediateOnMain", "    private fun clearSubViewRefs()"))
print(r"""
}

fun main() {
    val c = VirtualDisplayController
    val errors = mutableListOf<String>()
    var passed = 0
    fun test(name: String, run: () -> Unit) {
        worker.clear(); ui.clear(); c.reset(); LiquidGlassOverlayKit.haptics = 0
        try { run(); passed++ } catch (e: IllegalStateException) { errors += "$name: ${e.message}" }
    }
    fun fresh(): Pair<Fixture, LiquidGlassOverlayKit.ConcentricDiscButton> {
        c.install(7)
        return Fixture().let { it to it.show(7) }
    }
    test("normal close releases once and acknowledges after worker") {
        val (f, close) = fresh()
        val old = f.wrapper
        close.tap()
        check(f.visible && c.released.isEmpty())
        workOne()
        check(f.visible && c.released == listOf(7))
        drain()
        check(!f.visible && old.releases == 1 && c.detachAttempts == 0)
    }
    test("repeat close is idempotent") {
        val (f, close) = fresh()
        val old = f.wrapper
        close.tap(); close.tap(); drain()
        check(!f.visible && old.releases == 1 && c.released == listOf(7) && c.notifications == 1)
    }
    for (id in listOf(8, 7)) {
        test("queued close cannot stop different or reused display #$id") {
            val (f, old) = fresh()
            old.tap()
            c.install(id); f.show(id); drain()
            check(f.visible && c.currentDisplayId == id && c.released.isEmpty())
        }
    }
    test("retired header cannot close replacement") {
        val (f, old) = fresh()
        c.install(8)
        check(old !== f.show(8))
        val current = f.wrapper
        old.tap(); drain()
        check(f.visible && c.released.isEmpty() && c.activePreviewSurface === current && current.isValid)
        check(LiquidGlassOverlayKit.haptics == 0)
    }
    for (id in listOf(8, 7)) {
        test("late acknowledgement cannot dismiss different or reused display #$id") {
            val (f, old) = fresh()
            val oldSurface = f.wrapper
            old.tap(); workOne()
            c.install(id); val next = f.show(id)
            val current = f.wrapper
            val attempts = c.detachAttempts
            drain()
            check(old !== next && f.visible && c.currentDisplayId == id && c.released == listOf(7))
            check(oldSurface.releases == 1 && current.isValid && c.activePreviewSurface === current)
            check(c.detached.isEmpty() && c.detachAttempts == attempts)
        }
    }
    test("old still-mounted header cannot acquire new same-number owner") {
        val (f, old) = fresh()
        c.install(7); old.tap(); drain()
        check(f.visible && c.currentDisplayId == 7 && c.released.isEmpty())
    }
    test("click does not try the cleanup lock") {
        val (f, close) = fresh()
        check(c.whileWorkerLockHeld { close.tap() })
        check(f.visible)
        drain()
        check(!f.visible && c.released == listOf(7))
    }
    test("acknowledgement does not try the cleanup lock") {
        val (f, close) = fresh()
        val old = f.wrapper
        close.tap(); workOne()
        check(c.whileWorkerLockHeld { ui.removeFirst().invoke() })
        check(!f.visible && old.releases == 1 && c.detachAttempts == 0)
    }
    println("$passed/10 monitor close ownership cases (JVM fake windows)")
    val closePasses = passed
    test("old late texture is detached before replacement receives its first frame") {
        c.install(7)
        val f = Fixture()
        val oldHeader = f.show(7, ready = false)
        val a = checkNotNull(f.textureView)
        val ta = SurfaceTexture()
        c.install(7); a.ready(ta)
        val stale = f.wrapper
        check(c.activePreviewSurface === stale && stale.texture === ta && stale.isValid)
        check(f.show(7, ready = false) !== oldHeader)
        check(c.activePreviewSurface == null && c.detached == listOf(stale) && stale.releases == 1) {
            "released old wrapper still active before the new display's first frame"
        }
        val b = checkNotNull(f.textureView)
        val tb = SurfaceTexture()
        b.ready(tb); val current = f.wrapper; b.update(tb)
        check(c.activePreviewSurface === current && f.framePhase == MonitorFramePhase.VERIFIED)
        a.destroy(ta)
        check(c.activePreviewSurface === current && current.isValid && stale.releases == 1)
        b.destroy(tb)
        check(c.activePreviewSurface == null && c.currentDisplayId == 7 && c.released.isEmpty())
        check(c.detached == listOf(stale, current) && ta.releases == 1 && tb.releases == 1)
        check(current.releases == 1 && f.framePhase == MonitorFramePhase.WAITING)
    }
    println("${passed - closePasses}/1 same-ID late texture rebind case (JVM fake consumer)")
    check(errors.isEmpty()) { errors.joinToString("\n") }
}
""")
