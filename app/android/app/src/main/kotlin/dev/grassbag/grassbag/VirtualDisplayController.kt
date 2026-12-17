package dev.grassbag.grassbag

import android.app.ActivityManager
import android.app.ActivityOptions
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.PixelFormat
import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import android.media.ImageReader
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import android.os.SystemClock
import android.util.Base64
import android.util.Log
import android.view.Display
import android.view.InputDevice
import android.view.InputEvent
import android.view.KeyCharacterMap
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.Surface
import android.view.WindowManager
import org.json.JSONObject
import rikka.shizuku.ShizukuBinderWrapper
import rikka.shizuku.SystemServiceHelper
import java.io.ByteArrayOutputStream
import java.util.concurrent.CopyOnWriteArraySet
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference

/**
 * Isolated Android Virtual Display engine for GrassBag background phone control.
 *
 * Allows AI agents to launch, observe, and control apps on a secondary virtual display
 * (`displayId > 0`) without stealing focus from the user's physical screen (`Display.DEFAULT_DISPLAY`),
 * while displaying only the selected source in [VirtualDisplayMonitorOverlay].
 * The normal render path retains one producer; screenshot readback occurs only on request.
 */
object VirtualDisplayController {
    private const val TAG = "GrassBagVDisp"

    // Hidden Android DisplayManager flags (AOSP android.hardware.display.DisplayManager)
    private const val FLAG_PUBLIC = DisplayManager.VIRTUAL_DISPLAY_FLAG_PUBLIC // 1 shl 0 = 1
    private const val FLAG_PRESENTATION = DisplayManager.VIRTUAL_DISPLAY_FLAG_PRESENTATION // 1 shl 1 = 2
    private const val FLAG_OWN_CONTENT_ONLY = DisplayManager.VIRTUAL_DISPLAY_FLAG_OWN_CONTENT_ONLY // 1 shl 3 = 8
    private const val FLAG_SUPPORTS_TOUCH = 1 shl 6 // 64
    private const val FLAG_DESTROY_CONTENT_ON_REMOVAL = 1 shl 8 // 256
    private const val FLAG_SHOULD_SHOW_SYSTEM_DECORATIONS = 1 shl 9 // 512
    private const val FLAG_TRUSTED = 1 shl 10 // 1024
    private const val FLAG_OWN_FOCUS = 1 shl 14 // 16384

    data class StartResult(
        val ok: Boolean,
        val displayId: Int,
        val width: Int,
        val height: Int,
        val densityDpi: Int,
        val tier: String,
        val error: String? = null
    )

    private val lock = Any()
    private val launchLock = Any()
    private val mainHandler = Handler(Looper.getMainLooper())
    private val stateListeners = CopyOnWriteArraySet<() -> Unit>()

    @Volatile
    private var appCtx: Context? = null
    @Volatile
    private var virtualDisplay: VirtualDisplay? = null
    @Volatile
    private var imageReader: ImageReader? = null
    @Volatile
    private var readerThread: HandlerThread? = null
    @Volatile
    private var readerHandler: Handler? = null
    @Volatile
    private var activePreviewSurface: Surface? = null
    @Volatile
    private var previewBitmapProvider: ((Int, Int) -> Bitmap?)? = null
    @Volatile
    private var attachedSurface: Surface? = null
    private val lastFrameLock = Object()
    private var lastFrameBitmap: Bitmap? = null
    private val frameEpoch = VirtualDisplayFrameEpoch()
    @Volatile
    private var frameRelay: VirtualDisplayFrameRelay? = null
    private var relayPreview: VirtualDisplayFrameRelay.Preview? = null
    private var previewEpoch = 0L
    private class DisplayLifecycle {
        var callbackPaused = false
        var effectivePaused = false
        @Volatile var removed = false
    }
    @Volatile
    private var displayLifecycle: DisplayLifecycle? = null
    private var lifecycleManager: DisplayManager? = null
    private var lifecycleListener: DisplayManager.DisplayListener? = null

    data class FrameTicket internal constructor(val displayId: Int, val epoch: Long, val previewEpoch: Long) {
        // Equality remains visual only: handoff can end on an unchanged frame. Delayed input
        // also checks this separate epoch so it cannot outlive a control change.
        internal val controls = MainHudPauseGeneration.shared.sample { false }
    }

    @Volatile
    private var currentDisplayId: Int = Display.INVALID_DISPLAY
    @Volatile
    private var currentWidth: Int = 720
    @Volatile
    private var currentHeight: Int = 1560
    @Volatile
    private var currentDensityDpi: Int = 320
    @Volatile
    private var currentTier: String = "inactive"
    @Volatile
    private var lastLaunchedPackage: String = ""
    @Volatile
    private var lastLaunchedLabel: String = ""
    @Volatile
    private var lastError: String? = null

    // Cached reflection handles for direct sub-5ms IInputManager injection via Shizuku
    private val inputReflectionLock = Any()
    @Volatile
    private var cachedInputSetDisplayId: java.lang.reflect.Method? = null
    @Volatile
    private var inputReflectionAttempted: Boolean = false

    fun addStateListener(listener: () -> Unit) {
        stateListeners.add(listener)
    }

    fun removeStateListener(listener: () -> Unit) {
        stateListeners.remove(listener)
    }

    private fun notifyStateChanged() {
        for (l in stateListeners) {
            runCatching { l() }
        }
    }

    fun isActive(): Boolean = activeDisplayId() != Display.INVALID_DISPLAY

    fun activeDisplayId(): Int = synchronized(lock) {
        val id = currentDisplayId
        if (id > Display.DEFAULT_DISPLAY && displayLifecycle?.removed != true &&
            runCatching { virtualDisplay?.display?.let { it.displayId == id && it.isValid } == true }
                .getOrDefault(false)
        ) id else Display.INVALID_DISPLAY
    }

    /** Sample assigned and live IDs together: an invalid handle is not a main-screen selection. */
    internal fun resolveTarget(
        requested: String,
        fixedDisplayId: Int?,
        allowStartingVirtual: Boolean,
        cachedNodeDisplayId: Int?,
        turnVirtualDisplayId: Int?
    ): PhoneDisplayRouting.Target = synchronized(lock) {
        PhoneDisplayRouting.decide(
            requested, fixedDisplayId, activeDisplayId(), SafetyGate.isVirtualDisplayEnabled(),
            allowStartingVirtual, cachedNodeDisplayId, turnVirtualDisplayId, currentDisplayId
        )
    }

    /** Recheck virtual isolation on the eventual dispatch thread, not only on routing. */
    internal fun needsUserMainHandoff(): Boolean =
        PhoneDisplayRouting.requiresUserMainHandoff(SafetyGate.isVirtualDisplayEnabled(), currentDisplayId)

    internal fun mainHandoffRequiredError(): JSONObject =
        JSONObject().put("ok", false).put("blocked", true)
            .put("reason", "main_display_requires_user_handoff")
            .put("hint", "没有操作主屏。若要人工继续，请从虚拟屏窗口选择「切回主屏」。")

    /** Serialize selecting virtual mode, creating a display, and dispatching global shortcuts. */
    internal fun setVirtualModePreference(enabled: Boolean) = synchronized(lock) {
        if (SafetyGate.isVirtualDisplayEnabled() != enabled) {
            MainHudPauseGeneration.shared.transition { SafetyGate.setVirtualDisplayEnabled(enabled) }
        }
        recordDisplayEventOwnerLocked()
    }

    private fun permitsMainOnlySystemIntentLocked(requested: String, fixedDisplayId: Int?): Boolean =
        PhoneDisplayRouting.permitsMainOnlySystemIntent(
            requested = requested,
            fixedDisplayId = fixedDisplayId,
            // A not-yet-released handle must not authorize global actions, even
            // if the platform has stopped reporting it as a valid display.
            assignedVirtualDisplayId = currentDisplayId,
            virtualModeEnabled = SafetyGate.isVirtualDisplayEnabled()
        )

    internal fun permitsMainOnlySystemIntent(requested: String, fixedDisplayId: Int?): Boolean =
        synchronized(lock) { permitsMainOnlySystemIntentLocked(requested, fixedDisplayId) }

    internal fun <T : Any> dispatchMainOnlySystemIntent(
        requested: String,
        fixedDisplayId: Int?,
        submit: () -> T
    ): T? = synchronized(lock) {
        if (permitsMainOnlySystemIntentLocked(requested, fixedDisplayId)) submit() else null
    }

