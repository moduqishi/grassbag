package dev.grassbag.grassbag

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
 * Privileged Isolated Android Virtual Display Engine for GrassBag background phone control.
 *
 * Architecture:
 *  - Creates and owns the background [VirtualDisplay] inside a privileged `UID 2000` (`com.android.shell`)
 *    or `UID 0` (`root`) host ([PrivilegedVirtualDisplayClient]) with strict isolation flags:
 *    `PUBLIC | OWN_CONTENT_ONLY | SUPPORTS_TOUCH | DESTROY_CONTENT_ON_REMOVAL | TRUSTED | OWN_FOCUS | STEAL_TOP_FOCUS_DISABLED`
 *    plus `IWindowManager.setDisplayImePolicy(displayId, DISPLAY_IME_POLICY_HIDE)`.
 *  - Renders directly at 60fps zero-copy into GrassBag's [VirtualDisplayFrameRelay] producer [Surface]
 *    over native Android Binder so floating PiP preview and on-demand JPEG capture never stall or flicker.
 *  - Never silently downgrades real app sessions to an untrusted display that could reparent child
 *    Activities onto `Display.DEFAULT_DISPLAY` (main screen) or go black.
 *  - Tracks live top task & multi-activity transitions dynamically via ATMS + Accessibility so in-app
 *    navigation never wedges DSH.
 */
object VirtualDisplayController {
    private const val TAG = "GrassBagVDisp"

    private const val FLAG_PUBLIC = DisplayManager.VIRTUAL_DISPLAY_FLAG_PUBLIC
    private const val FLAG_PRESENTATION = DisplayManager.VIRTUAL_DISPLAY_FLAG_PRESENTATION
    private const val FLAG_OWN_CONTENT_ONLY = DisplayManager.VIRTUAL_DISPLAY_FLAG_OWN_CONTENT_ONLY
    private const val FLAG_DESTROY_CONTENT_ON_REMOVAL = 1 shl 8

    // Synthetic dimensions used exclusively by FirstFrameProductFixtureActivity's Presentation QA test.
    private const val FIXTURE_SYNTHETIC_WIDTH = 480
    private const val FIXTURE_SYNTHETIC_HEIGHT = 800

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

    // Non-null only for the isolated local Presentation QA fixture; production app sessions
    // host the VirtualDisplay inside PrivilegedVirtualDisplayCore (UID 2000 / UID 0).
    @Volatile
    private var virtualDisplay: VirtualDisplay? = null

    @Volatile
    private var hostedDisplay: Display? = null

    @Volatile
    private var isPrivilegedHosted: Boolean = false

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

    // Short-TTL cache for ATMS task inspection so rapid tree/safety checks stay sub-millisecond.
    private val hostTaskCacheLock = Any()
    @Volatile
    private var cachedHostStateAtMs: Long = 0L
    @Volatile
    private var cachedHostStateDisplayId: Int = Display.INVALID_DISPLAY
    @Volatile
    private var cachedHostState: PrivilegedVirtualDisplayClient.DisplayHostState? = null

    private val inputReflectionLock = Any()
    @Volatile
    private var cachedInputSetDisplayId: java.lang.reflect.Method? = null
    @Volatile
    private var inputReflectionAttempted: Boolean = false

    init {
        PrivilegedVirtualDisplayClient.setOnRemoteDiedListener {
            handlePrivilegedHostDisconnected()
        }
    }

    private fun handlePrivilegedHostDisconnected() {
        val lostId = synchronized(lock) {
            if (!isPrivilegedHosted || currentDisplayId <= Display.DEFAULT_DISPLAY) {
                Display.INVALID_DISPLAY
            } else {
                lastError = "特权虚拟屏守护进程已断开，请重新启动虚拟屏"
                releaseDisplayLocked(releaseRemote = false)
            }
        }
        if (lostId > Display.DEFAULT_DISPLAY) {
            mainHandler.post {
                VirtualDisplayMonitorOverlay.peekInstance()?.dismiss(immediate = true, displayId = lostId)
                notifyStateChanged()
            }
        }
    }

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

    private fun resolveLiveDisplayLocked(): Display? {
        val id = currentDisplayId
        if (id <= Display.DEFAULT_DISPLAY || displayLifecycle?.removed == true) return null
        virtualDisplay?.display?.let { d ->
            if (d.displayId == id) return d
        }
        if (isPrivilegedHosted) {
            val dm = lifecycleManager ?: appCtx?.getSystemService(DisplayManager::class.java)
            val resolved = dm?.getDisplay(id) ?: hostedDisplay?.takeIf { it.displayId == id }
            if (resolved != null) {
                hostedDisplay = resolved
                return resolved
            }
        }
        return null
    }

    fun isActive(): Boolean = activeDisplayId() != Display.INVALID_DISPLAY

