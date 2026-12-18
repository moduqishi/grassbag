package dev.grassbag.grassbag

import android.animation.Animator
import android.animation.AnimatorListenerAdapter
import android.animation.ValueAnimator
import android.annotation.SuppressLint
import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.DashPathEffect
import android.graphics.LinearGradient
import android.graphics.Outline
import android.graphics.Paint
import android.graphics.Path
import android.graphics.PixelFormat
import android.graphics.Rect
import android.graphics.RectF
import android.graphics.Shader
import android.graphics.SurfaceTexture
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.provider.Settings
import android.text.TextUtils
import android.util.TypedValue
import android.view.Choreographer
import android.view.Display
import android.view.Gravity
import android.view.MotionEvent
import android.view.ScaleGestureDetector
import android.view.Surface
import android.view.TextureView
import android.view.VelocityTracker
import android.view.View
import android.view.ViewConfiguration
import android.view.ViewOutlineProvider
import android.view.WindowInsets
import android.view.WindowManager
import android.view.animation.DecelerateInterpolator
import android.view.animation.OvershootInterpolator
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView
import androidx.core.graphics.ColorUtils
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import kotlin.math.hypot
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * GrassBag Liquid Glass Virtual Screen Mini-Phone PiP & Edge Capsule Overlay.
 *
 * Unified Design & Stability Architecture:
 *  - Shares [LiquidGlassOverlayKit] 135° directional paraxial glass optics, self-contained
 *    translucent glass plates (zero window-level blur), concentric geometry, and semantic status tokens with
 *    [PhoneOverlayController].
 *  - Keeps its live [TextureView] mounted continuously across dock/undock and resize transitions,
 *    eliminating black-frame flashes and `previewEpoch` churn during active agent steps.
 *  - Single-row concentric bottom control rail (never wraps into double rows):
 *     * **Watch Mode (`监看`)**: `[ ⏸/▶ ]` · `[ 👆 接管 ]` · `[ ↗ 主屏 ]` · `[ ■ 停止 ]`
 *     * **Takeover Mode (`接管中`)**: 1:1 streaming `MotionEvent` touch inside the viewport +
 *       dedicated virtual navigation rail `[ ‹ 返回 ]` · `[ ⌂ 主页 ]` · `[ ✓ 退出 ]` · `[ ↗ ]` · `[ ■ ]`.
 *  - Edge-Docked Liquid Glass Capsule coordinates its vertical slot with [PhoneOverlayController]'s
 *    docked Orb via [LiquidGlassOverlayKit.EdgeSlotRegistry] so the two controls never overlap,
 *    and supports **1-second press-and-hold Emergency Stop**.
 */
class VirtualDisplayMonitorOverlay private constructor(private val appContext: Context) {

    enum class DisplayMode {
        MONITOR,
        DOCKED_RIGHT,
        DOCKED_LEFT
    }

    enum class SizeTier(val viewportWidthDp: Float) {
        COMPACT(158f),
        STANDARD(204f),
        LARGE(268f);

        fun next(): SizeTier = when (this) {
            COMPACT -> STANDARD
            STANDARD -> LARGE
            LARGE -> COMPACT
        }
    }