    internal fun inactiveError(): JSONObject =
        virtualError("virtual_display_not_active", "虚拟屏已关闭或不可用。没有切到主屏；可以重新启动虚拟屏。")

    internal fun startError(result: StartResult): JSONObject =
        virtualError("virtual_display_start_failed", "无法启动虚拟屏。没有切到主屏。")
            .apply { if (result.error != null) put("detail", result.error) }

    private fun virtualError(reason: String, hint: String, displayId: Int? = null): JSONObject =
        JSONObject().put("ok", false).put("reason", reason).put("hint", hint)
            .put("display", "virtual").apply { if (displayId != null) put("displayId", displayId) }

    private fun noFrameError(displayId: Int): JSONObject =
        virtualError("virtual_frame_not_ready", "虚拟屏还没有可用画面。请稍后重试或检查悬浮窗；没有截取主屏。", displayId)

    internal fun inputFrameError(displayId: Int): JSONObject =
        if (activeDisplayId() != displayId || displayId <= Display.DEFAULT_DISPLAY) inactiveError()
        else virtualError(
            "virtual_frame_not_ready",
            "虚拟屏当前画面还未就绪或已切换，已停止这一步。请确认画面后重试；不会切到主屏。",
            displayId
        )

    internal fun inputFrameTicket(displayId: Int): FrameTicket? = synchronized(lock) {
        val selected = virtualDisplay?.display
        if (displayId <= Display.DEFAULT_DISPLAY || currentDisplayId != displayId ||
            selected?.displayId != displayId || !selected.isValid
        ) return@synchronized null
        synchronized(lastFrameLock) {
            observeDisplayStateLocked(selected)
            if (selected.state == Display.STATE_ON && hasCurrentFrameLocked()) FrameTicket(displayId, frameEpoch.generation, previewEpoch)
            else null
        }
    }

    private fun hasCurrentFrameLocked(): Boolean {
        if (attachedSurface?.isValid != true || !frameEpoch.ready) return false
        val relay = frameRelay ?: return true // Existing ImageReader / direct TextureView fallback.
        if (!relay.hasSource(frameEpoch.generation)) return false
        if (activePreviewSurface == null) return true
        val preview = relayPreview ?: return false
        return preview.surface === activePreviewSurface && relay.hasPreviewProof(preview, frameEpoch.generation)
    }

    internal fun isInputFrameCurrent(ticket: FrameTicket): Boolean = inputFrameTicket(ticket.displayId) == ticket

    internal fun isDeferredInputCurrent(ticket: FrameTicket): Boolean =
        isInputFrameCurrent(ticket) && MainHudPauseGeneration.shared.sameControlEpoch(ticket.controls)

    internal fun <T : Any> withDeferredInputFrame(ticket: FrameTicket, submit: () -> T): T? = synchronized(lock) {
        if (isDeferredInputCurrent(ticket)) submit() else null
    }

    // A DOWN already accepted by the platform still needs its matching UP on the same source.
    internal fun <T : Any> withCurrentInputFrame(ticket: FrameTicket, submit: () -> T): T? = synchronized(lock) {
        if (isInputFrameCurrent(ticket)) submit() else null
    }

    private fun incompleteVirtualInput(displayId: Int): JSONObject =
        virtualError("virtual_input_incomplete", "未确认虚拟屏完成操作；不会重新发送或切到主屏。", displayId)

    private fun chooseInputFrame(displayId: Int, expected: FrameTicket?): FrameTicket? =
        if (expected == null) inputFrameTicket(displayId)
        else expected.takeIf { it.displayId == displayId && isDeferredInputCurrent(it) }

    fun displaySize(): Pair<Int, Int> = currentWidth to currentHeight

    fun currentAppPackage(): String = lastLaunchedPackage

    fun currentAppLabel(): String = lastLaunchedLabel

    private data class DisplayEventOwner(val enabled: Boolean, val displayId: Int, val appLabel: String)

    @Volatile
    private var displayEventOwner = DisplayEventOwner(SafetyGate.isVirtualDisplayEnabled(), Display.INVALID_DISPLAY, "")

    // Writers already hold the display lock. Main delivery reads the immutable
    // tuple without waiting on a display lock, a Binder lookup or an ADB probe.
    private fun recordDisplayEventOwnerLocked() {
        val id = if (displayLifecycle?.removed == true) Display.INVALID_DISPLAY else currentDisplayId
        displayEventOwner = DisplayEventOwner(
            SafetyGate.isVirtualDisplayEnabled(), id,
            if (id > Display.DEFAULT_DISPLAY) lastLaunchedLabel else ""
        )
    }

    internal fun eventStatusMap(): Map<String, Any?> {
        val owner = displayEventOwner
        return mapOf(
            "enabled" to owner.enabled,
            "active" to (owner.displayId > Display.DEFAULT_DISPLAY),
            "displayId" to owner.displayId,
            "appLabel" to owner.appLabel
        )
    }

    fun statusMap(): Map<String, Any?> {
        // Use one owner read for both active and ID, plus its metadata.
        val owned = synchronized(lock) {
            val id = activeDisplayId()
            mapOf(
                "active" to (id != Display.INVALID_DISPLAY),
                "enabled" to SafetyGate.isVirtualDisplayEnabled(),
                "displayId" to id,
                "width" to currentWidth,
                "height" to currentHeight,
                "densityDpi" to currentDensityDpi,
                "tier" to currentTier,
                "appPackage" to lastLaunchedPackage,
                "appLabel" to lastLaunchedLabel,
                "lastError" to lastError
            )
        }
        val monitor = VirtualDisplayMonitorOverlay.peekInstance()
        return owned + mapOf(
            "monitorVisible" to (monitor?.isVisible() == true),
            "monitorDocked" to (monitor?.isDocked() == true),
            "monitorInteractive" to (monitor?.isInteractive() == true),
            "privilegeChannel" to AdbPrivilegeController.activePrivilegeChannel()
        )
    }

    fun statusJson(): JSONObject = JSONObject().apply {
        for ((k, v) in statusMap()) {
            put(k, v ?: JSONObject.NULL)
        }
    }

    private fun computeAspectMatchedDimensions(ctx: Context): Triple<Int, Int, Int> {
        val wm = ctx.getSystemService(Context.WINDOW_SERVICE) as? WindowManager
        var physW = 1080
        var physH = 2340
        if (wm != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val b = runCatching { wm.maximumWindowMetrics.bounds }.getOrNull()
            if (b != null && b.width() > 0 && b.height() > 0) {
                physW = minOf(b.width(), b.height())
                physH = maxOf(b.width(), b.height())
            }
        } else {
            val dm = ctx.resources.displayMetrics
            if (dm.widthPixels > 0 && dm.heightPixels > 0) {
                physW = minOf(dm.widthPixels, dm.heightPixels)
                physH = maxOf(dm.widthPixels, dm.heightPixels)
            }
        }
        // Keep virtual width at 720px (even-aligned) for crisp mobile layouts + ultra-fast frame reads.
        val targetW = 720
        val aspect = (physH.toFloat() / physW.toFloat()).coerceIn(1.75f, 2.35f)
        val targetH = (((targetW * aspect).toInt() + 7) / 8) * 8
        val dpi = 320
        return Triple(targetW, targetH, dpi)
    }

