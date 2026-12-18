#!/usr/bin/env python3
"""Emit a JVM regression using the monitor's real TextureView listener and fake surfaces.

Pass VirtualDisplayMonitorOverlay.kt. The generated fixture uses no Android
runtime, real display, input transport, permissions, or device.
"""
from pathlib import Path
import sys

source = Path(sys.argv[1]).read_text(encoding="utf-8")


def take(start, end):
    begin = source.index(start)
    return source[begin:source.index(end, begin)]


print(r"""
private object Display { const val DEFAULT_DISPLAY = 0; const val INVALID_DISPLAY = -1 }
private enum class MonitorFramePhase { WAITING, MISSING, VERIFIED }

private class SurfaceTexture(var timestamp: Long = 1) {
    var frameworkReleases = 0
    fun setDefaultBufferSize(width: Int, height: Int) = Unit
}
private class Surface(val texture: SurfaceTexture) {
    var wrapperReleases = 0
    init { VirtualDisplayController.wrappers += this }
    fun release() { wrapperReleases++ }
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
    fun getBitmap(width: Int, height: Int) = Unit
    fun ready(texture: SurfaceTexture) {
        surfaceTexture = texture
        surfaceTextureListener.onSurfaceTextureAvailable(texture, 720, 1560)
    }
    fun update(texture: SurfaceTexture) = surfaceTextureListener.onSurfaceTextureUpdated(texture)
    fun destroy(texture: SurfaceTexture) {
        if (surfaceTexture === texture) surfaceTexture = null
        check(surfaceTextureListener.onSurfaceTextureDestroyed(texture))
        texture.frameworkReleases++
    }
}

private object VirtualDisplayController {
    val wrappers = mutableListOf<Surface>()
    val detachCalls = mutableListOf<Surface>()
    val attachedProof = mutableMapOf<Surface, (() -> Unit)?>()
    var active: Surface? = null
    var allowAttach = true
    var notes = 0

    fun reset() {
        wrappers.clear()
        detachCalls.clear()
        attachedProof.clear()
        active = null
        allowAttach = true
        notes = 0
    }
    fun attachPreviewSurface(
        surface: Surface, displayId: Int, onFrameProven: (() -> Unit)?, bitmapProvider: (Int, Int) -> Unit
    ): Boolean {
        check(displayId == 7)
        if (!allowAttach) return false
        active = surface
        attachedProof[surface] = onFrameProven
        return true
    }
    fun notePreviewFrame(id: Int, surface: Surface, timestamp: Long): Boolean {
        notes++
        return id == 7 && active === surface && timestamp > 0
    }
    fun detachPreviewSurface(surface: Surface) {
        detachCalls += surface
        if (active === surface) active = null
    }
}
private class Fixture {
    private var textureView: TextureView? = null
    private var ownedSurface: PreviewSurface? = null
    private var virtualW = 720
    private var virtualH = 1560
    private var boundDisplayId = Display.INVALID_DISPLAY
    var framePhase = MonitorFramePhase.WAITING
        private set
    private fun refreshChromeState() = Unit
    private fun markFrameVerified() { framePhase = MonitorFramePhase.VERIFIED }

    fun retireView() {
        boundDisplayId = Display.INVALID_DISPLAY
        framePhase = MonitorFramePhase.WAITING
        detachPreviewSurfaceLocked()
    }

    fun mount(displayId: Int = 7): TextureView {
        val tv = TextureView()
        boundDisplayId = displayId
""")
print(take("        tv.surfaceTextureListener = object", "        frame.addView(tv)"))
print(r"""
        return tv
    }
""")
print(take("    private class PreviewSurface", "    @Volatile"))
print(take("    private fun detachPreviewSurfaceLocked()", "    private fun clearSubViewRefs()"))
print(r"""
}
fun main() {
    val controller = VirtualDisplayController
    val failures = mutableListOf<String>()
    fun verify(result: Boolean, label: String) { if (!result) failures += label }
    fun fresh(): Pair<Fixture, TextureView> {
        controller.reset()
        val overlay = Fixture()
        return overlay to overlay.mount()
    }

    // The departing Window's animation can end after its successor was attached.
    run {
        val (overlay, old) = fresh()
        val oldTexture = SurfaceTexture()
        old.ready(oldTexture)
        val oldWrapper = controller.active!!
        overlay.retireView()
        val next = overlay.mount() // Same numeric display; distinct view and texture.
        val nextTexture = SurfaceTexture()
        next.ready(nextTexture)
        val nextWrapper = controller.active!!
        old.destroy(oldTexture)
        verify(controller.active === nextWrapper && nextWrapper.wrapperReleases == 0 &&
            oldWrapper.wrapperReleases == 1 && oldTexture.frameworkReleases == 1,
            "departing view detached or released the replacement")
    }
    run {
        val (overlay, old) = fresh()
        val oldTexture = SurfaceTexture()
        old.ready(oldTexture)
        val oldWrapper = controller.active!!
        val delayedProof = controller.attachedProof[oldWrapper]!!
        overlay.retireView()
        val next = overlay.mount()
        next.ready(SurfaceTexture())
        val notes = controller.notes
        old.update(oldTexture)
        delayedProof()
        verify(overlay.framePhase == MonitorFramePhase.WAITING && controller.notes == notes,
            "stale renderer credited a replacement frame")
    }
    run {
        val (overlay, old) = fresh()
        overlay.retireView()
        val next = overlay.mount()
        next.ready(SurfaceTexture())
        val nextWrapper = controller.active!!
        old.ready(SurfaceTexture())
        verify(controller.active === nextWrapper && nextWrapper.wrapperReleases == 0 &&
            controller.wrappers.size == 1, "stale availability stole successor ownership")
    }

    // Replacing a texture on the same current view must also reject old events.
    run {
        val (overlay, view) = fresh()
        val oldTexture = SurfaceTexture()
        view.ready(oldTexture)
        val oldWrapper = controller.active!!
        val next = SurfaceTexture()
        view.ready(next)
        val newWrapper = controller.active!!
        view.update(oldTexture)
        verify(overlay.framePhase == MonitorFramePhase.WAITING,
            "old texture credited new texture on the same view")
        view.destroy(oldTexture)
        verify(controller.active === newWrapper && newWrapper.wrapperReleases == 0 &&
            oldWrapper.wrapperReleases == 1, "old texture detached next texture on the same view")
    }

    run {
        val (overlay, view) = fresh()
        val first = SurfaceTexture()
        view.ready(first)
        val firstWrapper = controller.active!!
        view.update(first)
        verify(overlay.framePhase == MonitorFramePhase.VERIFIED, "first real frame not credited")
        view.destroy(first)
        verify(controller.active == null && firstWrapper.wrapperReleases == 1 &&
            overlay.framePhase == MonitorFramePhase.WAITING, "current destruction not released/waiting")
        val resumed = SurfaceTexture()
        view.ready(resumed)
        val resumedWrapper = controller.active!!
        view.update(resumed)
        overlay.retireView() // Immediate teardown should not double release in callback.
        view.destroy(resumed)
        verify(controller.active == null && resumedWrapper.wrapperReleases == 1 &&
            resumed.frameworkReleases == 1 && controller.detachCalls.count { it === resumedWrapper } == 1,
            "immediate retirement leaked or released surface twice")
    }

    run {
        val (overlay, view) = fresh()
        controller.allowAttach = false
        val unavailable = SurfaceTexture()
        view.ready(unavailable)
        val failed = controller.wrappers.single()
        verify(overlay.framePhase == MonitorFramePhase.MISSING && failed.wrapperReleases == 1,
            "failed attach left an unused surface wrapper")
        view.destroy(unavailable)
        verify(failed.wrapperReleases == 1 && controller.active == null,
            "destroy after failed attach released wrapper twice")
    }
    check(failures.isEmpty()) { failures.joinToString("\n") }
    println("6 monitor surface lifecycle cases passed (JVM fake TextureView only)")
}
""")