    companion object {
        private const val PREFS_MONITOR = "gb_virtual_monitor_prefs_v2"
        private const val KEY_MON_X = "monitor_x"
        private const val KEY_MON_Y = "monitor_y"
        private const val KEY_DOCK_SIDE = "dock_side"
        private const val KEY_DOCK_Y = "dock_y"
        private const val KEY_SIZE_TIER = "size_tier"

        private const val OUTER_RADIUS_DP = 24f
        private const val BEZEL_PAD_DP = 6f
        private const val INNER_VIEWPORT_RADIUS_DP = 18f // Concentric: 24dp - 6dp = 18dp
        private const val HEADER_HEIGHT_DP = 36f
        private const val BOTTOM_BAR_HEIGHT_DP = 44f
        private const val DOCK_HEIGHT_DP = 44f
        private const val SCREEN_MARGIN_DP = 10f
        private const val DOCK_IDLE_TUCK_MS = 3_500L

        @Volatile
        private var instance: VirtualDisplayMonitorOverlay? = null

        fun getInstance(context: Context): VirtualDisplayMonitorOverlay =
            instance ?: synchronized(this) {
                instance ?: VirtualDisplayMonitorOverlay(context.applicationContext).also { instance = it }
            }

        fun peekInstance(): VirtualDisplayMonitorOverlay? = instance
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private val touchExecutor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "gb-vdisp-live-touch").apply { isDaemon = true }
    }

    private class PreviewSurface(val texture: SurfaceTexture, val surface: Surface) {
        private var released = false
        fun release(detachFromController: Boolean = true) {
            if (released) return
            released = true
            if (detachFromController) VirtualDisplayController.detachPreviewSurface(surface)
            runCatching { surface.release() }
        }
    }

    @Volatile
    private var container: LiquidGlassOverlayKit.LiquidGlassSurfaceView? = null
    private var layoutParams: WindowManager.LayoutParams? = null
    private var attachedWm: WindowManager? = null
    private var palette: LiquidGlassOverlayKit.GlassPalette = LiquidGlassOverlayKit.readPalette(appContext)

    // Persistent child hierarchy (never destroyed on dock/undock!)
    private var miniPhoneColumn: LinearLayout? = null
    private var headerMedallion: LiquidGlassOverlayKit.StateMedallionView? = null
    private var headerTitleText: TextView? = null
    private var headerZoomBtn: LiquidGlassOverlayKit.ConcentricDiscButton? = null
    private var headerDockBtn: LiquidGlassOverlayKit.ConcentricDiscButton? = null
    private var headerCloseBtn: LiquidGlassOverlayKit.ConcentricDiscButton? = null

    private var viewportContainer: FrameLayout? = null
    private var textureView: TextureView? = null
    private var ownedSurface: PreviewSurface? = null
    private var fxOverlay: VirtualGestureFxView? = null

    // Field name `standbyOverlay` is verified via reflection by `android_virtual_first_frame_fixture.kt`!
    private var standbyOverlay: View? = null
    private var standbyTitleText: TextView? = null
    private var actionToastText: TextView? = null

    private var watchControlsRow: LinearLayout? = null
    private var watchPauseBtn: LiquidGlassOverlayKit.ConcentricDiscButton? = null
    private var watchTakeoverPill: TextView? = null
    private var watchHandoffBtn: LiquidGlassOverlayKit.ConcentricDiscButton? = null
    private var watchStopBtn: LiquidGlassOverlayKit.ConcentricDiscButton? = null

    private var takeoverControlsRow: LinearLayout? = null
    private var takeoverBackBtn: LiquidGlassOverlayKit.ConcentricDiscButton? = null
    private var takeoverHomeBtn: LiquidGlassOverlayKit.ConcentricDiscButton? = null
    private var takeoverExitPill: TextView? = null
    private var takeoverHandoffBtn: LiquidGlassOverlayKit.ConcentricDiscButton? = null
    private var takeoverStopBtn: LiquidGlassOverlayKit.ConcentricDiscButton? = null

    private var dockedCapsuleRow: LinearLayout? = null
    private var dockedMedallion: LiquidGlassOverlayKit.StateMedallionView? = null
    private var dockedLabelText: TextView? = null

    private var snapAnimator: ValueAnimator? = null
    private var actionToastHideRunnable: Runnable? = null
    private var dockTuckRunnable: Runnable? = null
    private var holdPollRunnable: Runnable? = null
    private val holdToStop = PhoneOverlayGeometry.HoldToStopTracker(holdDurationMs = 950L)

    private var mode: DisplayMode = DisplayMode.MONITOR
    private var sizeTier: SizeTier = SizeTier.STANDARD
    private var customViewportWidthPx: Int = 0
    private var dockTucked: Boolean = false
    private val interactiveMode = AtomicBoolean(false)

    @Volatile
    private var framePhase: MonitorFramePhase = MonitorFramePhase.WAITING

    @Volatile
    private var completedFlag: Boolean = false

    @Volatile
    private var boundDisplayId: Int = Display.INVALID_DISPLAY

    // Bound to the current window on the main thread, not acquired at close-click time.
    private var boundMonitorOwner: VirtualDisplayController.MonitorUiOwner? = null

    @Volatile
    private var taskOwner: PhoneDisplayTurns.Turn? = null
    private val stepCount = AtomicInteger(0)

    private var virtualW: Int = 720
    private var virtualH: Int = 1560
    private var currentAppLabel: String = "虚拟屏"
    private var currentActionLabel: String = "后台独立运行 · 不抢占主屏"

    private var savedMonitorX: Int = Int.MIN_VALUE
    private var savedMonitorY: Int = Int.MIN_VALUE
    private var savedDockY: Int = Int.MIN_VALUE

    private var pulseLoopRunning = false
    private val pulseCallback = object : Choreographer.FrameCallback {
        private var lastNs = 0L
        override fun doFrame(frameTimeNanos: Long) {
            if (container == null) {
                pulseLoopRunning = false
                return
            }
            if (frameTimeNanos - lastNs >= 33_000_000L) {
                lastNs = frameTimeNanos
                val phase = ((SystemClock.uptimeMillis() % 2800L).toFloat() / 2800f)
                headerMedallion?.pulsePhase = phase
                dockedMedallion?.pulsePhase = phase
                (standbyOverlay as? StandbyShimmerView)?.tickPhase(phase)
            }
            Choreographer.getInstance().postFrameCallback(this)
        }
    }

    init {
        loadSavedPrefs()
    }

    private fun dp(v: Float): Int = LiquidGlassOverlayKit.dp(appContext, v)
    private fun dpF(v: Float): Float = LiquidGlassOverlayKit.dpF(appContext, v)

    private fun loadSavedPrefs() {
        runCatching {
            val sp = appContext.getSharedPreferences(PREFS_MONITOR, Context.MODE_PRIVATE)
            savedMonitorX = sp.getInt(KEY_MON_X, Int.MIN_VALUE)
            savedMonitorY = sp.getInt(KEY_MON_Y, Int.MIN_VALUE)
            savedDockY = sp.getInt(KEY_DOCK_Y, Int.MIN_VALUE)
            val tierName = sp.getString(KEY_SIZE_TIER, SizeTier.STANDARD.name)
            sizeTier = runCatching { SizeTier.valueOf(tierName ?: SizeTier.STANDARD.name) }
                .getOrDefault(SizeTier.STANDARD)
        }
    }

    private fun savePrefs() {
        runCatching {
            val dockSideStr = if (mode == DisplayMode.DOCKED_LEFT) "LEFT" else "RIGHT"
            appContext.getSharedPreferences(PREFS_MONITOR, Context.MODE_PRIVATE)
                .edit()
                .putInt(KEY_MON_X, savedMonitorX)
                .putInt(KEY_MON_Y, savedMonitorY)
                .putString(KEY_DOCK_SIDE, dockSideStr)
                .putInt(KEY_DOCK_Y, savedDockY)
                .putString(KEY_SIZE_TIER, sizeTier.name)
                .apply()
        }
    }

    // -------------------------------------------------------------------------
    // Public & Internal API Contracts
    // -------------------------------------------------------------------------

    fun isVisible(): Boolean = container != null

    fun isDocked(): Boolean = mode != DisplayMode.MONITOR

    fun isInteractive(): Boolean = interactiveMode.get()

    internal fun gestureSurface(): View? = container

    internal fun currentScreenBounds(): Rect? {
        val v = container ?: return null
        val lp = layoutParams ?: return null
        val w = if (v.width > 0) v.width else lp.width.coerceAtLeast(dp(48f))
        val h = if (v.height > 0) v.height else lp.height.coerceAtLeast(dp(44f))
        return Rect(lp.x, lp.y, lp.x + w, lp.y + h)
    }

    fun show(
        width: Int = 720,
        height: Int = 1560,
        appLabel: String? = null,
        actionLabel: String? = null,
        expandFromDock: Boolean = false,
        displayId: Int = VirtualDisplayController.activeDisplayId()
    ) {
        val monitorOwner = VirtualDisplayController.monitorUiOwner(displayId) ?: return
        mainHandler.post {
            showNow(width, height, appLabel, actionLabel, expandFromDock, monitorOwner, owner = null)
        }
    }

    internal fun showTaskIfReady(displayId: Int) {
        val monitorOwner = VirtualDisplayController.monitorUiOwner(displayId) ?: return
        val step = SafetyGate.displayTurns.pending(displayId) ?: return
        mainHandler.post {
            if (VirtualDisplayController.monitorUiOwner(displayId) !== monitorOwner ||
                SafetyGate.displayTurns.pending(displayId) !== step ||
                !SafetyGate.isTurnActiveForSession(step.turn.session, step.turn.id) ||
                SafetyGate.isEmergencyStoppedForCall(step.turn.id) ||
                VirtualDisplayController.inputFrameTicket(displayId) == null
            ) return@post
            if (container != null && boundMonitorOwner === monitorOwner) {
                if (taskOwner != null) taskOwner = step.turn
                if (step.expand && isDocked()) {
                    transitionMode(DisplayMode.MONITOR, animate = true)
                } else {
                    refreshChromeState()
                }
                return@post
            }
            val (w, h) = VirtualDisplayController.displaySize()
            showNow(w, h, currentAppLabel, currentActionLabel, false, monitorOwner, step.turn)
        }
    }

    internal fun dismissRetiredTask() {
        mainHandler.post {
            val owner = taskOwner ?: return@post
            if (!SafetyGate.displayTurns.owns(owner)) {
                dismiss(immediate = true, displayId = boundDisplayId)
            }
        }
    }

    private fun showNow(
        width: Int,
        height: Int,
        appLabel: String?,
        actionLabel: String?,
        expandFromDock: Boolean,
        monitorOwner: VirtualDisplayController.MonitorUiOwner,
        owner: PhoneDisplayTurns.Turn?
    ) {
        if (monitorOwner.displayId != VirtualDisplayController.activeDisplayId()) return
        val differentDisplay = bindMonitorUiOwner(monitorOwner) ?: return
        taskOwner = owner
        completedFlag = false
        if (width > 0 && height > 0) {
            virtualW = width
            virtualH = height
        }
        if (!appLabel.isNullOrBlank()) {
            currentAppLabel = appLabel.trim()
        } else if (differentDisplay) {
            currentAppLabel = VirtualDisplayController.currentAppLabel().ifBlank { "虚拟屏" }
        }
        if (!actionLabel.isNullOrBlank()) {
            currentActionLabel = actionLabel.trim()
        } else if (differentDisplay) {
            currentActionLabel = "后台独立运行 · 不抢占主屏"
        }
        if (differentDisplay) {
            framePhase = MonitorFramePhase.WAITING
            MainHudPauseGeneration.shared.setLatch(interactiveMode, false)
        }

        if (container != null) {
            if (expandFromDock && isDocked()) {
                transitionMode(DisplayMode.MONITOR, animate = true)
            } else {
                updateViewportDimensions()
                refreshChromeState()
            }
            if (!actionLabel.isNullOrBlank()) pulseActionToast(currentActionLabel)
            return
        }

        mode = DisplayMode.MONITOR
        dockTucked = false
        mountWindow()
    }

    private fun bindMonitorUiOwner(owner: VirtualDisplayController.MonitorUiOwner): Boolean? {
        val id = owner.displayId
        if (id <= Display.DEFAULT_DISPLAY || VirtualDisplayController.monitorUiOwner(id) !== owner) return null
        val differentDisplay = boundMonitorOwner !== owner
        if (differentDisplay && container != null) {
            // A late texture from this window can still be attached to the reused ID.
            // Retire by exact Surface reference unless our own worker confirmed teardown.
            dismissImmediateOnMain()
        }
        boundDisplayId = id
        boundMonitorOwner = owner
        return differentDisplay
    }

    fun dock(toRight: Boolean = true) {
        mainHandler.post {
            if (container == null) return@post
            MainHudPauseGeneration.shared.setLatch(interactiveMode, false)
            transitionMode(if (toRight) DisplayMode.DOCKED_RIGHT else DisplayMode.DOCKED_LEFT, animate = true)
        }
    }

    fun updateStatus(
        actionLabel: String? = null,
        appLabel: String? = null,
        incrementStep: Boolean = false,
        completed: Boolean = false
    ) {
        if (!actionLabel.isNullOrBlank()) currentActionLabel = actionLabel.trim()
        if (!appLabel.isNullOrBlank()) currentAppLabel = appLabel.trim()
        if (incrementStep) stepCount.incrementAndGet()
        completedFlag = completed
        mainHandler.post {
            if (container == null) return@post
            refreshChromeState()
            if (!actionLabel.isNullOrBlank()) {
                pulseActionToast(currentActionLabel)
            }
        }
    }

    fun resetSteps() {
        stepCount.set(0)
        mainHandler.post { refreshChromeState() }
    }

    fun showTapFx(
        vx: Float,
        vy: Float,
        vWidth: Int,
        vHeight: Int,
        label: String? = null,
        isLongPress: Boolean = false,
        durationMs: Long = 45L
    ) {
        if (!SafetyGate.isShowGestureFx()) return
        val nx = (vx / vWidth.coerceAtLeast(1).toFloat()).coerceIn(0f, 1f)
        val ny = (vy / vHeight.coerceAtLeast(1).toFloat()).coerceIn(0f, 1f)
        mainHandler.post {
            fxOverlay?.emitTap(nx, ny, label, isLongPress, durationMs)
        }
    }

    fun showSwipeFx(
        x1: Float,
        y1: Float,
        x2: Float,
        y2: Float,
        vWidth: Int,
        vHeight: Int,
        durationMs: Long = 240L
    ) {
        if (!SafetyGate.isShowGestureFx()) return
        val nx1 = (x1 / vWidth.coerceAtLeast(1).toFloat()).coerceIn(0f, 1f)
        val ny1 = (y1 / vHeight.coerceAtLeast(1).toFloat()).coerceIn(0f, 1f)
        val nx2 = (x2 / vWidth.coerceAtLeast(1).toFloat()).coerceIn(0f, 1f)
        val ny2 = (y2 / vHeight.coerceAtLeast(1).toFloat()).coerceIn(0f, 1f)
        mainHandler.post {
            fxOverlay?.emitSwipe(nx1, ny1, nx2, ny2, durationMs)
        }
    }

    fun showTypeFx(previewText: String) {
        if (!SafetyGate.isShowGestureFx()) return
        val clean = previewText.trim()
        if (clean.isEmpty()) return
        mainHandler.post {
            val short = if (clean.length > 16) clean.take(16) + "…" else clean
            fxOverlay?.emitTypeBadge(short)
            pulseActionToast("⌨ $short")
        }
    }

    fun refreshTheme() {
        mainHandler.post {
            palette = LiquidGlassOverlayKit.readPalette(appContext)
            val root = container ?: return@post
            root.palette = palette
            headerMedallion?.palette = palette
            headerZoomBtn?.palette = palette
            headerDockBtn?.palette = palette
            headerCloseBtn?.palette = palette
            watchPauseBtn?.palette = palette
            watchHandoffBtn?.palette = palette
            watchStopBtn?.palette = palette
            takeoverBackBtn?.palette = palette
            takeoverHomeBtn?.palette = palette
            takeoverHandoffBtn?.palette = palette
            takeoverStopBtn?.palette = palette
            dockedMedallion?.palette = palette
            fxOverlay?.updatePalette(palette)
            (standbyOverlay as? StandbyShimmerView)?.updatePalette(palette)
            layoutParams?.let { lp ->
                LiquidGlassOverlayKit.ensureClearOverlayWindow(lp)
            }
            refreshChromeState()
        }
    }

    fun dismiss(immediate: Boolean = false, displayId: Int? = null) {
        val action = {
            if (displayId == null || displayId == boundDisplayId) {
                if (immediate) {
                    dismissImmediateOnMain()
                } else {
                    animateAndDismissOnMain()
                }
            }
        }
        if (immediate && Looper.myLooper() == Looper.getMainLooper()) {
            action()
        } else {
            mainHandler.post(action)
        }
    }

    private fun dismissImmediateOnMain(displayReleased: Boolean = false) {
        cancelTimers()
        boundDisplayId = Display.INVALID_DISPLAY
        boundMonitorOwner = null
        taskOwner = null
        completedFlag = false
        framePhase = MonitorFramePhase.WAITING
        MainHudPauseGeneration.shared.setLatch(interactiveMode, false)
        stepCount.set(0)
        LiquidGlassOverlayKit.EdgeSlotRegistry.virtualMonitorDockSlot = null

        detachPreviewSurfaceLocked(detachFromController = !displayReleased)
        val view = container
        val wm = attachedWm
        container = null
        attachedWm = null
        layoutParams = null
        clearSubViewRefs()
        if (view != null && wm != null) {
            view.animate().cancel()
            runCatching { wm.removeViewImmediate(view) }.recoverCatching { wm.removeView(view) }
        }
    }

    private fun animateAndDismissOnMain(displayReleased: Boolean = false) {
        val view = container ?: run {
            dismissImmediateOnMain(displayReleased)
            return
        }
        val wm = attachedWm ?: run {
            dismissImmediateOnMain(displayReleased)
            return
        }
        val lp = layoutParams
        cancelTimers()
        boundDisplayId = Display.INVALID_DISPLAY
        boundMonitorOwner = null
        taskOwner = null
        MainHudPauseGeneration.shared.setLatch(interactiveMode, false)
        stepCount.set(0)
        LiquidGlassOverlayKit.EdgeSlotRegistry.virtualMonitorDockSlot = null
        detachPreviewSurfaceLocked(detachFromController = !displayReleased)

        container = null
        attachedWm = null
        layoutParams = null
        clearSubViewRefs()

        val markedUntouchable = lp != null && runCatching {
            lp.flags = lp.flags or WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE
            wm.updateViewLayout(view, lp)
        }.isSuccess

        if (!markedUntouchable) {
            runCatching { wm.removeViewImmediate(view) }.recoverCatching { wm.removeView(view) }
        } else {
            view.animate()
                .alpha(0f)
                .scaleX(0.88f)
                .scaleY(0.88f)
                .setDuration(180L)
                .setInterpolator(DecelerateInterpolator())
                .setListener(object : AnimatorListenerAdapter() {
                    override fun onAnimationEnd(animation: Animator) {
                        runCatching { wm.removeViewImmediate(view) }.recoverCatching { wm.removeView(view) }
                    }
                })
                .start()
        }
    }

    private fun detachPreviewSurfaceLocked() = detachPreviewSurfaceLocked(detachFromController = true)

    private fun detachPreviewSurfaceLocked(detachFromController: Boolean) {
        val prev = ownedSurface
        ownedSurface = null
        textureView = null
        prev?.release(detachFromController)
    }

    private fun clearSubViewRefs() {
        fxOverlay?.clearAll()
        fxOverlay = null
        standbyOverlay = null
        standbyTitleText = null
        actionToastText = null
        miniPhoneColumn = null
        headerMedallion = null
        headerTitleText = null
        headerZoomBtn = null
        headerDockBtn = null
        headerCloseBtn = null
        viewportContainer = null
        watchControlsRow = null
        watchPauseBtn = null
        watchTakeoverPill = null
        watchHandoffBtn = null
        watchStopBtn = null
        takeoverControlsRow = null
        takeoverBackBtn = null
        takeoverHomeBtn = null
        takeoverExitPill = null
        takeoverHandoffBtn = null
        takeoverStopBtn = null
        dockedCapsuleRow = null
        dockedMedallion = null
        dockedLabelText = null
    }

    private fun cancelTimers() {
        snapAnimator?.cancel()
        snapAnimator = null
        actionToastHideRunnable?.let { mainHandler.removeCallbacks(it) }
        actionToastHideRunnable = null
        dockTuckRunnable?.let { mainHandler.removeCallbacks(it) }
        dockTuckRunnable = null
        holdPollRunnable?.let { mainHandler.removeCallbacks(it) }
        holdPollRunnable = null
    }

    // -------------------------------------------------------------------------
    // Window Target & Screen Geometry Helpers
    // -------------------------------------------------------------------------

    private data class WindowTarget(val context: Context, val wm: WindowManager, val type: Int)

    private fun resolveWindowTarget(): WindowTarget? {
        val svc = GrassBagAccessibilityService.current()
        if (svc != null) {
            val wm = svc.getSystemService(Context.WINDOW_SERVICE) as? WindowManager
            if (wm != null) {
                return WindowTarget(svc, wm, WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY)
            }
        }
        if (Settings.canDrawOverlays(appContext)) {
            val wm = appContext.getSystemService(Context.WINDOW_SERVICE) as? WindowManager
            if (wm != null) {
                val type = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
                } else {
                    @Suppress("DEPRECATION")
                    WindowManager.LayoutParams.TYPE_PHONE
                }
                return WindowTarget(appContext, wm, type)
            }
        }
        return null
    }

    private data class ScreenBounds(val width: Int, val height: Int, val safeTop: Int, val safeBottom: Int)

    private fun readScreenBounds(wm: WindowManager? = attachedWm): ScreenBounds {
        val mgr = wm ?: (appContext.getSystemService(Context.WINDOW_SERVICE) as? WindowManager)
        if (mgr != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val m = runCatching { mgr.currentWindowMetrics }.getOrNull()
            if (m != null && m.bounds.width() > 0 && m.bounds.height() > 0) {
                val insets = runCatching {
                    m.windowInsets.getInsetsIgnoringVisibility(
                        WindowInsets.Type.systemBars() or WindowInsets.Type.displayCutout()
                    )
                }.getOrNull()
                return ScreenBounds(
                    width = m.bounds.width(),
                    height = m.bounds.height(),
                    safeTop = (insets?.top ?: dp(28f)).coerceAtLeast(dp(24f)),
                    safeBottom = (insets?.bottom ?: dp(18f)).coerceAtLeast(dp(14f))
                )
            }
        }
        val dm = appContext.resources.displayMetrics
        return ScreenBounds(
            width = dm.widthPixels.coerceAtLeast(320),
            height = dm.heightPixels.coerceAtLeast(480),
            safeTop = dp(28f),
            safeBottom = dp(20f)
        )
    }

    private fun resolveViewportDimensions(bounds: ScreenBounds): Pair<Int, Int> {
        val minVw = dp(152f)
        val maxVw = min(dp(292f), (bounds.width * 0.76f).roundToInt().coerceAtLeast(minVw))
        val baseVw = if (customViewportWidthPx > 0) customViewportWidthPx else dp(sizeTier.viewportWidthDp)
        var vw = baseVw.coerceIn(minVw, maxVw)
        val aspect = (virtualH.toFloat() / virtualW.coerceAtLeast(1).toFloat()).coerceIn(1.35f, 2.45f)
        var vh = (vw * aspect).roundToInt()

        val maxAllowedVh = (bounds.height - bounds.safeTop - bounds.safeBottom - dp(120f)).coerceAtLeast(dp(220f))
        if (vh > maxAllowedVh) {
            vh = maxAllowedVh
            vw = (vh / aspect).roundToInt().coerceAtLeast(minVw)
        }
        return vw to vh
    }

    // -------------------------------------------------------------------------
    // Mounting the Sculpted Liquid Glass Mini-Phone & Docked Capsule Hierarchy
    // -------------------------------------------------------------------------

    @SuppressLint("ClickableViewAccessibility")
    private fun mountWindow() {
        val target = resolveWindowTarget() ?: return
        val dispId = boundDisplayId
        if (dispId <= Display.DEFAULT_DISPLAY || VirtualDisplayController.activeDisplayId() != dispId) return

        palette = LiquidGlassOverlayKit.readPalette(appContext)
        val bounds = readScreenBounds(target.wm)
        val (vw, vh) = resolveViewportDimensions(bounds)
        val bezelPad = dp(BEZEL_PAD_DP)

        val root = LiquidGlassOverlayKit.LiquidGlassSurfaceView(
            context = target.context,
            palette = palette,
            cornerRadiusPx = dpF(OUTER_RADIUS_DP)
        ).apply {
            elevation = dpF(14f)
        }

        // 1. Expanded Mini-Phone Column
        val phoneCol = LinearLayout(target.context).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(bezelPad, bezelPad, bezelPad, bezelPad)
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.WRAP_CONTENT,
                FrameLayout.LayoutParams.WRAP_CONTENT
            )
        }

        val headerBar = buildMiniPhoneHeader(target.context)
        phoneCol.addView(headerBar)

        val vpFrame = buildMiniPhoneViewport(target.context, dispId, vw, vh)
        viewportContainer = vpFrame
        phoneCol.addView(vpFrame)

        val watchRow = buildWatchControlsRow(target.context)
        watchControlsRow = watchRow
        phoneCol.addView(watchRow)

        val takeoverRow = buildTakeoverControlsRow(target.context)
        takeoverControlsRow = takeoverRow
        phoneCol.addView(takeoverRow)

        miniPhoneColumn = phoneCol
        root.addView(phoneCol)

        // 2. Docked Edge Liquid Glass Capsule Row (sibling inside root; toggled without unmounting TextureView!)
        val dockRow = buildDockedCapsuleRow(target.context)
        dockedCapsuleRow = dockRow
        root.addView(dockRow)

        val totalW = vw + bezelPad * 2
        val totalH = vh + dp(HEADER_HEIGHT_DP) + dp(BOTTOM_BAR_HEIGHT_DP) + bezelPad * 2 + dp(8f)
        val margin = dp(SCREEN_MARGIN_DP)
        val initX = if (savedMonitorX != Int.MIN_VALUE) {
            savedMonitorX.coerceIn(margin, (bounds.width - totalW - margin).coerceAtLeast(margin))
        } else {
            (bounds.width - totalW - margin).coerceAtLeast(margin)
        }
        val initY = if (savedMonitorY != Int.MIN_VALUE) {
            savedMonitorY.coerceIn(
                bounds.safeTop + margin,
                (bounds.height - bounds.safeBottom - totalH - margin).coerceAtLeast(bounds.safeTop + margin)
            )
        } else {
            bounds.safeTop + dp(52f)
        }

        val lp = WindowManager.LayoutParams(
            totalW,
            WindowManager.LayoutParams.WRAP_CONTENT,
            target.type,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL or
                WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN or
                WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS,
            PixelFormat.TRANSLUCENT
        ).apply {
            gravity = Gravity.TOP or Gravity.START
            x = initX
            y = initY
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                layoutInDisplayCutoutMode = WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
            }
            LiquidGlassOverlayKit.ensureClearOverlayWindow(this)
        }

        container = root
        layoutParams = lp
        attachedWm = target.wm
        applyModeLayoutImmediate(bounds)
        refreshChromeState()

        runCatching {
            target.wm.addView(root, lp)
            root.alpha = 0f
            root.scaleX = 0.90f
            root.scaleY = 0.90f
            root.animate()
                .alpha(1f)
                .scaleX(1f)
                .scaleY(1f)
                .setDuration(220L)
                .setInterpolator(OvershootInterpolator(0.85f))
                .start()
            ensurePulseLoop()
            pulseActionToast(currentActionLabel)
        }.onFailure {
            container = null
            layoutParams = null
            attachedWm = null
            detachPreviewSurfaceLocked()
            clearSubViewRefs()
        }
    }

    @SuppressLint("ClickableViewAccessibility")
    private fun buildMiniPhoneHeader(ctx: Context): LinearLayout {
        val row = LinearLayout(ctx).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                dp(HEADER_HEIGHT_DP)
            ).apply {
                bottomMargin = dp(4f)
            }
            setPadding(dp(4f), 0, dp(2f), 0)
        }

        val medallion = LiquidGlassOverlayKit.StateMedallionView(ctx, palette).apply {
            medallionDiameterDp = 22f
            layoutParams = LinearLayout.LayoutParams(dp(26f), dp(26f)).apply {
                marginEnd = dp(6f)
            }
        }
        headerMedallion = medallion
        row.addView(medallion)

        val titleTv = TextView(ctx).apply {
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.2f)
            typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            setTextColor(palette.inkPrimary)
        }
        headerTitleText = titleTv
        row.addView(titleTv)

        // S / M / L Size Cycle Disc
        val zoomBtn = LiquidGlassOverlayKit.ConcentricDiscButton(
            context = ctx,
            palette = palette,
            glyph = LiquidGlassOverlayKit.Glyph.RESIZE,
            discDiameterDp = 26f
        ).apply {
            layoutParams = LinearLayout.LayoutParams(dp(30f), dp(32f))
            contentDescription = "切换画面尺寸"
            setOnClickListener {
                LiquidGlassOverlayKit.performTickHaptic(this)
                customViewportWidthPx = 0
                sizeTier = sizeTier.next()
                savePrefs()
                updateViewportDimensions()
            }
        }
        headerZoomBtn = zoomBtn
        row.addView(zoomBtn)

        // Dock-to-Edge Capsule Disc
        val dockBtn = LiquidGlassOverlayKit.ConcentricDiscButton(
            context = ctx,
            palette = palette,
            glyph = LiquidGlassOverlayKit.Glyph.COLLAPSE_ORB,
            discDiameterDp = 26f
        ).apply {
            layoutParams = LinearLayout.LayoutParams(dp(30f), dp(32f))
            contentDescription = "收起为贴边胶囊"
            setOnClickListener {
                LiquidGlassOverlayKit.performTickHaptic(this)
                val b = readScreenBounds()
                val winLp = this@VirtualDisplayMonitorOverlay.layoutParams
                val toRight = winLp == null || (winLp.x + (container?.width ?: 0) / 2) >= b.width / 2
                dock(toRight = toRight)
            }
        }
        headerDockBtn = dockBtn
        row.addView(dockBtn)

        // Close Virtual Screen Disc
        val closeBtn = LiquidGlassOverlayKit.ConcentricDiscButton(
            context = ctx,
            palette = palette,
            glyph = LiquidGlassOverlayKit.Glyph.CLOSE,
            discDiameterDp = 26f
        ).apply {
            layoutParams = LinearLayout.LayoutParams(dp(30f), dp(32f))
            contentDescription = "关闭虚拟屏"
            setOnClickListener { closeFromMonitorUi(this) }
        }
        headerCloseBtn = closeBtn
        row.addView(closeBtn)

        // Header is always draggable to reposition the Mini-Phone (even during Takeover!)
        attachMiniPhoneDragListener(row, allowTapHint = false)
        return row
    }

    private fun closeFromMonitorUi(button: LiquidGlassOverlayKit.ConcentricDiscButton) {
        if (headerCloseBtn !== button) return
        val window = container ?: return
        val owner = boundMonitorOwner ?: return
        LiquidGlassOverlayKit.performTickHaptic(button, heavy = true)
        Thread({
            if (VirtualDisplayController.stopFromMonitorUi(owner)) {
                mainHandler.post {
                    if (container === window && boundMonitorOwner === owner &&
                        VirtualDisplayController.monitorUiOwner(owner.displayId) == null
                    ) {
                        // The worker tore down that producer; retire only this window's wrapper.
                        animateAndDismissOnMain(displayReleased = true)
                    }
                }
            }
        }, "gb-vdisp-ui-stop").apply { isDaemon = true; start() }
    }

    @SuppressLint("ClickableViewAccessibility")
    private fun buildMiniPhoneViewport(
        ctx: Context,
        displayId: Int,
        vw: Int,
        vh: Int
    ): FrameLayout {
        val vpRadius = dpF(INNER_VIEWPORT_RADIUS_DP)
        val frame = FrameLayout(ctx).apply {
            layoutParams = LinearLayout.LayoutParams(vw, vh)
            background = GradientDrawable().apply {
                shape = GradientDrawable.RECTANGLE
                cornerRadius = vpRadius
                setColor(Color.parseColor("#0B1117"))
            }
            clipToOutline = true
            outlineProvider = object : ViewOutlineProvider() {
                override fun getOutline(view: View, outline: Outline) {
                    outline.setRoundRect(0, 0, view.width, view.height, vpRadius)
                }
            }
        }

        val tv = TextureView(ctx).apply {
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT
            )
            isOpaque = false
        }
        tv.surfaceTextureListener = object : TextureView.SurfaceTextureListener {
            // A retiring window can still have TextureView callbacks while its
            // replacement is already attached, even for the same display ID.
            private fun isCurrent(st: SurfaceTexture): Boolean =
                textureView === tv && tv.surfaceTexture === st

            override fun onSurfaceTextureAvailable(st: SurfaceTexture, width: Int, height: Int) {
                val id = boundDisplayId
                if (!isCurrent(st) || id <= Display.DEFAULT_DISPLAY || id != displayId ||
                    ownedSurface?.texture === st
                ) return
                st.setDefaultBufferSize(virtualW.coerceAtLeast(320), virtualH.coerceAtLeast(480))
                val owned = PreviewSurface(st, Surface(st))
                ownedSurface?.release()
                ownedSurface = owned
                framePhase = MonitorFramePhase.WAITING
                val attached = VirtualDisplayController.attachPreviewSurface(
                    surface = owned.surface,
                    displayId = id,
                    onFrameProven = {
                        if (isCurrent(st) && ownedSurface === owned && boundDisplayId == id) {
                            markFrameVerified()
                        }
                    }
                ) { reqW, reqH -> tv.getBitmap(reqW, reqH) }
                if (!attached) {
                    ownedSurface = null
                    owned.release()
                    framePhase = MonitorFramePhase.MISSING
                    refreshChromeState()
                } else if (VirtualDisplayController.notePreviewFrame(id, owned.surface, 0L)) {
                    markFrameVerified()
                } else {
                    refreshChromeState()
                }
            }

            override fun onSurfaceTextureSizeChanged(st: SurfaceTexture, width: Int, height: Int) = Unit

            override fun onSurfaceTextureDestroyed(st: SurfaceTexture): Boolean {
                if (textureView !== tv) return true
                val cur = ownedSurface?.takeIf { it.texture === st } ?: return true
                ownedSurface = null
                cur.release()
                framePhase = MonitorFramePhase.WAITING
                refreshChromeState()
                return true
            }

            override fun onSurfaceTextureUpdated(st: SurfaceTexture) {
                if (!isCurrent(st)) return
                val cur = ownedSurface?.takeIf { it.texture === st } ?: return
                val id = boundDisplayId
                if (id > Display.DEFAULT_DISPLAY &&
                    VirtualDisplayController.notePreviewFrame(id, cur.surface, st.timestamp)
                ) {
                    markFrameVerified()
                }
            }
        }
        textureView = tv
        frame.addView(tv)

        // Live Gesture Ripple & Swipe FX layer
        val fx = VirtualGestureFxView(ctx, palette).apply {
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT
            )
        }
        fxOverlay = fx
        frame.addView(fx)

        // Frosted Liquid Glass Standby Shimmer Overlay (hidden immediately once first frame is verified!)
        val standby = StandbyShimmerView(ctx, palette).apply {
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT
            )
        }
        val standbyLabel = TextView(ctx).apply {
            text = "正在连接隔离虚拟屏…"
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 11.5f)
            typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
            gravity = Gravity.CENTER
            setTextColor(palette.inkSecondary)
            setPadding(dp(12f), dp(8f), dp(12f), dp(8f))
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.WRAP_CONTENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.CENTER
            )
        }
        standby.addView(standbyLabel)
        standbyTitleText = standbyLabel
        standbyOverlay = standby
        frame.addView(standby)

        // Subtle auto-fading bottom-inside-viewport action toast pill
        val toastTv = TextView(ctx).apply {
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 10.8f)
            typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            gravity = Gravity.CENTER
            setPadding(dp(10f), dp(4f), dp(10f), dp(4f))
            setTextColor(Color.WHITE)
            background = GradientDrawable().apply {
                shape = GradientDrawable.RECTANGLE
                cornerRadius = dpF(99f)
                setColor(Color.argb(176, 12, 20, 28))
                setStroke(max(1, dp(0.8f)), Color.argb(72, 255, 255, 255))
            }
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.WRAP_CONTENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL
            ).apply {
                bottomMargin = dp(8f)
                marginStart = dp(8f)
                marginEnd = dp(8f)
            }
            alpha = 0f
        }
        actionToastText = toastTv
        frame.addView(toastTv)

        attachViewportTouchHandler(frame)
        return frame
    }

    private fun markFrameVerified() {
        if (framePhase != MonitorFramePhase.VERIFIED) {
            framePhase = MonitorFramePhase.VERIFIED
        }
        standbyOverlay?.visibility = View.GONE
        refreshChromeState()
    }

    // -------------------------------------------------------------------------
    // Bottom Single-Row Concentric Control Rails (Watch Mode vs Takeover Mode)
    // -------------------------------------------------------------------------

    private fun buildWatchControlsRow(ctx: Context): LinearLayout {
        val row = LinearLayout(ctx).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                dp(BOTTOM_BAR_HEIGHT_DP)
            ).apply { topMargin = dp(4f) }
        }

        // 1. Pause / Resume Disc
        val pauseBtn = LiquidGlassOverlayKit.ConcentricDiscButton(
            context = ctx,
            palette = palette,
            glyph = LiquidGlassOverlayKit.Glyph.PAUSE,
            discDiameterDp = 32f
        ).apply {
            layoutParams = LinearLayout.LayoutParams(dp(38f), dp(BOTTOM_BAR_HEIGHT_DP))
            contentDescription = "暂停或继续"
            setOnClickListener {
                LiquidGlassOverlayKit.performTickHaptic(this)
                val nextPaused = !SafetyGate.isPaused()
                MainHudPauseGeneration.shared.transition {
                    SafetyGate.setPaused(nextPaused)
                }
                PhoneOverlayController.peekInstance()?.syncPausedState(nextPaused)
                refreshChromeState()
                pulseActionToast(if (nextPaused) "已暂停后台操控" else "已继续后台操控")
            }
        }
        watchPauseBtn = pauseBtn
        row.addView(pauseBtn)

        // 2. Primary Takeover Pill (`接管`) — takes remaining flex width cleanly, never wraps!
        val takeoverBtn = TextView(ctx).apply {
            text = "接管"
            gravity = Gravity.CENTER
            maxLines = 1
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.2f)
            typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
            layoutParams = LinearLayout.LayoutParams(0, dp(32f), 1f).apply {
                marginStart = dp(4f)
                marginEnd = dp(4f)
            }
            setOnClickListener {
                val allowed = canToggleVirtualTakeover(
                    displayId = boundDisplayId,
                    phase = framePhase,
                    hasFrameTicket = VirtualDisplayController.inputFrameTicket(boundDisplayId) != null,
                    stopped = SafetyGate.isEmergencyStopped(),
                    interactive = interactiveMode.get()
                )
                if (!allowed) {
                    pulseActionToast("等待虚拟屏首帧就绪后再接管")
                    return@setOnClickListener
                }
                LiquidGlassOverlayKit.performTickHaptic(this)
                MainHudPauseGeneration.shared.setLatch(interactiveMode, true)
                refreshChromeState()
                pulseActionToast("已进入触控接管 · 可直接点击滑动画面")
            }
        }
        watchTakeoverPill = takeoverBtn
        row.addView(takeoverBtn)

        // 3. Handoff-to-Main-Screen Disc (`切回主屏`)
        val handoffBtn = LiquidGlassOverlayKit.ConcentricDiscButton(
            context = ctx,
            palette = palette,
            glyph = LiquidGlassOverlayKit.Glyph.HANDOFF_MAIN,
            discDiameterDp = 32f
        ).apply {
            layoutParams = LinearLayout.LayoutParams(dp(38f), dp(BOTTOM_BAR_HEIGHT_DP))
            contentDescription = "切回主屏操作"
            setOnClickListener {
                triggerBringToMainScreen(this)
            }
        }
        watchHandoffBtn = handoffBtn
        row.addView(handoffBtn)

        // 4. Rightmost Emergency Stop Disc (`急停`)
        val stopBtn = LiquidGlassOverlayKit.ConcentricDiscButton(
            context = ctx,
            palette = palette,
            glyph = LiquidGlassOverlayKit.Glyph.STOP,
            isDestructive = true,
            discDiameterDp = 32f
        ).apply {
            layoutParams = LinearLayout.LayoutParams(dp(38f), dp(BOTTOM_BAR_HEIGHT_DP))
            contentDescription = "急停"
            setOnClickListener {
                triggerEmergencyStop(this)
            }
        }
        watchStopBtn = stopBtn
        row.addView(stopBtn)

        return row
    }

    private fun buildTakeoverControlsRow(ctx: Context): LinearLayout {
        val row = LinearLayout(ctx).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                dp(BOTTOM_BAR_HEIGHT_DP)
            ).apply { topMargin = dp(4f) }
            visibility = View.GONE
        }

        // 1. Virtual Back Key (`‹`)
        val backBtn = LiquidGlassOverlayKit.ConcentricDiscButton(
            context = ctx,
            palette = palette,
            glyph = LiquidGlassOverlayKit.Glyph.BACK,
            discDiameterDp = 30f
        ).apply {
            layoutParams = LinearLayout.LayoutParams(dp(34f), dp(BOTTOM_BAR_HEIGHT_DP))
            contentDescription = "虚拟屏返回键"
            setOnClickListener {
                LiquidGlassOverlayKit.performTickHaptic(this)
                val id = boundDisplayId
                touchExecutor.execute {
                    VirtualDisplayController.injectSystemKey("back", expectedDisplayId = id)
                }
            }
        }
        takeoverBackBtn = backBtn
        row.addView(backBtn)

        // 2. Virtual Home Key (`⌂`)
        val homeBtn = LiquidGlassOverlayKit.ConcentricDiscButton(
            context = ctx,
            palette = palette,
            glyph = LiquidGlassOverlayKit.Glyph.HOME,
            discDiameterDp = 30f
        ).apply {
            layoutParams = LinearLayout.LayoutParams(dp(34f), dp(BOTTOM_BAR_HEIGHT_DP))
            contentDescription = "虚拟屏主页键"
            setOnClickListener {
                LiquidGlassOverlayKit.performTickHaptic(this)
                val id = boundDisplayId
                touchExecutor.execute {
                    VirtualDisplayController.injectSystemKey("home", expectedDisplayId = id)
                }
            }
        }
        takeoverHomeBtn = homeBtn
        row.addView(homeBtn)

        // 3. Exit Takeover Emerald Pill (`退出`)
        val exitPill = TextView(ctx).apply {
            text = "退出接管"
            gravity = Gravity.CENTER
            maxLines = 1
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 11.5f)
            typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
            setTextColor(Color.WHITE)
            layoutParams = LinearLayout.LayoutParams(0, dp(30f), 1f).apply {
                marginStart = dp(3f)
                marginEnd = dp(3f)
            }
            setOnClickListener {
                LiquidGlassOverlayKit.performTickHaptic(this)
                MainHudPauseGeneration.shared.setLatch(interactiveMode, false)
                refreshChromeState()
                pulseActionToast("已恢复后台监看模式")
            }
        }
        takeoverExitPill = exitPill
        row.addView(exitPill)

        // 4. Handoff to Main Screen (`↗`)
        val handoffBtn = LiquidGlassOverlayKit.ConcentricDiscButton(
            context = ctx,
            palette = palette,
            glyph = LiquidGlassOverlayKit.Glyph.HANDOFF_MAIN,
            discDiameterDp = 30f
        ).apply {
            layoutParams = LinearLayout.LayoutParams(dp(34f), dp(BOTTOM_BAR_HEIGHT_DP))
            contentDescription = "切回主屏"
            setOnClickListener {
                triggerBringToMainScreen(this)
            }
        }
        takeoverHandoffBtn = handoffBtn
        row.addView(handoffBtn)

        // 5. Rightmost Emergency Stop Disc (`■`)
        val stopBtn = LiquidGlassOverlayKit.ConcentricDiscButton(
            context = ctx,
            palette = palette,
            glyph = LiquidGlassOverlayKit.Glyph.STOP,
            isDestructive = true,
            discDiameterDp = 30f
        ).apply {
            layoutParams = LinearLayout.LayoutParams(dp(34f), dp(BOTTOM_BAR_HEIGHT_DP))
            contentDescription = "急停"
            setOnClickListener {
                triggerEmergencyStop(this)
            }
        }
        takeoverStopBtn = stopBtn
        row.addView(stopBtn)

        return row
    }

    @SuppressLint("ClickableViewAccessibility")
    private fun buildDockedCapsuleRow(ctx: Context): LinearLayout {
        val row = LinearLayout(ctx).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(dp(7f), 0, dp(12f), 0)
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.WRAP_CONTENT,
                dp(DOCK_HEIGHT_DP)
            )
            visibility = View.GONE
        }

        val med = LiquidGlassOverlayKit.StateMedallionView(ctx, palette).apply {
            medallionDiameterDp = 28f
            layoutParams = LinearLayout.LayoutParams(dp(30f), dp(30f)).apply {
                marginEnd = dp(7f)
            }
        }
        dockedMedallion = med
        row.addView(med)

        val labelTv = TextView(ctx).apply {
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.2f)
            typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
            maxLines = 1
            setTextColor(palette.inkPrimary)
        }
        dockedLabelText = labelTv
        row.addView(labelTv)

        attachDockedCapsuleTouchHandler(row)
        return row
    }

    private fun triggerBringToMainScreen(anchorView: View) {
        LiquidGlassOverlayKit.performTickHaptic(anchorView)
        val dispId = boundDisplayId
        val ticket = VirtualDisplayController.captureUiHandoff(dispId) {
            container != null && boundDisplayId == dispId
        }
        if (ticket == null) {
            pulseActionToast("虚拟屏当前暂无可切回的应用窗口")
            return
        }
        pulseActionToast("正在将应用切回主屏…")
        Thread({
            val ok = VirtualDisplayController.handoffCurrentVirtualAppToMainFromUi(appContext, ticket)
            mainHandler.post {
                if (ok) {
                    MainHudPauseGeneration.shared.setLatch(interactiveMode, false)
                    dock(toRight = true)
                } else {
                    pulseActionToast("未能确认主屏切换，请重试")
                }
            }
        }, "gb-vdisp-handoff-main").apply { isDaemon = true; start() }
    }

    private fun triggerEmergencyStop(anchorView: View) {
        LiquidGlassOverlayKit.performTickHaptic(anchorView, heavy = true)
        MainHudPauseGeneration.shared.setLatch(interactiveMode, false)
        MainHudPauseGeneration.shared.transition {
            SafetyGate.triggerEmergencyStop()
        }
        PhoneOverlayController.peekInstance()?.showCompletionAndReturn(
            summary = "已触发急停",
            reason = "emergency_stop",
            autoReturn = false
        )
        refreshChromeState()
        pulseActionToast("已触发急停")
    }

    // -------------------------------------------------------------------------
    // Interactive Viewport Touch: Watch Drag/Pinch-Zoom vs Takeover 1:1 Stream
    // -------------------------------------------------------------------------

    @SuppressLint("ClickableViewAccessibility")
    private fun attachViewportTouchHandler(vp: FrameLayout) {
        val touchSlop = ViewConfiguration.get(vp.context).scaledTouchSlop
        var downRawX = 0f
        var downRawY = 0f
        var startWinX = 0
        var startWinY = 0
        var draggingWindow = false
        var pinching = false
        var velocityTracker: VelocityTracker? = null

        // Takeover fallback gesture state when streaming motion is unsupported
        var streamActive = false
        var takeoverDownTime = 0L
        var takeoverStartVx = 0f
        var takeoverStartVy = 0f

        val scaleDetector = ScaleGestureDetector(
            vp.context,
            object : ScaleGestureDetector.SimpleOnScaleGestureListener() {
                override fun onScaleBegin(detector: ScaleGestureDetector): Boolean {
                    if (interactiveMode.get()) return false
                    pinching = true
                    val curW = viewportContainer?.layoutParams?.width ?: dp(sizeTier.viewportWidthDp)
                    customViewportWidthPx = curW
                    return true
                }

                override fun onScale(detector: ScaleGestureDetector): Boolean {
                    if (interactiveMode.get()) return false
                    val b = readScreenBounds()
                    val minW = dp(152f)
                    val maxW = min(dp(292f), (b.width * 0.76f).roundToInt().coerceAtLeast(minW))
                    val nextW = (customViewportWidthPx * detector.scaleFactor).roundToInt().coerceIn(minW, maxW)
                    if (kotlin.math.abs(nextW - customViewportWidthPx) >= dp(2f)) {
                        customViewportWidthPx = nextW
                        updateViewportDimensions()
                    }
                    return true
                }
            }
        )

        vp.setOnTouchListener { _, ev ->
            if (!interactiveMode.get()) {
                scaleDetector.onTouchEvent(ev)
                if (ev.pointerCount > 1) {
                    pinching = true
                    return@setOnTouchListener true
                }
                val lp = layoutParams ?: return@setOnTouchListener false
                val wm = attachedWm ?: return@setOnTouchListener false
                val root = container ?: return@setOnTouchListener false

                when (ev.actionMasked) {
                    MotionEvent.ACTION_DOWN -> {
                        snapAnimator?.cancel()
                        downRawX = ev.rawX
                        downRawY = ev.rawY
                        startWinX = lp.x
                        startWinY = lp.y
                        draggingWindow = false
                        pinching = false
                        velocityTracker?.recycle()
                        velocityTracker = VelocityTracker.obtain().also { it.addMovement(ev) }
                        return@setOnTouchListener true
                    }
                    MotionEvent.ACTION_MOVE -> {
                        if (pinching) return@setOnTouchListener true
                        velocityTracker?.addMovement(ev)
                        val dx = ev.rawX - downRawX
                        val dy = ev.rawY - downRawY
                        if (!draggingWindow && hypot(dx.toDouble(), dy.toDouble()) > touchSlop) {
                            draggingWindow = true
                        }
                        if (draggingWindow) {
                            moveExpandedWindowDuringDrag(lp, wm, root, startWinX + dx.roundToInt(), startWinY + dy.roundToInt())
                        }
                        return@setOnTouchListener true
                    }
                    MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                        velocityTracker?.addMovement(ev)
                        velocityTracker?.computeCurrentVelocity(1000)
                        val vx = velocityTracker?.xVelocity ?: 0f
                        velocityTracker?.recycle()
                        velocityTracker = null

                        if (!pinching && !draggingWindow && ev.actionMasked == MotionEvent.ACTION_UP) {
                            pulseActionToast("当前为监看模式 · 轻点下方「接管」可直接触控")
                        } else if (draggingWindow) {
                            finishExpandedWindowDrag(lp, wm, root, vx)
                        }
                        draggingWindow = false
                        pinching = false
                        return@setOnTouchListener true
                    }
                }
                return@setOnTouchListener false
            }

            // Interactive Takeover Mode (`接管中`): 1:1 streaming touch into virtual display!
            val vw = vp.width.coerceAtLeast(1).toFloat()
            val vh = vp.height.coerceAtLeast(1).toFloat()
            val mappedX = (ev.x / vw).coerceIn(0f, 1f) * (virtualW - 1).coerceAtLeast(1)
            val mappedY = (ev.y / vh).coerceIn(0f, 1f) * (virtualH - 1).coerceAtLeast(1)
            val dispId = boundDisplayId
            val evAction = ev.actionMasked
            val evDownTime = ev.downTime
            val evTime = ev.eventTime

            when (evAction) {
                MotionEvent.ACTION_DOWN -> {
                    takeoverDownTime = evDownTime
                    takeoverStartVx = mappedX
                    takeoverStartVy = mappedY
                    fxOverlay?.emitTap(
                        (ev.x / vw).coerceIn(0f, 1f),
                        (ev.y / vh).coerceIn(0f, 1f),
                        null,
                        false,
                        35L
                    )
                    touchExecutor.execute {
                        streamActive = VirtualDisplayController.injectLiveTouchMotion(
                            MotionEvent.ACTION_DOWN, mappedX, mappedY, evDownTime, evTime, dispId
                        )
                    }
                    true
                }
                MotionEvent.ACTION_MOVE -> {
                    touchExecutor.execute {
                        if (streamActive) {
                            VirtualDisplayController.injectLiveTouchMotion(
                                MotionEvent.ACTION_MOVE, mappedX, mappedY, evDownTime, evTime, dispId
                            )
                        }
                    }
                    true
                }
                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                    val actionToSend = if (evAction == MotionEvent.ACTION_UP) MotionEvent.ACTION_UP else MotionEvent.ACTION_CANCEL
                    val heldMs = (evTime - takeoverDownTime).coerceIn(30L, 1_800L)
                    val sVx = takeoverStartVx
                    val sVy = takeoverStartVy
                    touchExecutor.execute {
                        if (streamActive) {
                            VirtualDisplayController.injectLiveTouchMotion(
                                actionToSend, mappedX, mappedY, evDownTime, evTime, dispId
                            )
                            VirtualDisplayController.queryHostDisplayState(dispId, force = true)
                        } else if (evAction == MotionEvent.ACTION_UP) {
                            val dist = hypot((mappedX - sVx).toDouble(), (mappedY - sVy).toDouble())
                            if (dist > 22.0) {
                                VirtualDisplayController.injectSwipe(sVx, sVy, mappedX, mappedY, max(120L, heldMs), expectedDisplayId = dispId)
                            } else {
                                VirtualDisplayController.injectTap(mappedX, mappedY, heldMs, expectedDisplayId = dispId)
                            }
                        }
                        streamActive = false
                    }
                    true
                }
                else -> false
            }
        }
    }

    @SuppressLint("ClickableViewAccessibility")
    private fun attachMiniPhoneDragListener(dragHandle: View, allowTapHint: Boolean) {
        val touchSlop = ViewConfiguration.get(dragHandle.context).scaledTouchSlop
        var downRawX = 0f
        var downRawY = 0f
        var startWinX = 0
        var startWinY = 0
        var dragging = false
        var velocityTracker: VelocityTracker? = null

        dragHandle.setOnTouchListener { _, ev ->
            val lp = layoutParams ?: return@setOnTouchListener false
            val wm = attachedWm ?: return@setOnTouchListener false
            val root = container ?: return@setOnTouchListener false

            when (ev.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    snapAnimator?.cancel()
                    downRawX = ev.rawX
                    downRawY = ev.rawY
                    startWinX = lp.x
                    startWinY = lp.y
                    dragging = false
                    velocityTracker?.recycle()
                    velocityTracker = VelocityTracker.obtain().also { it.addMovement(ev) }
                    true
                }
                MotionEvent.ACTION_MOVE -> {
                    velocityTracker?.addMovement(ev)
                    val dx = ev.rawX - downRawX
                    val dy = ev.rawY - downRawY
                    if (!dragging && hypot(dx.toDouble(), dy.toDouble()) > touchSlop) {
                        dragging = true
                    }
                    if (dragging) {
                        moveExpandedWindowDuringDrag(lp, wm, root, startWinX + dx.roundToInt(), startWinY + dy.roundToInt())
                    }
                    true
                }
                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                    velocityTracker?.addMovement(ev)
                    velocityTracker?.computeCurrentVelocity(1000)
                    val vx = velocityTracker?.xVelocity ?: 0f
                    velocityTracker?.recycle()
                    velocityTracker = null
                    if (dragging) {
                        finishExpandedWindowDrag(lp, wm, root, vx)
                    } else if (allowTapHint && ev.actionMasked == MotionEvent.ACTION_UP) {
                        pulseActionToast(currentActionLabel)
                    }
                    dragging = false
                    true
                }
                else -> false
            }
        }
    }

    private fun moveExpandedWindowDuringDrag(
        lp: WindowManager.LayoutParams,
        wm: WindowManager,
        root: View,
        rawNextX: Int,
        rawNextY: Int
    ) {
        val b = readScreenBounds(wm)
        val overDrag = dp(48f)
        val w = max(root.width, lp.width)
        val h = max(root.height, dp(180f))
        lp.x = rawNextX.coerceIn(-overDrag, b.width - w + overDrag)
        lp.y = rawNextY.coerceIn(
            b.safeTop + dp(4f),
            (b.height - b.safeBottom - h - dp(4f)).coerceAtLeast(b.safeTop)
        )
        runCatching { wm.updateViewLayout(root, lp) }
    }

    private fun finishExpandedWindowDrag(
        lp: WindowManager.LayoutParams,
        wm: WindowManager,
        root: View,
        vxPerSec: Float
    ) {
        val b = readScreenBounds(wm)
        val w = max(root.width, lp.width)
        val foldSide = PhoneOverlayGeometry.detectPastEdgeFold(
            rawLeftX = lp.x.toFloat(),
            boxWidth = w,
            screenWidth = b.width,
            pastEdgeThresholdPx = dp(34f),
            velocityXPerSec = vxPerSec,
            edgeFlingVelocityPxPerSec = 1_550f
        )
        if (foldSide != null) {
            savedDockY = lp.y
            LiquidGlassOverlayKit.performTickHaptic(root)
            MainHudPauseGeneration.shared.setLatch(interactiveMode, false)
            transitionMode(
                if (foldSide == PhoneOverlayGeometry.EdgeSide.LEFT) DisplayMode.DOCKED_LEFT else DisplayMode.DOCKED_RIGHT,
                animate = true
            )
            return
        }

        val margin = dp(SCREEN_MARGIN_DP)
        val targetX = if (lp.x + w / 2 < b.width / 2) {
            margin
        } else {
            (b.width - w - margin).coerceAtLeast(margin)
        }
        val h = max(root.height, dp(180f))
        val targetY = lp.y.coerceIn(
            b.safeTop + margin,
            (b.height - b.safeBottom - h - margin).coerceAtLeast(b.safeTop + margin)
        )
        savedMonitorX = targetX
        savedMonitorY = targetY
        savePrefs()
        animateWindowTo(targetX, targetY)
    }

    // -------------------------------------------------------------------------
    // Docked Liquid Glass Edge Capsule: Tap-Expand, Edge-Snap, 1s Hold-to-Stop
    // -------------------------------------------------------------------------

    @SuppressLint("ClickableViewAccessibility")
    private fun attachDockedCapsuleTouchHandler(dockView: View) {
        val touchSlop = ViewConfiguration.get(dockView.context).scaledTouchSlop
        var downRawX = 0f
        var downRawY = 0f
        var startWinX = 0
        var startWinY = 0
        var dragging = false
        var velocityTracker: VelocityTracker? = null

        dockView.setOnTouchListener { _, ev ->
            val lp = layoutParams ?: return@setOnTouchListener false
            val wm = attachedWm ?: return@setOnTouchListener false
            val root = container ?: return@setOnTouchListener false

            when (ev.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    snapAnimator?.cancel()
                    dockTuckRunnable?.let { mainHandler.removeCallbacks(it) }
                    if (dockTucked) {
                        dockTucked = false
                        root.animate().alpha(1f).setDuration(120L).start()
                    }
                    downRawX = ev.rawX
                    downRawY = ev.rawY
                    startWinX = lp.x
                    startWinY = lp.y
                    dragging = false
                    velocityTracker?.recycle()
                    velocityTracker = VelocityTracker.obtain().also { it.addMovement(ev) }

                    holdToStop.onDown(SystemClock.uptimeMillis())
                    startDockHoldStopTicker(root)
                    true
                }
                MotionEvent.ACTION_MOVE -> {
                    velocityTracker?.addMovement(ev)
                    val dx = ev.rawX - downRawX
                    val dy = ev.rawY - downRawY
                    if (!dragging && hypot(dx.toDouble(), dy.toDouble()) > touchSlop) {
                        dragging = true
                        holdToStop.onDragExceededSlop()
                        stopDockHoldStopTicker(root)
                    }
                    if (dragging && !holdToStop.triggered) {
                        val b = readScreenBounds(wm)
                        val w = max(root.width, dp(112f))
                        val h = dp(DOCK_HEIGHT_DP)
                        lp.x = (startWinX + dx.roundToInt()).coerceIn(0, (b.width - w).coerceAtLeast(0))
                        lp.y = (startWinY + dy.roundToInt()).coerceIn(
                            b.safeTop + dp(8f),
                            (b.height - b.safeBottom - h - dp(8f)).coerceAtLeast(b.safeTop)
                        )
                        runCatching { wm.updateViewLayout(root, lp) }
                    }
                    true
                }
                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                    velocityTracker?.addMovement(ev)
                    velocityTracker?.computeCurrentVelocity(1000)
                    val vx = velocityTracker?.xVelocity ?: 0f
                    velocityTracker?.recycle()
                    velocityTracker = null

                    val wasStopped = holdToStop.triggered
                    holdToStop.reset()
                    stopDockHoldStopTicker(root)
                    if (wasStopped) return@setOnTouchListener true

                    if (!dragging && ev.actionMasked == MotionEvent.ACTION_UP) {
                        LiquidGlassOverlayKit.performTickHaptic(root)
                        transitionMode(DisplayMode.MONITOR, animate = true)
                    } else {
                        val b = readScreenBounds(wm)
                        val w = max(root.width, dp(112f))
                        val side = PhoneOverlayGeometry.snapEdgeSide(lp.x + w / 2f, b.width, vx)
                        mode = if (side == PhoneOverlayGeometry.EdgeSide.LEFT) {
                            DisplayMode.DOCKED_LEFT
                        } else {
                            DisplayMode.DOCKED_RIGHT
                        }
                        val phoneOrb = LiquidGlassOverlayKit.EdgeSlotRegistry.phoneControlOrbSlot
                        savedDockY = PhoneOverlayGeometry.resolveNonOverlappingEdgeTopY(
                            desiredTopY = lp.y,
                            ownHeight = dp(DOCK_HEIGHT_DP),
                            safeTop = b.safeTop,
                            safeBottom = b.safeBottom,
                            screenHeight = b.height,
                            marginPx = dp(8f),
                            otherSide = phoneOrb?.side,
                            ownSide = side,
                            otherTopY = phoneOrb?.topY,
                            otherHeight = phoneOrb?.heightPx ?: 0,
                            minGapPx = dp(10f)
                        )
                        savePrefs()
                        updateDockEdgeRegistry(side, savedDockY)
                        val targetX = computeDockedX(b.width, w, side, tucked = false)
                        animateWindowTo(targetX, savedDockY)
                        scheduleDockIdleTuck()
                    }
                    dragging = false
                    true
                }
                else -> false
            }
        }
    }

    private fun startDockHoldStopTicker(root: LiquidGlassOverlayKit.LiquidGlassSurfaceView) {
        stopDockHoldStopTicker(root)
        val task = object : Runnable {
            override fun run() {
                if (container !== root || !isDocked() || !holdToStop.isArmed) {
                    root.holdStopProgress = 0f
                    return
                }
                val now = SystemClock.uptimeMillis()
                root.holdStopProgress = holdToStop.progress(now)
                if (holdToStop.pollTrigger(now)) {
                    root.holdStopProgress = 1f
                    triggerEmergencyStop(root)
                    return
                }
                mainHandler.postDelayed(this, 16L)
            }
        }
        holdPollRunnable = task
        mainHandler.postDelayed(task, 90L)
    }

    private fun stopDockHoldStopTicker(root: LiquidGlassOverlayKit.LiquidGlassSurfaceView?) {
        holdPollRunnable?.let { mainHandler.removeCallbacks(it) }
        holdPollRunnable = null
        root?.holdStopProgress = 0f
    }

    // -------------------------------------------------------------------------
    // Mode Transitions, Viewport Resizing & Chrome State Sync
    // -------------------------------------------------------------------------

    private fun transitionMode(nextMode: DisplayMode, animate: Boolean) {
        val root = container ?: return
        val wm = attachedWm ?: return
        val lp = layoutParams ?: return
        val prevDocked = isDocked()
        if (prevDocked == (nextMode != DisplayMode.MONITOR) && mode == nextMode) return

        // Save current expanded monitor coordinates before docking
        if (!prevDocked && nextMode != DisplayMode.MONITOR) {
            savedMonitorX = lp.x
            savedMonitorY = lp.y
            if (savedDockY == Int.MIN_VALUE) {
                savedDockY = lp.y + dp(24f)
            }
        }

        mode = nextMode
        dockTucked = false
        dockTuckRunnable?.let { mainHandler.removeCallbacks(it) }
        savePrefs()

        val bounds = readScreenBounds(wm)
        applyModeLayoutImmediate(bounds)
        refreshChromeState()
        runCatching { wm.updateViewLayout(root, lp) }

        if (isDocked()) {
            scheduleDockIdleTuck()
        } else {
            LiquidGlassOverlayKit.EdgeSlotRegistry.virtualMonitorDockSlot = null
            root.alpha = 1f
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                root.systemGestureExclusionRects = emptyList()
            }
        }

        if (animate) {
            root.scaleX = 0.92f
            root.scaleY = 0.92f
            root.animate()
                .scaleX(1f)
                .scaleY(1f)
                .alpha(1f)
                .setDuration(190L)
                .setInterpolator(DecelerateInterpolator(1.6f))
                .start()
        }
    }

    private fun applyModeLayoutImmediate(bounds: ScreenBounds) {
        val root = container ?: return
        val lp = layoutParams ?: return
        val bezelPad = dp(BEZEL_PAD_DP)

        if (!isDocked()) {
            val (vw, vh) = resolveViewportDimensions(bounds)
            // Restore full viewport & controls while keeping the exact same live TextureView!
            miniPhoneColumn?.apply {
                setPadding(bezelPad, bezelPad, bezelPad, bezelPad)
                alpha = 1f
            }
            headerTitleText?.parent?.let { (it as? View)?.visibility = View.VISIBLE }
            viewportContainer?.layoutParams = LinearLayout.LayoutParams(vw, vh)
            dockedCapsuleRow?.visibility = View.GONE
            root.cornerRadiusPx = dpF(OUTER_RADIUS_DP)

            val totalW = vw + bezelPad * 2
            val totalH = vh + dp(HEADER_HEIGHT_DP) + dp(BOTTOM_BAR_HEIGHT_DP) + bezelPad * 2 + dp(8f)
            val margin = dp(SCREEN_MARGIN_DP)
            lp.width = totalW
            lp.height = WindowManager.LayoutParams.WRAP_CONTENT
            lp.x = (if (savedMonitorX != Int.MIN_VALUE) savedMonitorX else (bounds.width - totalW - margin))
                .coerceIn(margin, (bounds.width - totalW - margin).coerceAtLeast(margin))
            lp.y = (if (savedMonitorY != Int.MIN_VALUE) savedMonitorY else (bounds.safeTop + dp(52f)))
                .coerceIn(
                    bounds.safeTop + margin,
                    (bounds.height - bounds.safeBottom - totalH - margin).coerceAtLeast(bounds.safeTop + margin)
                )
        } else {
            // Keep TextureView attached at 1x1 zero-alpha so SurfaceTexture NEVER detaches on dock!
            miniPhoneColumn?.apply {
                setPadding(0, 0, 0, 0)
                alpha = 0f
            }
            headerTitleText?.parent?.let { (it as? View)?.visibility = View.GONE }
            watchControlsRow?.visibility = View.GONE
            takeoverControlsRow?.visibility = View.GONE
            viewportContainer?.layoutParams = LinearLayout.LayoutParams(1, 1)

            dockedCapsuleRow?.visibility = View.VISIBLE
            root.cornerRadiusPx = dpF(DOCK_HEIGHT_DP / 2f)

            refreshChromeState()
            dockedCapsuleRow?.measure(
                View.MeasureSpec.makeMeasureSpec(bounds.width, View.MeasureSpec.AT_MOST),
                View.MeasureSpec.makeMeasureSpec(dp(DOCK_HEIGHT_DP), View.MeasureSpec.EXACTLY)
            )
            val pillW = (dockedCapsuleRow?.measuredWidth ?: dp(136f)).coerceAtLeast(dp(116f))
            val side = if (mode == DisplayMode.DOCKED_LEFT) {
                PhoneOverlayGeometry.EdgeSide.LEFT
            } else {
                PhoneOverlayGeometry.EdgeSide.RIGHT
            }
            val defaultY = (bounds.safeTop + (bounds.height - bounds.safeTop - bounds.safeBottom) * 0.44f).roundToInt()
            val phoneOrb = LiquidGlassOverlayKit.EdgeSlotRegistry.phoneControlOrbSlot
            val resolvedY = PhoneOverlayGeometry.resolveNonOverlappingEdgeTopY(
                desiredTopY = if (savedDockY != Int.MIN_VALUE) savedDockY else defaultY,
                ownHeight = dp(DOCK_HEIGHT_DP),
                safeTop = bounds.safeTop,
                safeBottom = bounds.safeBottom,
                screenHeight = bounds.height,
                marginPx = dp(8f),
                otherSide = phoneOrb?.side,
                ownSide = side,
                otherTopY = phoneOrb?.topY,
                otherHeight = phoneOrb?.heightPx ?: 0,
                minGapPx = dp(10f)
            )
            savedDockY = resolvedY
            updateDockEdgeRegistry(side, resolvedY)

            lp.width = pillW
            lp.height = dp(DOCK_HEIGHT_DP)
            lp.x = computeDockedX(bounds.width, pillW, side, dockTucked)
            lp.y = resolvedY

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                root.systemGestureExclusionRects = listOf(Rect(0, 0, pillW + dp(16f), dp(DOCK_HEIGHT_DP + 12f)))
            }
        }
    }

    private fun computeDockedX(
        screenWidth: Int,
        pillWidth: Int,
        side: PhoneOverlayGeometry.EdgeSide,
        tucked: Boolean
    ): Int {
        val margin = dp(8f)
        val tuckPx = dp(20f)
        return when (side) {
            PhoneOverlayGeometry.EdgeSide.LEFT -> if (tucked) -tuckPx else margin
            PhoneOverlayGeometry.EdgeSide.RIGHT ->
                if (tucked) screenWidth - pillWidth + tuckPx else (screenWidth - pillWidth - margin).coerceAtLeast(0)
        }
    }

    private fun updateDockEdgeRegistry(side: PhoneOverlayGeometry.EdgeSide, topY: Int) {
        if (container != null && isDocked()) {
            LiquidGlassOverlayKit.EdgeSlotRegistry.virtualMonitorDockSlot =
                LiquidGlassOverlayKit.EdgeSlotRegistry.Slot(side, topY, dp(DOCK_HEIGHT_DP))
        } else {
            LiquidGlassOverlayKit.EdgeSlotRegistry.virtualMonitorDockSlot = null
        }
    }

    private fun scheduleDockIdleTuck() {
        dockTuckRunnable?.let { mainHandler.removeCallbacks(it) }
        if (!isDocked()) return
        val task = Runnable {
            val root = container ?: return@Runnable
            val wm = attachedWm ?: return@Runnable
            val lp = layoutParams ?: return@Runnable
            if (!isDocked() || dockTucked || holdToStop.isArmed) return@Runnable
            dockTucked = true
            val b = readScreenBounds(wm)
            val side = if (mode == DisplayMode.DOCKED_LEFT) {
                PhoneOverlayGeometry.EdgeSide.LEFT
            } else {
                PhoneOverlayGeometry.EdgeSide.RIGHT
            }
            val targetX = computeDockedX(b.width, max(root.width, lp.width), side, tucked = true)
            root.animate().alpha(0.78f).setDuration(220L).start()
            animateWindowTo(targetX, lp.y)
        }
        dockTuckRunnable = task
        mainHandler.postDelayed(task, DOCK_IDLE_TUCK_MS)
    }

    private fun updateViewportDimensions() {
        if (isDocked()) return
        val root = container ?: return
        val wm = attachedWm ?: return
        val lp = layoutParams ?: return
        val b = readScreenBounds(wm)
        val (vw, vh) = resolveViewportDimensions(b)
        val bezelPad = dp(BEZEL_PAD_DP)

        viewportContainer?.layoutParams = LinearLayout.LayoutParams(vw, vh)
        val totalW = vw + bezelPad * 2
        val margin = dp(SCREEN_MARGIN_DP)
        lp.width = totalW
        lp.x = lp.x.coerceIn(margin, (b.width - totalW - margin).coerceAtLeast(margin))
        savedMonitorX = lp.x
        runCatching { wm.updateViewLayout(root, lp) }
    }

    private fun refreshChromeState() {
        val stopped = SafetyGate.isEmergencyStopped()
        val paused = SafetyGate.isPaused()
        val labels = virtualMonitorLabels(
            displayId = boundDisplayId,
            phase = framePhase,
            app = currentAppLabel,
            steps = stepCount.get(),
            stopped = stopped,
            paused = paused,
            interactive = interactiveMode.get()
        )
        val takingOver = labels.takingOver

        val tone = when {
            stopped -> LiquidGlassOverlayKit.StatusTone.STOPPED
            completedFlag -> LiquidGlassOverlayKit.StatusTone.COMPLETED
            paused -> LiquidGlassOverlayKit.StatusTone.PAUSED
            takingOver -> LiquidGlassOverlayKit.StatusTone.TAKEOVER
            framePhase != MonitorFramePhase.VERIFIED -> LiquidGlassOverlayKit.StatusTone.WAITING
            else -> LiquidGlassOverlayKit.StatusTone.ACTIVE
        }

        container?.auraTone = tone
        headerMedallion?.tone = tone
        dockedMedallion?.tone = tone

        // Clean single-line header title: prioritize app name + concise mode indicator
        val titleStr = if (labels.app.isNotBlank()) {
            val modeBadge = when {
                stopped -> " · 已急停"
                paused -> " · 已暂停"
                takingOver -> " · 接管中"
                else -> ""
            }
            "${labels.app}$modeBadge"
        } else {
            labels.status
        }
        headerTitleText?.text = titleStr
        headerTitleText?.setTextColor(
            when {
                stopped -> palette.rose
                paused -> palette.amber
                takingOver -> palette.emerald
                else -> palette.inkPrimary
            }
        )

        if (framePhase == MonitorFramePhase.VERIFIED) {
            standbyOverlay?.visibility = View.GONE
        } else {
            standbyOverlay?.visibility = View.VISIBLE
            standbyTitleText?.text = if (framePhase == MonitorFramePhase.MISSING) {
                "虚拟屏画面暂不可用"
            } else {
                "正在准备虚拟屏画面…"
            }
        }

        if (!isDocked()) {
            watchControlsRow?.visibility = if (takingOver) View.GONE else View.VISIBLE
            takeoverControlsRow?.visibility = if (takingOver) View.VISIBLE else View.GONE

            watchPauseBtn?.glyph = if (paused) LiquidGlassOverlayKit.Glyph.PLAY else LiquidGlassOverlayKit.Glyph.PAUSE
            watchPauseBtn?.isHighlighted = paused

            val canTakeover = canToggleVirtualTakeover(
                displayId = boundDisplayId,
                phase = framePhase,
                hasFrameTicket = VirtualDisplayController.inputFrameTicket(boundDisplayId) != null,
                stopped = stopped,
                interactive = interactiveMode.get()
            )
            watchTakeoverPill?.apply {
                alpha = if (canTakeover) 1f else 0.48f
                setTextColor(if (canTakeover) palette.accent else palette.inkTertiary)
                background = GradientDrawable().apply {
                    shape = GradientDrawable.RECTANGLE
                    cornerRadius = dpF(99f)
                    setColor(
                        if (canTakeover) {
                            ColorUtils.setAlphaComponent(palette.accent, if (palette.isDark) 48 else 26)
                        } else {
                            palette.innerPillFill
                        }
                    )
                    setStroke(
                        max(1, dp(1f)),
                        if (canTakeover) {
                            ColorUtils.setAlphaComponent(palette.accent, if (palette.isDark) 125 else 90)
                        } else {
                            palette.innerPillStroke
                        }
                    )
                }
            }

            takeoverExitPill?.background = GradientDrawable().apply {
                shape = GradientDrawable.RECTANGLE
                cornerRadius = dpF(99f)
                setColor(palette.emerald)
                setStroke(max(1, dp(1f)), ColorUtils.setAlphaComponent(Color.WHITE, 90))
            }
        } else {
            dockedLabelText?.text = virtualDockLabel(
                displayId = boundDisplayId,
                steps = stepCount.get(),
                stopped = stopped,
                paused = paused,
                interactive = takingOver
            )
            dockedLabelText?.setTextColor(palette.inkPrimary)
        }
    }

    private fun pulseActionToast(message: String) {
        val tv = actionToastText ?: return
        val clean = message.trim()
        if (clean.isEmpty()) return
        actionToastHideRunnable?.let { mainHandler.removeCallbacks(it) }
        tv.text = clean
        tv.animate().cancel()
        tv.animate().alpha(1f).setDuration(140L).start()
        val hideTask = Runnable {
            tv.animate().alpha(0f).setDuration(320L).start()
        }
        actionToastHideRunnable = hideTask
        mainHandler.postDelayed(hideTask, 2_400L)
    }

    private fun animateWindowTo(targetX: Int, targetY: Int) {
        val root = container ?: return
        val wm = attachedWm ?: return
        val lp = layoutParams ?: return
        val startX = lp.x
        val startY = lp.y
        if (startX == targetX && startY == targetY) return

        snapAnimator?.cancel()
        val anim = ValueAnimator.ofFloat(0f, 1f).apply {
            duration = 200L
            interpolator = DecelerateInterpolator(1.75f)
            addUpdateListener { va ->
                if (container !== root) return@addUpdateListener
                val f = va.animatedFraction
                lp.x = (startX + (targetX - startX) * f).roundToInt()
                lp.y = (startY + (targetY - startY) * f).roundToInt()
                runCatching { wm.updateViewLayout(root, lp) }
            }
        }
        snapAnimator = anim
        anim.start()
    }

    private fun ensurePulseLoop() {
        if (pulseLoopRunning || container == null) return
        pulseLoopRunning = true
        Choreographer.getInstance().postFrameCallback(pulseCallback)
    }

    // -------------------------------------------------------------------------
    // Viewport Standby Shimmer & Live Normalized Gesture FX Subviews
    // -------------------------------------------------------------------------

    private class StandbyShimmerView(
        context: Context,
        private var palette: LiquidGlassOverlayKit.GlassPalette
    ) : FrameLayout(context) {
        private var phase = 0f
        private val paint = Paint(Paint.ANTI_ALIAS_FLAG)

        init {
            setWillNotDraw(false)
        }

        fun updatePalette(p: LiquidGlassOverlayKit.GlassPalette) {
            palette = p
            invalidate()
        }

        fun tickPhase(p: Float) {
            if (visibility == VISIBLE) {
                phase = p
                invalidate()
            }
        }

        override fun onDraw(canvas: Canvas) {
            val w = width.toFloat()
            val h = height.toFloat()
            if (w <= 1f || h <= 1f) return
            val bgTop = if (palette.isDark) Color.parseColor("#111B24") else Color.parseColor("#E6EFF5")
            val bgBot = if (palette.isDark) Color.parseColor("#0B1218") else Color.parseColor("#D9E6EE")
            paint.shader = LinearGradient(0f, 0f, 0f, h, bgTop, bgBot, Shader.TileMode.CLAMP)
            canvas.drawRect(0f, 0f, w, h, paint)

            val cx = w * (0.2f + 0.6f * (0.5f + 0.5f * kotlin.math.sin(phase * Math.PI.toFloat() * 2f)))
            paint.shader = android.graphics.RadialGradient(
                cx,
                h * 0.45f,
                max(w, h) * 0.55f,
                ColorUtils.setAlphaComponent(palette.accent, if (palette.isDark) 42 else 28),
                Color.TRANSPARENT,
                Shader.TileMode.CLAMP
            )
            canvas.drawRect(0f, 0f, w, h, paint)
        }
    }

    private class VirtualGestureFxView(
        context: Context,
        private var palette: LiquidGlassOverlayKit.GlassPalette
    ) : View(context) {

        private data class NormTap(
            val nx: Float,
            val ny: Float,
            val isLong: Boolean,
            val startMs: Long,
            val ttlMs: Long
        )

        private data class NormSwipe(
            val nx1: Float,
            val ny1: Float,
            val nx2: Float,
            val ny2: Float,
            val startMs: Long,
            val ttlMs: Long
        )

        private val taps = ArrayList<NormTap>(4)
        private val swipes = ArrayList<NormSwipe>(4)
        private var typeBadge: String? = null
        private var typeUntilMs = 0L

        private val fxPaint = Paint(Paint.ANTI_ALIAS_FLAG)
        private val trailPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            strokeCap = Paint.Cap.ROUND
        }
        private val swipePath = Path()
        private val badgeRect = RectF()
        private val textPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
            textSize = LiquidGlassOverlayKit.dpF(context, 10.5f)
        }

        fun updatePalette(p: LiquidGlassOverlayKit.GlassPalette) {
            palette = p
            invalidate()
        }

        fun clearAll() {
            taps.clear()
            swipes.clear()
            typeBadge = null
        }

        fun emitTap(nx: Float, ny: Float, label: String?, isLong: Boolean, durationMs: Long) {
            if (taps.size >= 5) taps.removeAt(0)
            taps.add(NormTap(nx, ny, isLong, SystemClock.uptimeMillis(), max(480L, durationMs + 320L)))
            invalidate()
        }

        fun emitSwipe(nx1: Float, ny1: Float, nx2: Float, ny2: Float, durationMs: Long) {
            if (swipes.size >= 4) swipes.removeAt(0)
            swipes.add(NormSwipe(nx1, ny1, nx2, ny2, SystemClock.uptimeMillis(), max(520L, durationMs + 280L)))
            invalidate()
        }

        fun emitTypeBadge(text: String) {
            typeBadge = text
            typeUntilMs = SystemClock.uptimeMillis() + 950L
            invalidate()
        }

        override fun onDraw(canvas: Canvas) {
            val w = width.toFloat()
            val h = height.toFloat()
            if (w <= 2f || h <= 2f) return
            val now = SystemClock.uptimeMillis()
            var active = false

            val tIt = taps.iterator()
            while (tIt.hasNext()) {
                val t = tIt.next()
                val el = now - t.startMs
                if (el >= t.ttlMs) {
                    tIt.remove()
                    continue
                }
                active = true
                val frac = (el.toFloat() / t.ttlMs.toFloat()).coerceIn(0f, 1f)
                val fade = (1f - frac) * (1f - frac)
                val px = t.nx * w
                val py = t.ny * h
                val maxR = LiquidGlassOverlayKit.dpF(context, if (t.isLong) 22f else 17f)
                val r = LiquidGlassOverlayKit.dpF(context, 5f) + (maxR - LiquidGlassOverlayKit.dpF(context, 5f)) * frac

                fxPaint.style = Paint.Style.FILL
                fxPaint.color = ColorUtils.setAlphaComponent(palette.accent, (76 * fade).roundToInt())
                canvas.drawCircle(px, py, r * 0.5f, fxPaint)

                fxPaint.style = Paint.Style.STROKE
                fxPaint.strokeWidth = LiquidGlassOverlayKit.dpF(context, 1.8f)
                fxPaint.color = ColorUtils.setAlphaComponent(palette.accent, (225 * fade).roundToInt())
                canvas.drawCircle(px, py, r, fxPaint)
            }

            val sIt = swipes.iterator()
            while (sIt.hasNext()) {
                val s = sIt.next()
                val el = now - s.startMs
                if (el >= s.ttlMs) {
                    sIt.remove()
                    continue
                }
                active = true
                val frac = (el.toFloat() / s.ttlMs.toFloat()).coerceIn(0f, 1f)
                val head = (frac * 1.4f).coerceIn(0f, 1f)
                val fade = (1f - frac).coerceIn(0f, 1f)
                val sx = s.nx1 * w
                val sy = s.ny1 * h
                val hx = sx + (s.nx2 * w - sx) * head
                val hy = sy + (s.ny2 * h - sy) * head

                trailPaint.strokeWidth = LiquidGlassOverlayKit.dpF(context, 3.2f)
                trailPaint.pathEffect = DashPathEffect(floatArrayOf(12f, 0f), 0f)
                trailPaint.shader = LinearGradient(
                    sx, sy, hx, hy,
                    ColorUtils.setAlphaComponent(palette.accent, (24 * fade).roundToInt()),
                    ColorUtils.setAlphaComponent(palette.accent, (215 * fade).roundToInt()),
                    Shader.TileMode.CLAMP
                )
                swipePath.reset()
                swipePath.moveTo(sx, sy)
                swipePath.lineTo(hx, hy)
                canvas.drawPath(swipePath, trailPaint)

                fxPaint.style = Paint.Style.FILL
                fxPaint.color = ColorUtils.setAlphaComponent(palette.accent, (225 * fade).roundToInt())
                canvas.drawCircle(hx, hy, LiquidGlassOverlayKit.dpF(context, 4f), fxPaint)
            }

            val badge = typeBadge
            if (badge != null && now < typeUntilMs) {
                active = true
                val fade = ((typeUntilMs - now) / 240f).coerceIn(0f, 1f)
                val tw = textPaint.measureText(badge)
                val pad = LiquidGlassOverlayKit.dpF(context, 8f)
                val bw = min(w - pad * 2f, tw + pad * 2f)
                val bh = LiquidGlassOverlayKit.dpF(context, 22f)
                val left = (w - bw) / 2f
                val top = LiquidGlassOverlayKit.dpF(context, 8f)
                badgeRect.set(left, top, left + bw, top + bh)
                fxPaint.style = Paint.Style.FILL
                fxPaint.color = Color.argb((185 * fade).roundToInt(), 12, 22, 30)
                canvas.drawRoundRect(badgeRect, bh / 2f, bh / 2f, fxPaint)
                textPaint.color = Color.argb((255 * fade).roundToInt(), 255, 255, 255)
                val base = top + bh / 2f - (textPaint.descent() + textPaint.ascent()) / 2f
                canvas.drawText(badge, left + pad, base, textPaint)
            }

            if (active) postInvalidateOnAnimation()
        }
    }
}