    /**
     * Ensures an isolated background VirtualDisplay is running (creating it if needed) and optionally
     * shows the Liquid Glass floating monitor window.
     */
    fun ensureStarted(
        context: Context,
        showMonitor: Boolean = true,
        width: Int? = null,
        height: Int? = null,
        densityDpi: Int? = null
    ): StartResult {
        val ctx = context.applicationContext
        appCtx = ctx
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
            lastError = "虚拟屏隔离模式需要 Android 11 及以上系统"
            return StartResult(false, Display.INVALID_DISPLAY, 0, 0, 0, "unsupported", lastError)
        }
        val started = synchronized(lock) {
            if (isActive()) {
                if (showMonitor) {
                    VirtualDisplayMonitorOverlay.getInstance(ctx).show(
                        width = currentWidth,
                        height = currentHeight,
                        appLabel = lastLaunchedLabel.ifBlank { null },
                        displayId = currentDisplayId
                    )
                }
                return StartResult(true, currentDisplayId, currentWidth, currentHeight, currentDensityDpi, currentTier)
            }

            // A stopped/invalidated display may still own handles until the next explicit start.
            if (virtualDisplay != null) releaseDisplayLocked()
            val (defW, defH, defDpi) = computeAspectMatchedDimensions(ctx)
            val w = (width ?: defW).coerceIn(480, 1080) and 0x7FFFFFF8
            val h = (height ?: defH).coerceIn(800, 2400) and 0x7FFFFFF8
            val dpi = (densityDpi ?: defDpi).coerceIn(160, 480)

            val dm = ctx.getSystemService(Context.DISPLAY_SERVICE) as? DisplayManager
                ?: return StartResult(false, Display.INVALID_DISPLAY, 0, 0, 0, "error", "display_manager_unavailable")

            val relay = VirtualDisplayFrameRelay.create(w, h) { engine, timestamp ->
                synchronized(lastFrameLock) {
                    if (frameRelay !== engine || attachedSurface !== engine.producer) return@synchronized null
                    observeDisplayStateLocked(virtualDisplay?.display)
                    val first = !frameEpoch.ready
                    if (!frameEpoch.publish(timestamp)) return@synchronized null
                    if (first) VirtualDisplayMonitorOverlay.peekInstance()?.showTaskIfReady(currentDisplayId)
                    lastFrameLock.notifyAll()
                    frameEpoch.generation
                }
            }
            val thread = if (relay == null) HandlerThread("gb-vdisp-reader").apply { start() } else null
            val handler = relay?.handler ?: Handler(checkNotNull(thread).looper)
            val reader = if (relay == null) createFrameReader(w, h, handler) else null
            val targetSurface = relay?.producer ?: checkNotNull(reader).surface
            val lifecycle = DisplayLifecycle()
            val callback = object : VirtualDisplay.Callback() {
                override fun onPaused() = updateProducerLifecycle(lifecycle, paused = true)
                override fun onResumed() = updateProducerLifecycle(lifecycle, paused = false)
                override fun onStopped() = updateProducerLifecycle(lifecycle, paused = true)
            }
            val created = createVirtualDisplayWithFallbackLadder(dm, w, h, dpi, targetSurface, callback, handler)
            if (created == null) {
                runCatching { relay?.close() }
                runCatching { reader?.close() }
                runCatching { thread?.quitSafely() }
                lastError = lastError ?: "无法创建虚拟屏幕（系统限制）"
                return StartResult(false, Display.INVALID_DISPLAY, 0, 0, 0, "failed", lastError)
            }

            val (vd, tier) = created
            val dispId = runCatching { vd.display?.takeIf { it.isValid }?.displayId ?: Display.INVALID_DISPLAY }
                .getOrDefault(Display.INVALID_DISPLAY)
            if (dispId == Display.INVALID_DISPLAY || dispId == Display.DEFAULT_DISPLAY) {
                runCatching { vd.release() }
                runCatching { relay?.close() }
                runCatching { reader?.close() }
                runCatching { thread?.quitSafely() }
                lastError = "虚拟屏幕分配 Display ID 失败"
                return StartResult(false, Display.INVALID_DISPLAY, 0, 0, 0, "failed", lastError)
            }

            virtualDisplay = vd
            currentDisplayId = dispId
            synchronized(lastFrameLock) {
                displayLifecycle = lifecycle
                imageReader = reader
                frameRelay = relay
                attachedSurface = targetSurface
                frameEpoch.setPaused(false)
                observeDisplayStateLocked(vd.display)
                relay?.setProducerEpoch(frameEpoch.generation.takeUnless { lifecycle.effectivePaused })
            }
            recordDisplayEventOwnerLocked()
            watchDisplayState(dm, lifecycle, dispId, handler)
            readerThread = thread
            readerHandler = handler.takeIf { reader != null }
            currentWidth = w
            currentHeight = h
            currentDensityDpi = dpi
            currentTier = tier
            lastError = null
            Log.i(TAG, "VirtualDisplay created: id=$dispId ${w}x${h}@${dpi}dpi tier=$tier renderer=${if (relay == null) "direct" else "stable"}")
            StartResult(true, dispId, w, h, dpi, tier)
        }