    fun isTrustedIsolated(): Boolean = synchronized(lock) {
        isPrivilegedHosted && activeDisplayId() != Display.INVALID_DISPLAY
    }

    fun activeDisplayId(): Int = synchronized(lock) {
        val id = currentDisplayId
        if (id > Display.DEFAULT_DISPLAY && displayLifecycle?.removed != true &&
            runCatching { resolveLiveDisplayLocked()?.let { it.displayId == id && it.isValid } == true }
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
        virtualError(
            "virtual_display_start_failed",
            result.error ?: "无法启动受信任隔离虚拟屏。没有切到主屏。"
        ).apply { if (result.error != null) put("detail", result.error) }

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
        val selected = resolveLiveDisplayLocked()
        if (displayId <= Display.DEFAULT_DISPLAY || currentDisplayId != displayId ||
            selected?.displayId != displayId || !selected.isValid
        ) return@synchronized null
        synchronized(lastFrameLock) {
            observeDisplayStateLocked(selected)
            if (selected.state == Display.STATE_ON && hasCurrentFrameLocked()) {
                FrameTicket(displayId, frameEpoch.generation, previewEpoch)
            } else {
                null
            }
        }
    }

    /**
     * Background-worker wait used by [PhoneControlDaemon] so transient preview-surface mounts
     * or in-flight Activity transition frames wake immediately on `lastFrameLock` instead of
     * failing instantaneously with `virtual_frame_not_ready`.
     */
    internal fun awaitInputFrameTicket(displayId: Int, maxWaitMs: Long = 480L): FrameTicket? {
        inputFrameTicket(displayId)?.let { return it }
        if (Looper.myLooper() == Looper.getMainLooper() || maxWaitMs <= 0L) return null
        val deadline = SystemClock.uptimeMillis() + maxWaitMs
        while (SystemClock.uptimeMillis() < deadline) {
            if (activeDisplayId() != displayId) return null
            synchronized(lastFrameLock) {
                if (hasCurrentFrameLocked()) break
                val rem = (deadline - SystemClock.uptimeMillis()).coerceAtLeast(1L)
                try {
                    lastFrameLock.wait(minOf(rem, 60L))
                } catch (_: InterruptedException) {
                    Thread.currentThread().interrupt()
                    return null
                }
            }
            inputFrameTicket(displayId)?.let { return it }
        }
        return inputFrameTicket(displayId)
    }

    private fun hasCurrentFrameLocked(): Boolean {
        if (attachedSurface?.isValid != true || !frameEpoch.ready) return false
        val relay = frameRelay ?: return true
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

    internal fun <T : Any> withCurrentInputFrame(ticket: FrameTicket, submit: () -> T): T? = synchronized(lock) {
        if (isInputFrameCurrent(ticket)) submit() else null
    }

    private fun incompleteVirtualInput(displayId: Int): JSONObject =
        virtualError("virtual_input_incomplete", "未确认虚拟屏完成操作；不会重新发送或切到主屏。", displayId)

    private fun chooseInputFrame(displayId: Int, expected: FrameTicket?): FrameTicket? =
        if (expected == null) awaitInputFrameTicket(displayId, maxWaitMs = 240L)
        else expected.takeIf { it.displayId == displayId && isDeferredInputCurrent(it) }

    fun displaySize(): Pair<Int, Int> = currentWidth to currentHeight

    fun currentAppPackage(): String = lastLaunchedPackage

    fun currentAppLabel(): String = lastLaunchedLabel

    /**
     * Queries the authoritative ATMS top task on [displayId] from the privileged host (with a
     * short 90ms cache unless [force] is true) and dynamically keeps [lastLaunchedPackage] &
     * [VirtualDisplayMonitorOverlay] synchronized when in-app navigation opens another Activity/app
     * inside the virtual display.
     */
    internal fun queryHostDisplayState(
        displayId: Int = activeDisplayId(),
        force: Boolean = false
    ): PrivilegedVirtualDisplayClient.DisplayHostState? {
        if (displayId <= Display.DEFAULT_DISPLAY || !isPrivilegedHosted || activeDisplayId() != displayId) {
            return null
        }
        val now = SystemClock.elapsedRealtime()
        if (!force && cachedHostStateDisplayId == displayId && (now - cachedHostStateAtMs) < 90L) {
            cachedHostState?.let { return it }
        }
        val fresh = PrivilegedVirtualDisplayClient.queryDisplayState(displayId) ?: return null
        synchronized(hostTaskCacheLock) {
            cachedHostStateDisplayId = displayId
            cachedHostStateAtMs = now
            cachedHostState = fresh
        }
        val topPkg = fresh.topPackage?.takeIf { it.isNotBlank() && it != appCtx?.packageName }
        if (topPkg != null && topPkg != lastLaunchedPackage) {
            syncObservedForegroundApp(displayId, topPkg)
        }
        return fresh
    }

    internal fun queryTopPackage(displayId: Int = activeDisplayId()): String? =
        queryHostDisplayState(displayId, force = false)?.topPackage?.takeIf { it.isNotBlank() }

    internal fun queryVisiblePackages(displayId: Int = activeDisplayId()): List<String> =
        queryHostDisplayState(displayId, force = false)?.allPackages.orEmpty()

    internal fun syncObservedForegroundApp(displayId: Int, pkg: String) {
        if (pkg.isBlank() || pkg == appCtx?.packageName) return
        val ctx = appCtx ?: return
        val resolvedLabel = GrassBagAccessibilityService.current()?.resolveAppLabel(pkg)
            ?: runCatching {
                val pm = ctx.packageManager
                pm.getApplicationLabel(pm.getApplicationInfo(pkg, 0)).toString()
            }.getOrNull()?.takeIf { it.isNotBlank() }
            ?: pkg
        var changed = false
        synchronized(lock) {
            if (currentDisplayId == displayId && lastLaunchedPackage != pkg) {
                lastLaunchedPackage = pkg
                lastLaunchedLabel = resolvedLabel
                recordDisplayEventOwnerLocked()
                changed = true
            }
        }
        if (changed) {
            VirtualDisplayMonitorOverlay.peekInstance()?.updateStatus(
                actionLabel = "当前应用：$resolvedLabel",
                appLabel = resolvedLabel,
                incrementStep = false
            )
            notifyStateChanged()
        }
    }

    private data class DisplayEventOwner(val enabled: Boolean, val displayId: Int, val appLabel: String)

    @Volatile
    private var displayEventOwner = DisplayEventOwner(SafetyGate.isVirtualDisplayEnabled(), Display.INVALID_DISPLAY, "")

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
        val owned = synchronized(lock) {
            val id = activeDisplayId()
            mapOf(
                "active" to (id != Display.INVALID_DISPLAY),
                "enabled" to SafetyGate.isVirtualDisplayEnabled(),
                "trustedIsolated" to (isPrivilegedHosted && id != Display.INVALID_DISPLAY),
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
        val targetW = 720
        val aspect = (physH.toFloat() / physW.toFloat()).coerceIn(1.75f, 2.35f)
        val targetH = (((targetW * aspect).toInt() + 7) / 8) * 8
        val dpi = 320
        return Triple(targetW, targetH, dpi)
    }

    /**
     * Ensures an isolated background VirtualDisplay is running (creating it via the privileged
     * `UID 2000`/`UID 0` host so `TRUSTED | OWN_FOCUS | STEAL_TOP_FOCUS_DISABLED` are active)
     * and optionally shows the Liquid Glass floating monitor window.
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

        val isSyntheticFixtureRequest =
            !showMonitor && width == FIXTURE_SYNTHETIC_WIDTH && height == FIXTURE_SYNTHETIC_HEIGHT

        synchronized(lock) {
            if (isActive() && (isPrivilegedHosted || isSyntheticFixtureRequest)) {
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
            if (virtualDisplay != null || isPrivilegedHosted || currentDisplayId != Display.INVALID_DISPLAY) {
                releaseDisplayLocked(releaseRemote = true)
            }
        }

        val (defW, defH, defDpi) = computeAspectMatchedDimensions(ctx)
        val w = (width ?: defW).coerceIn(480, 1080) and 0x7FFFFFF8
        val h = (height ?: defH).coerceIn(800, 2400) and 0x7FFFFFF8
        val dpi = (densityDpi ?: defDpi).coerceIn(160, 480)

        val dm = ctx.getSystemService(Context.DISPLAY_SERVICE) as? DisplayManager
            ?: return StartResult(false, Display.INVALID_DISPLAY, 0, 0, 0, "error", "display_manager_unavailable")

        val relay = VirtualDisplayFrameRelay.create(w, h) { engine, timestamp ->
            synchronized(lastFrameLock) {
                if (frameRelay !== engine || attachedSurface !== engine.producer) return@synchronized null
                observeDisplayStateLocked(resolveLiveDisplayLocked())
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

        // 1. Primary Production Path: Privileged Shell/Root Trusted VirtualDisplay Host.
        //    (Skipped ONLY when running FirstFrameProductFixtureActivity's synthetic Presentation test
        //    without any privileged channel, because FirstFrameProductFixtureActivity reflects on
        //    `VirtualDisplayController.virtualDisplay` to call `ourDisplay.surface = null`).
        val usePrivileged = !isSyntheticFixtureRequest
        if (usePrivileged) {
            val privOutcome = PrivilegedVirtualDisplayClient.createTrustedDisplay(
                context = ctx,
                width = w,
                height = h,
                densityDpi = dpi,
                producerSurface = targetSurface
            )
            if (!privOutcome.ok || privOutcome.displayId <= Display.DEFAULT_DISPLAY) {
                runCatching { relay?.close() }
                runCatching { reader?.close() }
                runCatching { thread?.quitSafely() }
                val errMsg = privOutcome.error ?: "无法创建受信任隔离虚拟屏，请检查 Shizuku 或无线调试连接"
                lastError = errMsg
                return StartResult(false, Display.INVALID_DISPLAY, 0, 0, 0, privOutcome.channelTier, errMsg)
            }

            val dispId = privOutcome.displayId
            val resolvedDisp = waitForPublicDisplayRegistration(dm, dispId, timeoutMs = 1_200L)
            if (resolvedDisp == null || !resolvedDisp.isValid) {
                PrivilegedVirtualDisplayClient.releaseDisplay(destroyDaemon = false)
                runCatching { relay?.close() }
                runCatching { reader?.close() }
                runCatching { thread?.quitSafely() }
                lastError = "系统未向应用公开虚拟屏幕实例（id=$dispId）"
                return StartResult(false, Display.INVALID_DISPLAY, 0, 0, 0, "failed", lastError)
            }

            val result = synchronized(lock) {
                virtualDisplay = null
                hostedDisplay = resolvedDisp
                isPrivilegedHosted = true
                currentDisplayId = dispId
                synchronized(lastFrameLock) {
                    displayLifecycle = lifecycle
                    imageReader = reader
                    frameRelay = relay
                    attachedSurface = targetSurface
                    frameEpoch.setPaused(false)
                    observeDisplayStateLocked(resolvedDisp)
                    relay?.setProducerEpoch(frameEpoch.generation.takeUnless { lifecycle.effectivePaused })
                }
                recordDisplayEventOwnerLocked()
                watchDisplayState(dm, lifecycle, dispId, handler)
                readerThread = thread
                readerHandler = handler.takeIf { reader != null }
                currentWidth = w
                currentHeight = h
                currentDensityDpi = dpi
                currentTier = privOutcome.channelTier
                lastError = null
                Log.i(
                    TAG,
                    "Privileged Trusted VirtualDisplay active: id=$dispId ${w}x${h}@${dpi}dpi " +
                        "tier=${privOutcome.channelTier} uid=${privOutcome.hostUid} imeHidden=${privOutcome.imeHidden}"
                )
                StartResult(true, dispId, w, h, dpi, privOutcome.channelTier)
            }

            if (showMonitor) {
                VirtualDisplayMonitorOverlay.getInstance(ctx).show(
                    width = result.width,
                    height = result.height,
                    displayId = result.displayId
                )
            }
            notifyStateChanged()
            return result
        }

        // 2. Isolated Synthetic QA Presentation Fixture Path (480x800 Presentation-only, never launches external apps).
        val callback = object : VirtualDisplay.Callback() {
            override fun onPaused() = updateProducerLifecycle(lifecycle, paused = true)
            override fun onResumed() = updateProducerLifecycle(lifecycle, paused = false)
            override fun onStopped() = updateProducerLifecycle(lifecycle, paused = true)
        }
        val vd = runCatching {
            dm.createVirtualDisplay(
                "GrassBagFixturePresentation",
                w,
                h,
                dpi,
                targetSurface,
                FLAG_PUBLIC or FLAG_PRESENTATION or FLAG_OWN_CONTENT_ONLY or FLAG_DESTROY_CONTENT_ON_REMOVAL,
                callback,
                handler
            )
        }.getOrElse { err ->
            lastError = "${err.javaClass.simpleName}: ${err.message}"
            null
        }
        val dispId = runCatching { vd?.display?.takeIf { it.isValid }?.displayId ?: Display.INVALID_DISPLAY }
            .getOrDefault(Display.INVALID_DISPLAY)
        if (vd == null || dispId <= Display.DEFAULT_DISPLAY) {
            runCatching { vd?.release() }
            runCatching { relay?.close() }
            runCatching { reader?.close() }
            runCatching { thread?.quitSafely() }
            return StartResult(false, Display.INVALID_DISPLAY, 0, 0, 0, "failed", lastError ?: "fixture_create_failed")
        }

        val started = synchronized(lock) {
            virtualDisplay = vd
            hostedDisplay = vd.display
            isPrivilegedHosted = false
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
            currentTier = "fixture_presentation_only"
            lastError = null
            StartResult(true, dispId, w, h, dpi, currentTier)
        }
        notifyStateChanged()
        return started
    }

    private fun waitForPublicDisplayRegistration(
        dm: DisplayManager,
        displayId: Int,
        timeoutMs: Long
    ): Display? {
        val deadline = SystemClock.uptimeMillis() + timeoutMs
        while (true) {
            val d = dm.getDisplay(displayId)
            if (d != null && d.isValid) return d
            if (SystemClock.uptimeMillis() >= deadline) return d
            runCatching { Thread.sleep(25L) }
        }
    }

    private fun createFrameReader(w: Int, h: Int, handler: Handler): ImageReader {
        val reader = ImageReader.newInstance(w, h, PixelFormat.RGBA_8888, 2)
        reader.setOnImageAvailableListener({ r ->
            val img = runCatching { r.acquireLatestImage() }.getOrNull() ?: return@setOnImageAvailableListener
            try {
                val sourceEpoch = synchronized(lastFrameLock) {
                    if (imageReader !== r || attachedSurface !== r.surface) return@synchronized null
                    observeDisplayStateLocked(resolveLiveDisplayLocked())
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
                        lastFrameLock.notifyAll()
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
                lastFrameLock.notifyAll()
            }
        }
        true
    }

    internal fun notePreviewFrame(displayId: Int, surface: Surface, timestampNanos: Long): Boolean =
        synchronized(lastFrameLock) {
            if (displayId <= Display.DEFAULT_DISPLAY || currentDisplayId != displayId ||
                activePreviewSurface !== surface || !surface.isValid
            ) return@synchronized false
            observeDisplayStateLocked(resolveLiveDisplayLocked())
            if (frameRelay != null) {
                return@synchronized hasCurrentFrameLocked()
            }
            if (attachedSurface !== surface) return@synchronized false
            frameEpoch.publish(timestampNanos).also { if (it) lastFrameLock.notifyAll() }
        }

    fun detachPreviewSurface(surface: Surface) {
        synchronized(lock) {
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
                lastFrameLock.notifyAll()
            }
            runCatching { retired?.close() }
        }
    }

    private fun selectSurfaceLocked(surface: Surface?): Boolean {
        if (!isActive() || surface?.isValid != true) return false
        if (attachedSurface === surface) return true
        synchronized(lastFrameLock) {
            val updated = if (isPrivilegedHosted) {
                PrivilegedVirtualDisplayClient.setSurface(currentDisplayId, surface)
            } else {
                val vd = virtualDisplay ?: return false
                runCatching { vd.surface = surface }.isSuccess
            }
            if (!updated) return false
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
                    if (displayLifecycle === lifecycle) observeDisplayStateLocked(resolveLiveDisplayLocked())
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
            observeDisplayStateLocked(resolveLiveDisplayLocked())
        }
    }

    private fun observeDisplayStateLocked(display: Display?) {
        val lifecycle = displayLifecycle ?: return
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

    private fun releaseDisplayLocked(releaseRemote: Boolean = true): Int {
        val prevId = currentDisplayId
        val wasPrivHosted = isPrivilegedHosted
        currentDisplayId = Display.INVALID_DISPLAY
        isPrivilegedHosted = false
        hostedDisplay = null
        displayLifecycle = null
        synchronized(hostTaskCacheLock) {
            cachedHostStateDisplayId = Display.INVALID_DISPLAY
            cachedHostStateAtMs = 0L
            cachedHostState = null
        }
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
        if (wasPrivHosted && releaseRemote) {
            runCatching { PrivilegedVirtualDisplayClient.releaseDisplay(destroyDaemon = false) }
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
        val stoppedId = synchronized(lock) { releaseDisplayLocked(releaseRemote = true) }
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
            observeDisplayStateLocked(resolveLiveDisplayLocked())
            if (lifecycle.effectivePaused) null
            else LaunchProducer(lifecycle, surface, frameEpoch.generation)
        }
    }

    private fun launchContextChanged(displayId: Int): JSONObject = virtualError(
        "virtual_launch_context_changed",
        "虚拟屏画面或操作归属已切换。未重复打开，也没有改到主屏；请重新选择目标。",
        displayId
    )

    /**
     * Launches an app or URL inside the privileged isolated virtual display and confirms a live
     * task + rendered frame on that display. Never falls back to `Display.DEFAULT_DISPLAY`.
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
        if (!isTrustedIsolated()) {
            return virtualError(
                "virtual_privilege_required",
                "虚拟屏未处于受信任隔离模式（需要 Shizuku 或无线调试授权），为防止应用跳到主屏已拦截本次启动。",
                displayId
            )
        }
        if (!ctx.packageManager.hasSystemFeature(PackageManager.FEATURE_ACTIVITIES_ON_SECONDARY_DISPLAYS)) {
            return virtualError("virtual_secondary_activities_unsupported", "设备不支持在第二块屏幕打开应用；未切到主屏。", displayId)
        }

        val svc = GrassBagAccessibilityService.current() ?: return virtualError(
            "virtual_launch_verification_unavailable", "无障碍服务尚未连接，无法验证应用打开在哪块屏；未发起打开。", displayId
        )
        fun stillSelected() = GrassBagAccessibilityService.current() === svc && canCommit()
        if (!stillSelected()) return launchContextChanged(displayId)

        val beforeHostState = queryHostDisplayState(displayId, force = true)
        val beforeVirtual = svc.observedTopAppWindow(displayId)
        if (!isUrl && (beforeVirtual?.packageName == expectedPackage || beforeHostState?.topPackage == expectedPackage)) {
            if (!stillSelected()) return launchContextChanged(displayId)
            awaitFirstFrameAfterLaunch(displayId, timeoutMs = 450L)
            return recordConfirmedLaunch(
                ctx, displayId, expectedPackage, appLabel, opened,
                isUrl, via = "virtual_observed", alreadyVisible = true
            )
        }

        val beforeMainA11y = svc.observedTopAppWindow(Display.DEFAULT_DISPLAY)
        val beforeMainAtms = beforeHostState?.mainTopPackage
        val beforeWindowChange = svc.lastWindowStateChangeAt(displayId, expectedPackage)
        val component = intent.resolveActivity(ctx.packageManager)?.takeIf { it.packageName == expectedPackage }
            ?: intent.component

        if (!stillSelected()) return launchContextChanged(displayId)

        val hostLaunch = PrivilegedVirtualDisplayClient.launchOnDisplay(
            displayId = displayId,
            targetPackage = expectedPackage,
            component = component,
            uri = intent.data.takeIf { isUrl },
            isUrl = isUrl
        ) ?: return virtualError(
            "virtual_launch_channel_unavailable",
            "特权虚拟屏守护进程通信中断；没有切到主屏，请重新启动虚拟屏。",
            displayId
        )

        if (!hostLaunch.getBoolean(PrivDispProto.KEY_OK, false)) {
            val errCode = hostLaunch.getString(PrivDispProto.KEY_ERROR).orEmpty()
            val detail = hostLaunch.getString(PrivDispProto.KEY_DETAIL).orEmpty()
            return virtualError(
                "virtual_launch_not_allowed",
                "系统未允许在隔离虚拟屏启动应用（$errCode${if (detail.isNotEmpty()) ": $detail" else ""}）；没有切到主屏。",
                displayId
            )
        }

        val via = hostLaunch.getString(PrivDispProto.KEY_VIA) ?: "privileged_pending_intent"

        // Allow up to 4.0s for heavy cold-start apps (e.g. Taobao / Meituan / WeChat / Bilibili),
        // verifying against BOTH Accessibility windows AND authoritative ATMS display root tasks!
        val deadline = SystemClock.elapsedRealtime() + 4_000L
        do {
            if (activeDisplayId() != displayId) return inactiveError()
            if (GrassBagAccessibilityService.current() !== svc) break

            val hostState = queryHostDisplayState(displayId, force = true)
            val mainA11y = svc.observedTopAppWindow(Display.DEFAULT_DISPLAY)
            val jumpedToMainA11y = mainA11y?.packageName == expectedPackage && mainA11y != beforeMainA11y
            val jumpedToMainAtms = hostState?.mainTopPackage == expectedPackage &&
                beforeMainAtms != expectedPackage &&
                hostState.topPackage != expectedPackage
            if (jumpedToMainA11y || jumpedToMainAtms) {
                return virtualError("virtual_launch_wrong_display", "Android 将应用显示在主屏，未在虚拟屏继续操作。", displayId)
            }

            val shownA11y = svc.observedTopAppWindow(displayId)
            val a11yConfirmed = shownA11y?.packageName == expectedPackage &&
                (!isUrl || shownA11y != beforeVirtual || svc.lastWindowStateChangeAt(displayId, expectedPackage) > beforeWindowChange)
            val atmsTop = hostState?.topPackage
            val atmsConfirmed = !atmsTop.isNullOrBlank() && (
                atmsTop == expectedPackage ||
                    // Handle apps that immediately pop a permission controller or internal trampoline on the virtual display:
                    (hostState.taskCount > 0 && atmsTop != beforeHostState?.topPackage && atmsTop != ctx.packageName)
                )

            if (a11yConfirmed || atmsConfirmed) {
                val confirmedPkg = shownA11y?.packageName ?: atmsTop ?: expectedPackage
                val confirmedLabel = if (confirmedPkg == expectedPackage) {
                    appLabel
                } else {
                    svc.resolveAppLabel(confirmedPkg) ?: appLabel
                }
                awaitFirstFrameAfterLaunch(displayId, timeoutMs = 850L)
                return recordConfirmedLaunch(ctx, displayId, confirmedPkg, confirmedLabel, opened, isUrl, via = via)
            }

            if (Thread.currentThread().isInterrupted) break
            SystemClock.sleep(55L)
        } while (SystemClock.elapsedRealtime() < deadline)

        return virtualError(
            "virtual_launch_unconfirmed",
            "未能在指定虚拟屏确认应用窗口。请先检查虚拟屏；GrassBag 不会自动重试或切到主屏。",
            displayId
        )
    }

    private fun awaitFirstFrameAfterLaunch(displayId: Int, timeoutMs: Long) {
        if (Looper.myLooper() == Looper.getMainLooper()) return
        val deadline = SystemClock.uptimeMillis() + timeoutMs
        synchronized(lastFrameLock) {
            while (currentDisplayId == displayId && !hasCurrentFrameLocked()) {
                val rem = deadline - SystemClock.uptimeMillis()
                if (rem <= 0L) break
                try {
                    lastFrameLock.wait(minOf(rem, 60L))
                } catch (_: InterruptedException) {
                    Thread.currentThread().interrupt()
                    break
                }
            }
        }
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
        val service: GrassBagAccessibilityService,
        val frame: FrameTicket,
        val selection: VirtualAppHandoff,
        val ownsUi: () -> Boolean
    ) {
        fun current() = service === GrassBagAccessibilityService.current() && ownsUi() &&
            !SafetyGate.isEmergencyStopped() && isDeferredInputCurrent(frame)
    }

    /** Called at the UI boundary, never after queueing or waiting for the launch lock. */
    internal fun captureUiHandoff(
        displayId: Int = activeDisplayId(),
        ownsUi: () -> Boolean
    ): UiHandoff? {
        val at = SystemClock.elapsedRealtime()
        val svc = GrassBagAccessibilityService.current() ?: return null
        val frame = inputFrameTicket(displayId) ?: return null
        val selection = VirtualAppHandoff.select(svc.handoffWindows(displayId), at) ?: return null
        return UiHandoff(svc, frame, selection, ownsUi).takeIf { it.current() }
    }

    /** Explicit native UI handoff ("切回主屏"). Never called by daemon tools. */
    internal fun handoffCurrentVirtualAppToMainFromUi(
        context: Context,
        ticket: UiHandoff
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
        if (!stillSelected()) return false
        val submitted = synchronized(lock) {
            if (!ticket.current()) return false
            runCatching { svc.startActivity(intent, opts) }
        }
        if (submitted.isFailure) {
            if (submitted.exceptionOrNull() !is SecurityException || !stillSelected()) return false
            val comp = intent.component?.flattenToShortString() ?: return false
            if (AdbPrivilegeController.activePrivilegeChannel() == "none") return false
            if (!AdbPrivilegeController.execPrivilegedShellSync(
                    "am start --display 0 -f 0x10000000 -n $comp",
                    timeoutMs = 4_000L,
                    beforeDispatch = ::stillSelected
                ).ok
            ) return false
        }
        val deadline = SystemClock.elapsedRealtime() + 2_200L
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
    // Privileged Sub-3ms Input Injection (PrivilegedHost -> Shizuku IInput -> A11y -> Shell)
    // -------------------------------------------------------------------------

    /**
     * Real-time 1:1 streaming touch injection for user interactive Takeover ("接管") inside
     * [VirtualDisplayMonitorOverlay]. Runs directly over Binder into `UID 2000` `InputManager`.
     */
    internal fun injectLiveTouchMotion(
        action: Int,
        x: Float,
        y: Float,
        downTime: Long,
        eventTime: Long,
        expectedDisplayId: Int = activeDisplayId()
    ): Boolean {
        if (expectedDisplayId <= Display.DEFAULT_DISPLAY || activeDisplayId() != expectedDisplayId) return false
        val cx = x.coerceIn(0f, (currentWidth - 1).coerceAtLeast(1).toFloat())
        val cy = y.coerceIn(0f, (currentHeight - 1).coerceAtLeast(1).toFloat())
        if (isPrivilegedHosted && PrivilegedVirtualDisplayClient.isConnected()) {
            if (PrivilegedVirtualDisplayClient.injectMotionEvent(expectedDisplayId, action, cx, cy, downTime, eventTime)) {
                return true
            }
        }
        val ev = MotionEvent.obtain(downTime, eventTime, action, cx, cy, 0).apply {
            source = InputDevice.SOURCE_TOUCHSCREEN
        }
        return try {
            injectEventDirectViaShizuku(ev, expectedDisplayId)
        } finally {
            ev.recycle()
        }
    }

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
            (injectMethod.invoke(iInputManager, event, 2) as? Boolean) == true
        }.getOrDefault(false)
    }

    fun injectTap(
        x: Float,
        y: Float,
        durationMs: Long = 45L,
        label: String? = null,
        expectedDisplayId: Int = activeDisplayId(),
        expectedFrame: FrameTicket? = null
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

        // Tier 0: Direct Binder call into our PrivilegedVirtualDisplayHost (works for BOTH Shizuku & Wireless ADB!)
        if (isPrivilegedHosted && PrivilegedVirtualDisplayClient.isConnected()) {
            val allowed = withDeferredInputFrame(frame) { true } == true
            if (!allowed) return inputFrameError(dispId)
            if (PrivilegedVirtualDisplayClient.injectTap(dispId, cx, cy, dur)) {
                queryHostDisplayState(dispId, force = true)
                return JSONObject()
                    .put("ok", true)
                    .put("x", cx)
                    .put("y", cy)
                    .put("display", "virtual")
                    .put("displayId", dispId)
                    .put("via", "privileged_host_input")
            }
        }

        // Tier 1: Direct Shizuku IInputManager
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

        // Tier 2: AccessibilityService multi-display gesture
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

        // Tier 3: Privileged `input -d <id>`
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
        x1: Float,
        y1: Float,
        x2: Float,
        y2: Float,
        durationMs: Long = 240L,
        expectedDisplayId: Int = activeDisplayId(),
        expectedFrame: FrameTicket? = null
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

        // Tier 0: Direct Binder call into PrivilegedVirtualDisplayHost
        if (isPrivilegedHosted && PrivilegedVirtualDisplayClient.isConnected()) {
            val allowed = withDeferredInputFrame(frame) { true } == true
            if (!allowed) return inputFrameError(dispId)
            if (PrivilegedVirtualDisplayClient.injectSwipe(dispId, cx1, cy1, cx2, cy2, dur)) {
                queryHostDisplayState(dispId, force = true)
                return JSONObject()
                    .put("ok", true)
                    .put("x1", cx1).put("y1", cy1).put("x2", cx2).put("y2", cy2)
                    .put("display", "virtual")
                    .put("displayId", dispId)
                    .put("via", "privileged_host_input")
            }
        }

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
                    } finally {
                        ev.recycle()
                    }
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

        // Tier 2: AccessibilityService multi-display gesture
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

    fun injectSystemKey(
        action: String,
        expectedDisplayId: Int = activeDisplayId(),
        expectedFrame: FrameTicket? = null
    ): JSONObject {
        val dispId = expectedDisplayId
        val frame = chooseInputFrame(dispId, expectedFrame) ?: return inputFrameError(dispId)
        val norm = action.lowercase()
        val keyCode = when (norm) {
            "back" -> KeyEvent.KEYCODE_BACK
            "home" -> KeyEvent.KEYCODE_HOME
            "recents" -> KeyEvent.KEYCODE_APP_SWITCH
            "enter" -> KeyEvent.KEYCODE_ENTER
            "delete", "backspace" -> KeyEvent.KEYCODE_DEL
            else -> return JSONObject().put("ok", false).put("reason", "unsupported_virtual_key:$action")
        }

        // Tier 0: Direct Binder call into PrivilegedVirtualDisplayHost
        if (isPrivilegedHosted && PrivilegedVirtualDisplayClient.isConnected()) {
            val allowed = withDeferredInputFrame(frame) { true } == true
            if (!allowed) return inputFrameError(dispId)
            if (PrivilegedVirtualDisplayClient.injectKey(dispId, keyCode)) {
                queryHostDisplayState(dispId, force = true)
                return JSONObject()
                    .put("ok", true)
                    .put("action", norm)
                    .put("display", "virtual")
                    .put("displayId", dispId)
                    .put("via", "privileged_host_input")
            }
        }

        // Tier 1: Direct Shizuku KeyEvent scoped to `displayId`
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
                "input -d $dispId keyevent $keyCode",
                timeoutMs = 3_500L,
                beforeDispatch = { isDeferredInputCurrent(frame) }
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
                observeDisplayStateLocked(resolveLiveDisplayLocked())
                val surface = attachedSurface?.takeIf { it.isValid } ?: return noFrameError(dispId)
                CaptureSource(
                    surface,
                    previewBitmapProvider.takeIf { surface === activePreviewSurface },
                    frameRelay,
                    displaySize(),
                    frameEpoch.generation,
                    previewEpoch
                )
            }
        }
        val (drawW, drawH) = source.dimensions
        val surface = source.surface
        val sourceEpoch = source.epoch
        val provider = source.provider
        fun sameScopeLocked(): Boolean =
            currentDisplayId == dispId && source.previewEpoch == previewEpoch && frameEpoch.generation == sourceEpoch &&
                attachedSurface === surface && surface.isValid && resolveLiveDisplayLocked()?.state == Display.STATE_ON
        fun belongsToCurrentSource(): Boolean = synchronized(lastFrameLock) {
            sameScopeLocked() && hasCurrentFrameLocked()
        }
        fun awaitRelayFrame(): Boolean = synchronized(lastFrameLock) {
            if (Looper.myLooper() != Looper.getMainLooper()) {
                val end = SystemClock.uptimeMillis() + 260L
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
            val fgPkg = svc?.currentForegroundPackage(dispId)?.takeIf { it.isNotBlank() }
                ?: queryTopPackage(dispId)
                ?: lastLaunchedPackage.ifBlank { "unknown" }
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