        if (showMonitor) {
            VirtualDisplayMonitorOverlay.getInstance(ctx).show(
                width = started.width,
                height = started.height,
                displayId = started.displayId
            )
        }
        notifyStateChanged()
        return started
    }

    private fun createFrameReader(w: Int, h: Int, handler: Handler): ImageReader {
        val reader = ImageReader.newInstance(w, h, PixelFormat.RGBA_8888, 2)
        reader.setOnImageAvailableListener({ r ->
            val img = runCatching { r.acquireLatestImage() }.getOrNull() ?: return@setOnImageAvailableListener
            try {
                val sourceEpoch = synchronized(lastFrameLock) {
                    if (imageReader !== r || attachedSurface !== r.surface) return@synchronized null
                    observeDisplayStateLocked(virtualDisplay?.display)
                    frameEpoch.generation
                } ?: return@setOnImageAvailableListener
                val timestamp = img.timestamp.takeIf { it > 0 } ?: return@setOnImageAvailableListener
                val plane = img.planes.firstOrNull() ?: return@setOnImageAvailableListener
                val pixelStride = plane.pixelStride
                val rowStride = plane.rowStride
                val rowPadding = rowStride - pixelStride * w
                val rawW = w + rowPadding / pixelStride
                val bmp = Bitmap.createBitmap(rawW, h, Bitmap.Config.ARGB_8888)
                bmp.copyPixelsFromBuffer(plane.buffer)
                val cropped = if (rawW != w) {
                    Bitmap.createBitmap(bmp, 0, 0, w, h).also { bmp.recycle() }
                } else {
                    bmp
                }
                synchronized(lastFrameLock) {
                    val first = !frameEpoch.ready
                    if (frameEpoch.generation == sourceEpoch && imageReader === r && attachedSurface === r.surface &&
                        frameEpoch.publish(timestamp)
                    ) {
                        lastFrameBitmap?.recycle()
                        lastFrameBitmap = cropped
                        if (first) VirtualDisplayMonitorOverlay.peekInstance()?.showTaskIfReady(currentDisplayId)
                    } else {
                        cropped.recycle()
                    }
                }
            } catch (_: Throwable) {
            } finally {
                runCatching { img.close() }
            }
        }, handler)
        return reader
    }

    /**
     * Progressive flag fallback ladder handling Android 11-17 security boundaries gracefully:
     *  1. Trusted + OwnFocus + SupportsTouch + SystemDecorations (Android 11-14 / privileged builds)
     *  2. Public + Presentation + OwnContentOnly + DestroyOnRemoval + SupportsTouch
     *  3. Drop touch support, not DestroyOnRemoval: public displays otherwise move tasks to the main screen.
     */
    private fun createVirtualDisplayWithFallbackLadder(
        dm: DisplayManager,
        width: Int,
        height: Int,
        dpi: Int,
        surface: Surface,
        callback: VirtualDisplay.Callback,
        handler: Handler
    ): Pair<VirtualDisplay, String>? {
        val candidates = listOf(
            "trusted_interactive" to (
                FLAG_PUBLIC or FLAG_PRESENTATION or FLAG_OWN_CONTENT_ONLY or
                    FLAG_DESTROY_CONTENT_ON_REMOVAL or FLAG_SUPPORTS_TOUCH or
                    FLAG_TRUSTED or FLAG_OWN_FOCUS or FLAG_SHOULD_SHOW_SYSTEM_DECORATIONS
                ),
            "public_touch" to (
                FLAG_PUBLIC or FLAG_PRESENTATION or FLAG_OWN_CONTENT_ONLY or
                    FLAG_DESTROY_CONTENT_ON_REMOVAL or FLAG_SUPPORTS_TOUCH
                ),
            "standard_public" to (
                FLAG_PUBLIC or FLAG_PRESENTATION or FLAG_OWN_CONTENT_ONLY or
                    FLAG_DESTROY_CONTENT_ON_REMOVAL
                )
        )
        var lastErrMsg: String? = null
        for ((tier, flags) in candidates) {
            try {
                val vd = dm.createVirtualDisplay(
                    "GrassBagVirtualScreen",
                    width,
                    height,
                    dpi,
                    surface,
                    flags,
                    callback,
                    handler
                )
                if (vd != null) {
                    return vd to tier
                }
            } catch (t: Throwable) {
                lastErrMsg = "${t.javaClass.simpleName}: ${t.message}"
                Log.d(TAG, "createVirtualDisplay tier=$tier skipped: $lastErrMsg")
            }
        }
        lastError = lastErrMsg
        return null
    }

    /** Attach a preview consumer without moving a working relay producer. */
    fun attachPreviewSurface(
        surface: Surface,
        displayId: Int = activeDisplayId(),
        onFrameProven: (() -> Unit)? = null,
        bitmapProvider: (Int, Int) -> Bitmap?
    ): Boolean = synchronized(lock) {
        if (displayId <= Display.DEFAULT_DISPLAY || activeDisplayId() != displayId || !surface.isValid) {
            return@synchronized false
        }
        val relay = frameRelay
        if (relay != null) {
            synchronized(lastFrameLock) previewLock@{
                if (activePreviewSurface === surface) return@previewLock
                val preview = VirtualDisplayFrameRelay.Preview(surface) {
                    synchronized(lastFrameLock) { lastFrameLock.notifyAll() }
                    if (onFrameProven != null) mainHandler.post {
                        if (notePreviewFrame(displayId, surface, 0L)) onFrameProven()
                    }
                }
                relayPreview?.let { relay.detach(it) }
                relayPreview = preview
                activePreviewSurface = surface
                previewBitmapProvider = null
                previewEpoch++
                lastFrameLock.notifyAll()
                relay.attach(preview)
            }
        } else {
            if (!selectSurfaceLocked(surface)) return@synchronized false
            synchronized(lastFrameLock) {
                activePreviewSurface = surface
                previewBitmapProvider = bitmapProvider
                previewEpoch++
            }
        }
        true
    }

    internal fun notePreviewFrame(displayId: Int, surface: Surface, timestampNanos: Long): Boolean =
        synchronized(lastFrameLock) {
            if (displayId <= Display.DEFAULT_DISPLAY || currentDisplayId != displayId ||
                activePreviewSurface !== surface || !surface.isValid
            ) return@synchronized false
            observeDisplayStateLocked(virtualDisplay?.display)
            if (frameRelay != null) {
                // A TextureView callback can legitimately report zero while
                // its private output already contains the relayed buffer.
                return@synchronized hasCurrentFrameLocked()
            }
            if (attachedSurface !== surface) return@synchronized false
            frameEpoch.publish(timestampNanos)
        }

    fun detachPreviewSurface(surface: Surface) {
        synchronized(lock) {
            // A destroyed TextureView from an earlier window must not detach a new one.
            if (activePreviewSurface !== surface) return
            val relay = frameRelay
            if (relay != null) {
                synchronized(lastFrameLock) {
                    relayPreview?.let { relay.detach(it) }
                    relayPreview = null
                    activePreviewSurface = null
                    previewBitmapProvider = null
                    previewEpoch++
                    lastFrameLock.notifyAll()
                }
                return
            }
            activePreviewSurface = null
            previewBitmapProvider = null
            // Legacy direct Surface handoff still uses a new consumer identity.
            val retired = imageReader
            val next = readerHandler?.let { handler ->
                runCatching { createFrameReader(currentWidth, currentHeight, handler) }.getOrNull()
            }
            synchronized(lastFrameLock) {
                previewEpoch++
                if (next != null && selectSurfaceLocked(next.surface)) {
                    imageReader = next
                } else {
                    attachedSurface = null
                    imageReader = null
                    resetSurfaceLocked()
                    runCatching { next?.close() }
                }
            }
            runCatching { retired?.close() }
        }
    }

    private fun selectSurfaceLocked(surface: Surface?): Boolean {
        val vd = virtualDisplay ?: return false
        if (!isActive() || surface?.isValid != true) return false
        if (attachedSurface === surface) return true
        synchronized(lastFrameLock) {
            if (runCatching { vd.surface = surface }.isFailure) return false
            resetSurfaceLocked()
            attachedSurface = surface
        }
        return true
    }

    private fun watchDisplayState(dm: DisplayManager, lifecycle: DisplayLifecycle, displayId: Int, handler: Handler) {
        val listener = object : DisplayManager.DisplayListener {
            override fun onDisplayAdded(id: Int) = Unit
            override fun onDisplayChanged(id: Int) {
                if (id != displayId) return
                synchronized(lastFrameLock) {
                    if (displayLifecycle === lifecycle) observeDisplayStateLocked(virtualDisplay?.display)
                }
            }
            override fun onDisplayRemoved(id: Int) {
                if (id != displayId) return
                val removedCurrent = synchronized(lock) {
                    synchronized(lastFrameLock) {
                        if (displayLifecycle !== lifecycle || currentDisplayId != id || lifecycle.removed) {
                            false
                        } else {
                            lifecycle.removed = true
                            observeDisplayStateLocked(null)
                            recordDisplayEventOwnerLocked()
                            true
                        }
                    }
                }
                if (removedCurrent) mainHandler.post {
                    // The listener can run after stop/recreate; never publish a
                    // former owner's removal as the new display's state.
                    if (displayLifecycle === lifecycle && currentDisplayId == id) {
                        VirtualDisplayMonitorOverlay.peekInstance()?.dismiss(immediate = true, displayId = id)
                        notifyStateChanged()
                    }
                }
            }
        }
        if (runCatching { dm.registerDisplayListener(listener, handler) }.isSuccess) {
            lifecycleManager = dm
            lifecycleListener = listener
        }
    }

    private fun updateProducerLifecycle(lifecycle: DisplayLifecycle, paused: Boolean) {
        synchronized(lastFrameLock) {
            if (displayLifecycle !== lifecycle) return
            lifecycle.callbackPaused = paused
            observeDisplayStateLocked(virtualDisplay?.display)
        }
    }

    private fun observeDisplayStateLocked(display: Display?) {
        val lifecycle = displayLifecycle ?: return
        // setSurface(null) can turn the display OFF without delivering
        // VirtualDisplay.Callback.onPaused(). Honor both independent signals.
        val paused = lifecycle.removed || lifecycle.callbackPaused || display?.displayId != currentDisplayId ||
            !display.isValid || display.state != Display.STATE_ON
        if (paused == lifecycle.effectivePaused) return
        lifecycle.effectivePaused = paused
        frameEpoch.setPaused(paused)
        frameRelay?.setProducerEpoch(frameEpoch.generation.takeUnless { paused })
        if (paused) recycleFrameLocked()
        lastFrameLock.notifyAll()
    }

    private fun resetSurfaceLocked() {
        frameEpoch.newSurface()
        recycleFrameLocked()
    }

    private fun recycleFrameLocked() {
        lastFrameBitmap?.recycle()
        lastFrameBitmap = null
    }

    private fun releaseDisplayLocked(): Int {
        val prevId = currentDisplayId
        currentDisplayId = Display.INVALID_DISPLAY
        displayLifecycle = null
        val listener = lifecycleListener
        if (listener != null) runCatching { lifecycleManager?.unregisterDisplayListener(listener) }
        lifecycleListener = null
        lifecycleManager = null
        attachedSurface = null
        activePreviewSurface = null
        previewBitmapProvider = null
        val relay = synchronized(lastFrameLock) {
            val old = frameRelay
            old?.setProducerEpoch(null)
            relayPreview = null
            frameRelay = null
            frameEpoch.setPaused(false)
            resetSurfaceLocked()
            previewEpoch++
            lastFrameLock.notifyAll()
            old
        }
        runCatching { virtualDisplay?.release() }
        virtualDisplay = null
        runCatching { relay?.close() }
        runCatching { imageReader?.close() }
        imageReader = null
        runCatching { readerThread?.quitSafely() }
        readerThread = null
        readerHandler = null
        currentTier = "inactive"
        lastLaunchedPackage = ""
        lastLaunchedLabel = ""
        recordDisplayEventOwnerLocked()
        if (prevId != Display.INVALID_DISPLAY) Log.i(TAG, "VirtualDisplay stopped: id=$prevId")
        return prevId
    }

    fun stop(hideMonitor: Boolean = true) {
        val stoppedId = synchronized(lock) { releaseDisplayLocked() }
        if (hideMonitor && stoppedId > Display.DEFAULT_DISPLAY) {
            VirtualDisplayMonitorOverlay.peekInstance()?.dismiss(immediate = false, displayId = stoppedId)
        }
        notifyStateChanged()
    }

    private data class LaunchProducer(val lifecycle: DisplayLifecycle, val surface: Surface, val epoch: Long)

    private fun launchProducer(displayId: Int): LaunchProducer? = synchronized(lock) {
        if (activeDisplayId() != displayId || displayId <= Display.DEFAULT_DISPLAY) return null
        val lifecycle = displayLifecycle ?: return null
        val surface = attachedSurface?.takeIf { it.isValid } ?: return null
        synchronized(lastFrameLock) {
            observeDisplayStateLocked(virtualDisplay?.display)
            if (lifecycle.effectivePaused) null
            // A first app may be needed to produce the first frame. Bind the
            // original producer generation, not an already-rendered image.
            else LaunchProducer(lifecycle, surface, frameEpoch.generation)
        }
    }

    private fun launchContextChanged(displayId: Int): JSONObject = virtualError(
        "virtual_launch_context_changed",
        "虚拟屏画面或操作归属已切换。未重复打开，也没有改到主屏；请重新选择目标。",
        displayId
    )

    /**
     * Requests a single launch on the preselected display, and confirms a live window there.
     * No mode escalation, main display fallback or recreation on a stale request.
     */
    fun launchOnVirtualDisplay(
        context: Context,
        expectedDisplayId: Int,
        intent: Intent,
        expectedPackage: String,
        appLabel: String,
        opened: String,
        isUrl: Boolean = false,
        ownsLaunch: () -> Boolean
    ): JSONObject {
        val producer = launchProducer(expectedDisplayId) ?: return inputFrameError(expectedDisplayId)
        return synchronized(launchLock) {
            launchOnSelectedDisplay(context, expectedDisplayId, intent, expectedPackage, appLabel, opened, isUrl) {
                ownsLaunch() && launchProducer(expectedDisplayId) == producer
            }
        }
    }

    private fun launchOnSelectedDisplay(
        context: Context,
        expectedDisplayId: Int,
        intent: Intent,
        expectedPackage: String,
        appLabel: String,
        opened: String,
        isUrl: Boolean,
        canCommit: () -> Boolean
    ): JSONObject {
        val ctx = context.applicationContext
        val displayId = expectedDisplayId
        if (SafetyGate.isEmergencyStopped()) {
            return virtualError("emergency_stop_active", "手机操控已急停；未发起打开。", displayId)
        }
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R ||
            displayId <= Display.DEFAULT_DISPLAY || activeDisplayId() != displayId
        ) return inactiveError()
        if (!ctx.packageManager.hasSystemFeature(PackageManager.FEATURE_ACTIVITIES_ON_SECONDARY_DISPLAYS)) {
            return virtualError("virtual_secondary_activities_unsupported", "设备不支持在第二块屏幕打开应用；未切到主屏。", displayId)
        }

        val svc = GrassBagAccessibilityService.current() ?: return virtualError(
            "virtual_launch_verification_unavailable", "无障碍服务尚未连接，无法验证应用打开在哪块屏；未发起打开。", displayId
        )
        fun stillSelected() = GrassBagAccessibilityService.current() === svc && canCommit()
        if (!stillSelected()) return launchContextChanged(displayId)
        val beforeVirtual = svc.observedTopAppWindow(displayId)
        if (!isUrl && beforeVirtual?.packageName == expectedPackage) {
            if (!stillSelected()) return launchContextChanged(displayId)
            // An already visible app is a successful warm open without issuing another start.
            return recordConfirmedLaunch(ctx, displayId, expectedPackage, appLabel, opened,
                isUrl, via = "virtual_observed", alreadyVisible = true)
        }
        val beforeMain = svc.observedTopAppWindow(Display.DEFAULT_DISPLAY)
        val beforeWindowChange = svc.lastWindowStateChangeAt(displayId, expectedPackage)
        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        // Preserve the existing, user-enabled Android debugging mode. Choose before any
        // native start is attempted, and never try another identity if the chosen one fails.
        val authorizedChannel = AdbPrivilegeController.selectedVirtualLaunchChannel()
        val via: String
        if (authorizedChannel == null) {
            via = "virtual_api"
            synchronized(lock) {
                if (!stillSelected()) return launchContextChanged(displayId)
                val activityManager = ctx.getSystemService(ActivityManager::class.java)
                if (activityManager == null || !runCatching {
                        activityManager.isActivityStartAllowedOnDisplay(svc, displayId, intent)
                    }.getOrDefault(false)
                ) {
                    return virtualError("virtual_launch_not_allowed", "Android 不允许在此虚拟屏打开这个应用。没有改到主屏打开。", displayId)
                }
                if (!stillSelected()) return launchContextChanged(displayId)
                val launchError = runCatching {
                    val options = ActivityOptions.makeBasic().setLaunchDisplayId(displayId)
                    svc.startActivity(intent, options.toBundle())
                }.exceptionOrNull()
                if (launchError != null) {
                    return virtualError("virtual_launch_failed", "虚拟屏无法打开此应用；没有改到主屏打开。", displayId)
                }
            }
        } else {
            via = "virtual_" + authorizedChannel.label
            val component = intent.resolveActivity(ctx.packageManager)?.takeIf { it.packageName == expectedPackage }
                ?: return virtualError("virtual_launch_target_unconfirmed", "无法确认虚拟屏要打开的应用；未发起打开。", displayId)
            fun canSubmitPrivileged() = SafetyGate.isVirtualDisplayEnabled() && stillSelected()
            if (!canSubmitPrivileged()) return launchContextChanged(displayId)
            val dispatched = AdbPrivilegeController.startOnAuthorizedVirtualDisplay(
                authorizedChannel, displayId, component, intent.data.takeIf { isUrl },
                beforeDispatch = ::canSubmitPrivileged
            ) ?: return virtualError(
                "virtual_launch_channel_unavailable", "原已授权的虚拟屏通道已断开；没有换通道或切到主屏。", displayId
            )
            if (dispatched.exitCode == MainHudPauseGeneration.FENCED_TRANSPORT_EXIT) {
                return launchContextChanged(displayId)
            }
            // Android's activity service can print a refusal even when a shell wrapper exits zero.
            val rejected = sequenceOf(dispatched.stdout, dispatched.stderr).flatMap { it.lineSequence() }
                .map { it.trim() }.any {
                    it.startsWith("Error", ignoreCase = true) || it.contains("Permission Denial", ignoreCase = true) ||
                        it.contains("SecurityException", ignoreCase = true)
                }
            if (rejected || (!dispatched.ok && dispatched.exitCode > 0)) {
                return virtualError("virtual_launch_not_allowed", "Android 未允许已授权通道在此虚拟屏打开应用；没有切到主屏。", displayId)
            }
            // Transport acceptance, timeout and exit code all still require a live matching window.
        }

        val deadline = SystemClock.elapsedRealtime() + 1_800L
        do {
            if (activeDisplayId() != displayId) return inactiveError()
            if (GrassBagAccessibilityService.current() !== svc) break
            val main = svc.observedTopAppWindow(Display.DEFAULT_DISPLAY)
            if (main?.packageName == expectedPackage && main != beforeMain) {
                return virtualError("virtual_launch_wrong_display", "Android 将应用显示在主屏，未在虚拟屏继续操作。", displayId)
            }
            val shown = svc.observedTopAppWindow(displayId)
            if (shown?.packageName == expectedPackage &&
                (!isUrl || shown != beforeVirtual || svc.lastWindowStateChangeAt(displayId, expectedPackage) > beforeWindowChange)
            ) {
                return recordConfirmedLaunch(ctx, displayId, expectedPackage, appLabel, opened, isUrl, via = via)
            }
            if (Thread.currentThread().isInterrupted) break
            SystemClock.sleep(50L)
        } while (SystemClock.elapsedRealtime() < deadline)

        return virtualError(
            "virtual_launch_unconfirmed",
            "未能在指定虚拟屏确认应用窗口。请先检查虚拟屏；GrassBag 不会自动重试或切到主屏。",
            displayId
        )
    }

    private fun recordConfirmedLaunch(
        ctx: Context,
        displayId: Int,
        pkg: String,
        appLabel: String,
        opened: String,
        isUrl: Boolean,
        via: String,
        alreadyVisible: Boolean = false
    ): JSONObject {
        synchronized(lock) {
            if (activeDisplayId() != displayId) return inactiveError()
            if (attachedSurface?.isValid != true) return noFrameError(displayId)
            lastLaunchedPackage = pkg
            lastLaunchedLabel = appLabel
            recordDisplayEventOwnerLocked()
        }
        VirtualDisplayMonitorOverlay.getInstance(ctx).updateStatus(
            actionLabel = if (isUrl) "打开网页链接" else "打开「$appLabel」",
            appLabel = appLabel
        )
        notifyStateChanged()
        return JSONObject()
            .put("ok", true)
            .put("opened", opened)
            .put("resolvedPackage", pkg)
            .put("display", "virtual")
            .put("displayId", displayId)
            .put("via", via)
            .put("alreadyVisible", alreadyVisible)
    }

    internal class UiHandoff(
        val service: GrassBagAccessibilityService, val frame: FrameTicket,
        val selection: VirtualAppHandoff, val ownsUi: () -> Boolean
    ) {
        fun current() = service === GrassBagAccessibilityService.current() && ownsUi() &&
            !SafetyGate.isEmergencyStopped() && isDeferredInputCurrent(frame)
    }

    /** Called at the UI boundary, never after queueing or waiting for the launch lock. */
    internal fun captureUiHandoff(
        displayId: Int = activeDisplayId(), ownsUi: () -> Boolean
    ): UiHandoff? {
        val at = SystemClock.elapsedRealtime()
        val svc = GrassBagAccessibilityService.current() ?: return null
        val frame = inputFrameTicket(displayId) ?: return null
        val selection = VirtualAppHandoff.select(svc.handoffWindows(displayId), at) ?: return null
        return UiHandoff(svc, frame, selection, ownsUi).takeIf { it.current() }
    }

    /** Explicit native UI handoff. Never called by daemon tools. */
    internal fun handoffCurrentVirtualAppToMainFromUi(
        context: Context, ticket: UiHandoff
    ): Boolean = synchronized(launchLock) {
        val ctx = context.applicationContext
        val expectedDisplayId = ticket.frame.displayId
        val svc = ticket.service
        fun eligible(): Boolean = ticket.current() &&
            ticket.selection.allows(svc.handoffWindows(expectedDisplayId), SystemClock.elapsedRealtime()) &&
            ticket.current()
        if (!eligible()) return false
        val source = svc.observedTopAppWindow(expectedDisplayId) ?: return false
        if (source.windowId != ticket.selection.sourceId) return false
        val pkg = source.packageName.takeIf { it != ctx.packageName } ?: return false
        val intent = ctx.packageManager.getLaunchIntentForPackage(pkg) ?: return false
        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_REORDER_TO_FRONT)
        val opts = ActivityOptions.makeBasic().setLaunchDisplayId(Display.DEFAULT_DISPLAY).toBundle()
        fun stillSelected() = ticket.current() &&
            svc.observedTopAppWindow(expectedDisplayId) == source && eligible()
        // Don't hold the display lock while resolving another application's window root.
        if (!stillSelected()) return false
        val submitted = synchronized(lock) {
            if (!ticket.current()) return false
            runCatching { svc.startActivity(intent, opts) }
        }
        if (submitted.isFailure) {
            // A transport timeout/unknown result is not permission to launch twice.
            if (submitted.exceptionOrNull() !is SecurityException || !stillSelected()) return false
            val comp = intent.component?.flattenToShortString() ?: return false
            if (AdbPrivilegeController.activePrivilegeChannel() == "none") return false
            if (!AdbPrivilegeController.execPrivilegedShellSync(
                    "am start --display 0 -f 0x10000000 -n $comp",
                    timeoutMs = 4_000L, beforeDispatch = ::stillSelected
                ).ok
            ) return false
        }
        // A successful start request alone does not prove Android put the app on display 0.
        val deadline = SystemClock.elapsedRealtime() + 1_800L
        do {
            if (!ticket.current()) return false
            val main = svc.observedTopAppWindow(Display.DEFAULT_DISPLAY)
            if (main != null && ticket.selection.confirms(
                    svc.handoffWindows(expectedDisplayId), main.windowId, main.packageName == pkg
                ) && ticket.current()
            ) return true
            if (Thread.currentThread().isInterrupted) return false
            SystemClock.sleep(50L)
        } while (SystemClock.elapsedRealtime() < deadline)
        false
    }

    // -------------------------------------------------------------------------
    // Fast Input Injection for Virtual Display (sub-5ms Binder -> input -d -> A11y Gesture)
    // -------------------------------------------------------------------------

    private fun setInputEventDisplayId(event: InputEvent, displayId: Int): Boolean {
        if (!inputReflectionAttempted) {
            synchronized(inputReflectionLock) {
                if (!inputReflectionAttempted) {
                    cachedInputSetDisplayId = runCatching {
                        InputEvent::class.java.getMethod("setDisplayId", Int::class.javaPrimitiveType)
                    }.getOrNull()
                    inputReflectionAttempted = true
                }
            }
        }
        val m = cachedInputSetDisplayId ?: return false
        return runCatching {
            m.invoke(event, displayId)
            true
        }.getOrDefault(false)
    }

    /**
     * Injects a single [InputEvent] directly into `system_server`'s `IInputManager` via
     * `ShizukuBinderWrapper` (< 3ms per event, zero shell process fork, never steals Display 0 focus!).
     */
    private fun injectEventDirectViaShizuku(event: InputEvent, displayId: Int): Boolean {
        if (!AdbPrivilegeController.isShizukuAuthorized() || !AdbPrivilegeController.isShizukuHealthy(forceProbe = false)) {
            return false
        }
        if (!setInputEventDisplayId(event, displayId)) return false
        return runCatching {
            val rawBinder = SystemServiceHelper.getSystemService("input") ?: return@runCatching false
            val wrapped = ShizukuBinderWrapper(rawBinder)
            val stubClass = Class.forName("android.hardware.input.IInputManager\$Stub")
            val asInterface = stubClass.getMethod("asInterface", android.os.IBinder::class.java)
            val iInputManager = asInterface.invoke(null, wrapped) ?: return@runCatching false
            val injectMethod = iInputManager.javaClass.getMethod(
                "injectInputEvent",
                InputEvent::class.java,
                Int::class.javaPrimitiveType
            )
            // mode = 2 (INJECT_INPUT_EVENT_MODE_WAIT_FOR_FINISH)
            (injectMethod.invoke(iInputManager, event, 2) as? Boolean) == true
        }.getOrDefault(false)
    }

    fun injectTap(
        x: Float, y: Float, durationMs: Long = 35L, label: String? = null,
        expectedDisplayId: Int = activeDisplayId(), expectedFrame: FrameTicket? = null
    ): JSONObject {
        val dispId = expectedDisplayId
        val frame = chooseInputFrame(dispId, expectedFrame) ?: return inputFrameError(dispId)
        val cx = x.coerceIn(0f, (currentWidth - 1).coerceAtLeast(1).toFloat())
        val cy = y.coerceIn(0f, (currentHeight - 1).coerceAtLeast(1).toFloat())
        val dur = durationMs.coerceIn(25L, 1800L)

        VirtualDisplayMonitorOverlay.peekInstance()?.showTapFx(
            vx = cx,
            vy = cy,
            vWidth = currentWidth,
            vHeight = currentHeight,
            label = label,
            isLongPress = dur >= 350L,
            durationMs = dur
        )

        // Tier 1: Direct Shizuku IInputManager (< 5ms, zero interference with Display 0!)
        val now = SystemClock.uptimeMillis()
        val down = MotionEvent.obtain(now, now, MotionEvent.ACTION_DOWN, cx, cy, 0).apply {
            source = InputDevice.SOURCE_TOUCHSCREEN
        }
        val directDownOk = try {
            (withDeferredInputFrame(frame) { injectEventDirectViaShizuku(down, dispId) } ?: false)
        } finally {
            down.recycle()
        }
        if (directDownOk) {
            if (dur > 0L) runCatching { Thread.sleep(dur) }
            val upTime = SystemClock.uptimeMillis()
            val up = MotionEvent.obtain(now, upTime, MotionEvent.ACTION_UP, cx, cy, 0).apply {
                source = InputDevice.SOURCE_TOUCHSCREEN
            }
            val directUpOk = try {
                (withCurrentInputFrame(frame) { injectEventDirectViaShizuku(up, dispId) } ?: false)
            } finally {
                up.recycle()
            }
            if (directUpOk) {
                return JSONObject()
                    .put("ok", true)
                    .put("x", cx)
                    .put("y", cy)
                    .put("display", "virtual")
                    .put("displayId", dispId)
                    .put("via", "shizuku_iinput")
            }
            return incompleteVirtualInput(dispId)
        }

        // Tier 2: AccessibilityService GestureDescription.Builder.setDisplayId (API 30+, no Shizuku needed!)
        if (!isInputFrameCurrent(frame)) return inputFrameError(dispId)
        val svc = GrassBagAccessibilityService.current()
        if (svc != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val a11yRes = svc.executeTapGesture(cx, cy, dur, label, displayId = dispId, virtualFrame = frame)
            if (a11yRes.optBoolean("ok", false)) {
                return a11yRes.put("display", "virtual").put("displayId", dispId)
            }
            if (!MainHudPauseGeneration.canRetryGesture(a11yRes.optString("reason"), a11yRes.optBoolean("blocked"))) {
                return incompleteVirtualInput(dispId)
            }
        }

        // Tier 3: Privileged `input -d <id> tap/swipe` (Shizuku Tier-1 Binder / Wireless ADB)
        if (!isInputFrameCurrent(frame)) return inputFrameError(dispId)
        val channel = AdbPrivilegeController.activePrivilegeChannel()
        if (channel != "none") {
            val xi = cx.toInt()
            val yi = cy.toInt()
            val cmd = if (dur >= 350L) "input -d $dispId swipe $xi $yi $xi $yi $dur" else "input -d $dispId tap $xi $yi"
            if (!isInputFrameCurrent(frame)) return inputFrameError(dispId)
            val sh = AdbPrivilegeController.execPrivilegedShellSync(
                cmd, timeoutMs = 4_000L, beforeDispatch = { isDeferredInputCurrent(frame) }
            )
            if (sh.exitCode == MainHudPauseGeneration.FENCED_TRANSPORT_EXIT) return inputFrameError(dispId)
            if (sh.ok) {
                return JSONObject()
                    .put("ok", true)
                    .put("x", cx)
                    .put("y", cy)
                    .put("display", "virtual")
                    .put("displayId", dispId)
                    .put("via", "virtual_$channel")
            }
        }
        return JSONObject().put("ok", false).put("reason", "virtual_tap_failed")
    }

    fun injectSwipe(
        x1: Float, y1: Float, x2: Float, y2: Float, durationMs: Long = 240L,
        expectedDisplayId: Int = activeDisplayId(), expectedFrame: FrameTicket? = null
    ): JSONObject {
        val dispId = expectedDisplayId
        val frame = chooseInputFrame(dispId, expectedFrame) ?: return inputFrameError(dispId)
        val maxW = (currentWidth - 1).coerceAtLeast(1).toFloat()
        val maxH = (currentHeight - 1).coerceAtLeast(1).toFloat()
        val cx1 = x1.coerceIn(0f, maxW)
        val cy1 = y1.coerceIn(0f, maxH)
        val cx2 = x2.coerceIn(0f, maxW)
        val cy2 = y2.coerceIn(0f, maxH)
        val dur = durationMs.coerceIn(80L, 1800L)

        VirtualDisplayMonitorOverlay.peekInstance()?.showSwipeFx(
            x1 = cx1, y1 = cy1, x2 = cx2, y2 = cy2,
            vWidth = currentWidth, vHeight = currentHeight, durationMs = dur
        )

        // Tier 1: Direct Shizuku IInputManager smooth multi-step swipe
        if (AdbPrivilegeController.isShizukuAuthorized() && AdbPrivilegeController.isShizukuHealthy(forceProbe = false)) {
            val downTime = SystemClock.uptimeMillis()
            val steps = (dur / 16L).toInt().coerceIn(5, 24)
            val down = MotionEvent.obtain(downTime, downTime, MotionEvent.ACTION_DOWN, cx1, cy1, 0).apply {
                source = InputDevice.SOURCE_TOUCHSCREEN
            }
            val started = try { (withDeferredInputFrame(frame) { injectEventDirectViaShizuku(down, dispId) } ?: false) } finally { down.recycle() }
            if (started) {
                val stepSleep = (dur / steps).coerceAtLeast(8L)
                for (i in 1..steps) {
                    runCatching { Thread.sleep(stepSleep) }
                    val frac = i.toFloat() / steps.toFloat()
                    val mx = cx1 + (cx2 - cx1) * frac
                    val my = cy1 + (cy2 - cy1) * frac
                    val ev = MotionEvent.obtain(downTime, SystemClock.uptimeMillis(), MotionEvent.ACTION_MOVE, mx, my, 0).apply {
                        source = InputDevice.SOURCE_TOUCHSCREEN
                    }
                    try {
                        val sent = withCurrentInputFrame(frame) { injectEventDirectViaShizuku(ev, dispId) }
                        if (sent != true) return incompleteVirtualInput(dispId)
                    } finally { ev.recycle() }
                }
                val up = MotionEvent.obtain(downTime, SystemClock.uptimeMillis(), MotionEvent.ACTION_UP, cx2, cy2, 0).apply {
                    source = InputDevice.SOURCE_TOUCHSCREEN
                }
                val ended = try { (withCurrentInputFrame(frame) { injectEventDirectViaShizuku(up, dispId) } ?: false) } finally { up.recycle() }
                if (ended) {
                    return JSONObject()
                        .put("ok", true)
                        .put("x1", cx1).put("y1", cy1).put("x2", cx2).put("y2", cy2)
                        .put("display", "virtual")
                        .put("displayId", dispId)
                        .put("via", "shizuku_iinput")
                }
                return incompleteVirtualInput(dispId)
            }
        }

        // Tier 2: AccessibilityService multi-display gesture (API 30+)
        if (!isInputFrameCurrent(frame)) return inputFrameError(dispId)
        val svc = GrassBagAccessibilityService.current()
        if (svc != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val a11yRes = svc.executeSwipeGesture(cx1, cy1, cx2, cy2, dur, displayId = dispId, virtualFrame = frame)
            if (a11yRes.optBoolean("ok", false)) {
                return a11yRes.put("display", "virtual").put("displayId", dispId)
            }
            if (!MainHudPauseGeneration.canRetryGesture(a11yRes.optString("reason"), a11yRes.optBoolean("blocked"))) {
                return incompleteVirtualInput(dispId)
            }
        }

        // Tier 3: `input -d <id> swipe`
        if (!isInputFrameCurrent(frame)) return inputFrameError(dispId)
        val channel = AdbPrivilegeController.activePrivilegeChannel()
        if (channel != "none") {
            val cmd = "input -d $dispId swipe ${cx1.toInt()} ${cy1.toInt()} ${cx2.toInt()} ${cy2.toInt()} $dur"
            if (!isInputFrameCurrent(frame)) return inputFrameError(dispId)
            val sh = AdbPrivilegeController.execPrivilegedShellSync(
                cmd, timeoutMs = 4_500L, beforeDispatch = { isDeferredInputCurrent(frame) }
            )
            if (sh.exitCode == MainHudPauseGeneration.FENCED_TRANSPORT_EXIT) return inputFrameError(dispId)
            if (sh.ok) {
                return JSONObject()
                    .put("ok", true)
                    .put("x1", cx1).put("y1", cy1).put("x2", cx2).put("y2", cy2)
                    .put("display", "virtual")
                    .put("displayId", dispId)
                    .put("via", "virtual_$channel")
            }
        }
        return JSONObject().put("ok", false).put("reason", "virtual_swipe_failed")
    }

    fun injectSystemKey(action: String, expectedDisplayId: Int = activeDisplayId(), expectedFrame: FrameTicket? = null): JSONObject {
        val dispId = expectedDisplayId
        val frame = chooseInputFrame(dispId, expectedFrame) ?: return inputFrameError(dispId)
        val norm = action.lowercase()
        val keyCode = when (norm) {
            "back" -> KeyEvent.KEYCODE_BACK
            "home" -> KeyEvent.KEYCODE_HOME
            "recents" -> KeyEvent.KEYCODE_APP_SWITCH
            "enter" -> KeyEvent.KEYCODE_ENTER
            else -> return JSONObject().put("ok", false).put("reason", "unsupported_virtual_key:$action")
        }

        // Tier 1: Direct Shizuku KeyEvent scoped to `displayId` (never presses Back on user's Display 0!)
        val now = SystemClock.uptimeMillis()
        val kDown = KeyEvent(
            now, now, KeyEvent.ACTION_DOWN, keyCode, 0, 0,
            KeyCharacterMap.VIRTUAL_KEYBOARD, 0, 0, InputDevice.SOURCE_KEYBOARD
        )
        if (withDeferredInputFrame(frame) { injectEventDirectViaShizuku(kDown, dispId) } == true) {
            val kUp = KeyEvent(
                now, SystemClock.uptimeMillis(), KeyEvent.ACTION_UP, keyCode, 0, 0,
                KeyCharacterMap.VIRTUAL_KEYBOARD, 0, 0, InputDevice.SOURCE_KEYBOARD
            )
            if (withCurrentInputFrame(frame) { injectEventDirectViaShizuku(kUp, dispId) } != true) {
                return incompleteVirtualInput(dispId)
            }
            return JSONObject()
                .put("ok", true)
                .put("action", norm)
                .put("display", "virtual")
                .put("displayId", dispId)
                .put("via", "shizuku_iinput")
        }

        // Tier 2: `input -d <id> keyevent <code>`
        if (!isInputFrameCurrent(frame)) return inputFrameError(dispId)
        val channel = AdbPrivilegeController.activePrivilegeChannel()
        if (channel != "none") {
            if (!isInputFrameCurrent(frame)) return inputFrameError(dispId)
            val sh = AdbPrivilegeController.execPrivilegedShellSync(
                "input -d $dispId keyevent $keyCode", timeoutMs = 3_500L, beforeDispatch = { isDeferredInputCurrent(frame) }
            )
            if (sh.exitCode == MainHudPauseGeneration.FENCED_TRANSPORT_EXIT) return inputFrameError(dispId)
            if (sh.ok) {
                return JSONObject()
                    .put("ok", true)
                    .put("action", norm)
                    .put("display", "virtual")
                    .put("displayId", dispId)
                    .put("via", "virtual_$channel")
            }
        }

        return JSONObject()
            .put("ok", false)
            .put("reason", "virtual_key_requires_shizuku_or_adb")
            .put("hint", "在虚拟屏上发送返回/主页键需要 Shizuku 或无线 ADB 通道；可改用点击界面内返回按钮。")
    }

    private data class CaptureSource(
        val surface: Surface,
        val provider: ((Int, Int) -> Bitmap?)?,
        val relay: VirtualDisplayFrameRelay?,
        val dimensions: Pair<Int, Int>,
        val epoch: Long,
        val previewEpoch: Long,
    )

    /** Captures a frame only from the selected, currently verified virtual display. */
    fun captureScreenshotBase64(
        maxWidth: Int = 720,
        quality: Int = 68,
        expectedDisplayId: Int = activeDisplayId()
    ): JSONObject {
        val dispId = expectedDisplayId
        val source = synchronized(lock) {
            if (dispId <= Display.DEFAULT_DISPLAY || activeDisplayId() != dispId) return inactiveError()
            synchronized(lastFrameLock) {
                observeDisplayStateLocked(virtualDisplay?.display)
                val surface = attachedSurface?.takeIf { it.isValid } ?: return noFrameError(dispId)
                CaptureSource(surface, previewBitmapProvider.takeIf { surface === activePreviewSurface },
                    frameRelay, displaySize(), frameEpoch.generation, previewEpoch)
            }
        }
        val (drawW, drawH) = source.dimensions
        val surface = source.surface
        val sourceEpoch = source.epoch
        val provider = source.provider
        fun sameScopeLocked(): Boolean =
            currentDisplayId == dispId && source.previewEpoch == previewEpoch && frameEpoch.generation == sourceEpoch &&
                attachedSurface === surface && surface.isValid && virtualDisplay?.display?.state == Display.STATE_ON
        fun belongsToCurrentSource(): Boolean = synchronized(lastFrameLock) {
            sameScopeLocked() && hasCurrentFrameLocked()
        }
        fun awaitRelayFrame(): Boolean = synchronized(lastFrameLock) {
            if (Looper.myLooper() != Looper.getMainLooper()) {
                // Preserve the existing short window for a post-launch
                // screenshot, but wake on a real frame / cancellation instead
                // of repeatedly querying pixels or waiting a fixed delay.
                val end = SystemClock.uptimeMillis() + 120L
                while (sameScopeLocked() && !hasCurrentFrameLocked()) {
                    val remaining = end - SystemClock.uptimeMillis()
                    if (remaining <= 0L) break
                    try {
                        lastFrameLock.wait(remaining)
                    } catch (_: InterruptedException) {
                        Thread.currentThread().interrupt()
                        return@synchronized false
                    }
                }
            }
            sameScopeLocked() && hasCurrentFrameLocked()
        }
        val targetW = minOf(maxWidth.coerceIn(320, 1080), drawW)
        val targetH = (drawH.toFloat() * targetW / drawW.coerceAtLeast(1)).toInt().coerceAtLeast(1)
        val capturedBmp = if (source.relay != null) {
            if (!awaitRelayFrame()) return noFrameError(dispId)
            source.relay.capture(sourceEpoch, targetW, targetH)
        } else if (provider != null) {
            if (!belongsToCurrentSource()) return noFrameError(dispId)
            capturePreviewBitmap(surface, targetW, targetH) { width, height ->
                if (belongsToCurrentSource()) provider(width, height) else null
            }
        } else {
            // Only the current ImageReader may supply an offscreen frame, never one from an old surface.
            fun copyOffscreenFrame(): Bitmap? = synchronized(lastFrameLock) {
                if (!frameEpoch.matches(sourceEpoch) || attachedSurface !== surface || imageReader?.surface !== surface) return@synchronized null
                val latest = lastFrameBitmap?.takeUnless { it.isRecycled } ?: return@synchronized null
                if (latest.width > targetW) Bitmap.createScaledBitmap(latest, targetW, targetH, true)
                else latest.copy(Bitmap.Config.RGB_565, false)
            }
            copyOffscreenFrame() ?: run {
                if (Looper.myLooper() != Looper.getMainLooper()) SystemClock.sleep(120L)
                copyOffscreenFrame()
            }
        }
        if (activeDisplayId() != dispId) {
            capturedBmp?.recycle()
            return inactiveError()
        }
        if (capturedBmp == null || !belongsToCurrentSource()) {
            capturedBmp?.recycle()
            // Accessibility delegates this display's captures here. Calling it back here loops.
            return noFrameError(dispId)
        }

        return try {
            val w = capturedBmp.width
            val h = capturedBmp.height
            val baos = ByteArrayOutputStream(49152)
            capturedBmp.compress(Bitmap.CompressFormat.JPEG, quality.coerceIn(35, 90), baos)
            if (activeDisplayId() != dispId || !belongsToCurrentSource()) {
                return noFrameError(dispId)
            }
            val bytes = baos.toByteArray()
            val b64 = Base64.encodeToString(bytes, Base64.NO_WRAP)
            val svc = GrassBagAccessibilityService.current()
            val fgPkg = svc?.currentForegroundPackage(dispId)?.takeIf { it.isNotBlank() } ?: lastLaunchedPackage.ifBlank { "unknown" }
            val fgLabel = svc?.resolveAppLabel(fgPkg) ?: lastLaunchedLabel.ifBlank { fgPkg }
            if (activeDisplayId() != dispId) return inactiveError()
            if (!belongsToCurrentSource()) return noFrameError(dispId)
            JSONObject()
                .put("ok", true)
                .put("display", "virtual")
                .put("displayId", dispId)
                .put("package", fgPkg)
                .put("appLabel", fgLabel)
                .put("mimeType", "image/jpeg")
                .put("width", w)
                .put("height", h)
                .put("base64", b64)
        } finally {
            if (!capturedBmp.isRecycled) capturedBmp.recycle()
        }
    }

    private fun capturePreviewBitmap(
        surface: Surface,
        width: Int,
        height: Int,
        provider: (Int, Int) -> Bitmap?
    ): Bitmap? {
        fun read(): Bitmap? =
            if (attachedSurface === surface && surface.isValid) runCatching { provider(width, height) }.getOrNull()
            else null
        if (Looper.myLooper() == Looper.getMainLooper()) return read()
        val ready = CountDownLatch(1)
        val result = AtomicReference<Bitmap?>()
        val expired = AtomicBoolean(false)
        if (!mainHandler.post {
                val bitmap = if (expired.get()) null else read()
                synchronized(result) {
                    if (expired.get()) bitmap?.recycle() else result.set(bitmap)
                }
                ready.countDown()
            }
        ) return null
        val completed = try {
            ready.await(450L, TimeUnit.MILLISECONDS)
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
            false
        }
        return synchronized(result) {
            expired.set(true)
            if (completed) result.getAndSet(null)
            else {
                result.getAndSet(null)?.recycle()
                null
            }
        }
    }

}
