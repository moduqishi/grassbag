package dev.grassbag.grassbag

import android.animation.Animator
import android.animation.AnimatorListenerAdapter
import android.animation.ValueAnimator
import android.annotation.SuppressLint
import android.app.Dialog
import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.DashPathEffect
import android.graphics.LinearGradient
import android.graphics.Matrix
import android.graphics.Outline
import android.graphics.Paint
import android.graphics.Path
import android.graphics.PixelFormat
import android.graphics.RadialGradient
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
import android.text.InputType
import android.text.TextUtils
import android.util.TypedValue
import android.view.Choreographer
import android.view.ContextThemeWrapper
import android.view.Display
import android.view.Gravity
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.ScaleGestureDetector
import android.view.Surface
import android.view.TextureView
import android.view.VelocityTracker
import android.view.View
import android.view.ViewConfiguration
import android.view.ViewOutlineProvider
import android.view.Window
import android.view.WindowInsets
import android.view.WindowManager
import android.view.animation.DecelerateInterpolator
import android.view.animation.OvershootInterpolator
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputMethodManager
import android.widget.EditText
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
 * Pure, JVM-testable Apple iOS 27 optical geometry, 3-mode state machine, and takeover policy
 * for [VirtualDisplayMonitorOverlay]. Free of Android runtime dependencies so JUnit tests can
 * deterministically verify every geometric, state, and safety invariant.
 */
internal object VirtualMonitorUiPolicy {

    const val HARDWARE_BLUR_RADIUS_DP = 34f
    const val CAPSULE_HEIGHT_DP = 44f
    const val CAPSULE_RADIUS_DP = 22f
    const val PIP_OUTER_RADIUS_DP = 24f
    const val PIP_BEZEL_PAD_DP = 6f
    const val EXPANDED_OUTER_RADIUS_DP = 26f
    const val EXPANDED_BEZEL_PAD_DP = 8f
    const val MINI_SIRI_RIM_WIDTH_DP = 2.0f

    enum class MonitorForm {
        MINIMIZED_CAPSULE,
        PIP_MONITOR,
        EXPANDED_TAKEOVER
    }

    data class ConcentricSpec(
        val outerRadiusDp: Float,
        val bezelPaddingDp: Float,
        val innerViewportRadiusDp: Float
    )

    /** Strict Apple concentric corner radius rule: innerRadius = outerRadius - bezelPadding. */
    fun concentricInnerRadiusDp(outerRadiusDp: Float, bezelPaddingDp: Float): Float =
        (outerRadiusDp - bezelPaddingDp).coerceAtLeast(0f)

    fun specForForm(form: MonitorForm): ConcentricSpec = when (form) {
        MonitorForm.MINIMIZED_CAPSULE -> ConcentricSpec(
            outerRadiusDp = CAPSULE_RADIUS_DP,
            bezelPaddingDp = 0f,
            innerViewportRadiusDp = 0f
        )
        MonitorForm.PIP_MONITOR -> ConcentricSpec(
            outerRadiusDp = PIP_OUTER_RADIUS_DP,
            bezelPaddingDp = PIP_BEZEL_PAD_DP,
            innerViewportRadiusDp = concentricInnerRadiusDp(PIP_OUTER_RADIUS_DP, PIP_BEZEL_PAD_DP)
        )
        MonitorForm.EXPANDED_TAKEOVER -> ConcentricSpec(
            outerRadiusDp = EXPANDED_OUTER_RADIUS_DP,
            bezelPaddingDp = EXPANDED_BEZEL_PAD_DP,
            innerViewportRadiusDp = concentricInnerRadiusDp(EXPANDED_OUTER_RADIUS_DP, EXPANDED_BEZEL_PAD_DP)
        )
    }

    /**
     * Resolves the restrained outer edge rim glow for the virtual monitor glass frame:
     *  - Running automatically -> mini 5-color Apple Siri silk marquee
     *  - Paused / AI takeover requested / interactive direct touch -> warm-gold breathing aura
     *  - Stopped or completed -> none
     */
    fun resolveRimGlowMode(
        stopped: Boolean,
        paused: Boolean,
        takeoverNeeded: Boolean,
        interactive: Boolean,
        completed: Boolean
    ): LiquidGlassOverlayKit.RimGlowMode = when {
        stopped || completed -> LiquidGlassOverlayKit.RimGlowMode.NONE
        paused || takeoverNeeded || interactive -> LiquidGlassOverlayKit.RimGlowMode.TAKEOVER_AMBER
        else -> LiquidGlassOverlayKit.RimGlowMode.SIRI_RUNNING
    }

    /**
     * Snaps the floating PiP monitor cleanly into one of the four safe screen corners without
     * overlapping the top status bar or bottom system gesture bar.
     */
    fun snapPipToSafeCorner(
        rawLeftX: Int,
        rawTopY: Int,
        windowWidth: Int,
        windowHeight: Int,
        screenWidth: Int,
        screenHeight: Int,
        safeTop: Int,
        safeBottom: Int,
        marginPx: Int,
        velocityXPerSec: Float = 0f,
        velocityYPerSec: Float = 0f
    ): Pair<Int, Int> {
        val minX = marginPx
        val maxX = (screenWidth - windowWidth - marginPx).coerceAtLeast(minX)
        val minY = safeTop + marginPx
        val maxY = (screenHeight - safeBottom - windowHeight - marginPx).coerceAtLeast(minY)

        val projectedCenterX = rawLeftX + windowWidth * 0.5f + velocityXPerSec * 0.08f
        val projectedCenterY = rawTopY + windowHeight * 0.5f + velocityYPerSec * 0.08f
        val targetX = if (projectedCenterX < screenWidth * 0.5f) minX else maxX
        val usableMidY = safeTop + (screenHeight - safeTop - safeBottom) * 0.5f
        val targetY = if (projectedCenterY < usableMidY) minY else maxY
        return targetX.coerceIn(minX, maxX) to targetY.coerceIn(minY, maxY)
    }

    /**
     * Computes centered bounds for the spacious [MonitorForm.EXPANDED_TAKEOVER] glass window
     * strictly inside safe vertical and horizontal insets.
     */
    fun computeExpandedWindowOrigin(
        windowWidth: Int,
        windowHeight: Int,
        screenWidth: Int,
        screenHeight: Int,
        safeTop: Int,
        safeBottom: Int,
        marginPx: Int
    ): Pair<Int, Int> {
        val x = ((screenWidth - windowWidth) / 2).coerceIn(marginPx, (screenWidth - windowWidth - marginPx).coerceAtLeast(marginPx))
        val usableH = (screenHeight - safeTop - safeBottom).coerceAtLeast(windowHeight)
        val idealY = safeTop + ((usableH - windowHeight) / 2)
        val minY = safeTop + marginPx
        val maxY = (screenHeight - safeBottom - windowHeight - marginPx).coerceAtLeast(minY)
        return x to idealY.coerceIn(minY, maxY)
    }

    /**
     * Pure deterministic 3-mode & takeover state machine for [VirtualDisplayMonitorOverlay].
     */
    class StateMachine {
        var form: MonitorForm = MonitorForm.PIP_MONITOR
            private set
        var paused: Boolean = false
            private set
        var aiTakeoverNeeded: Boolean = false
            private set
        var interactive: Boolean = false
            private set
        var takeoverReason: String? = null
            private set
        var pendingSupplementNote: String? = null
            private set

        val isTakeoverOrPaused: Boolean
            get() = paused || aiTakeoverNeeded || interactive

        fun minimizeToCapsule() {
            form = MonitorForm.MINIMIZED_CAPSULE
            interactive = false
        }

        fun expandToPip() {
            form = MonitorForm.PIP_MONITOR
            interactive = false
        }

        fun enterExpandedTakeover(
            reason: String? = null,
            initiatedByAi: Boolean = false,
            canDirectTouch: Boolean = true,
            pauseAutomation: Boolean = true
        ) {
            form = MonitorForm.EXPANDED_TAKEOVER
            interactive = canDirectTouch
            if (pauseAutomation || initiatedByAi) {
                paused = true
            }
            if (initiatedByAi) {
                aiTakeoverNeeded = true
            }
            val cleanReason = reason?.trim()?.takeIf { it.isNotEmpty() }
            if (cleanReason != null) {
                takeoverReason = cleanReason
            } else if (aiTakeoverNeeded && takeoverReason.isNullOrBlank()) {
                takeoverReason = "遇到需要人工确认或验证的步骤，请直接在下方虚拟屏完成"
            } else if (paused && takeoverReason.isNullOrBlank()) {
                takeoverReason = "已暂停后台自动操作，你可以直接在下方虚拟屏触控操作"
            }
        }

        fun pauseFromQuickControl(reason: String? = null) {
            paused = true
            if (takeoverReason.isNullOrBlank()) {
                takeoverReason = reason?.trim()?.takeIf { it.isNotEmpty() }
                    ?: "已暂停后台自动操作，完成后可一键交还 AI 继续"
            }
        }

        fun resumeFromQuickControl(): String? = handBackToAi(optionalNote = null, collapseExpanded = false)

        fun queueSupplementNote(raw: String?): String? {
            val clean = SupplementInputSanitizer.sanitize(raw).text ?: return null
            pendingSupplementNote = clean
            return clean
        }

        /**
         * Hands control back to AI, clears pause/takeover/interactive flags, returns any
         * sanitized note to dispatch, and smoothly collapses [MonitorForm.EXPANDED_TAKEOVER]
         * back to [MonitorForm.PIP_MONITOR] (while keeping [MonitorForm.MINIMIZED_CAPSULE] docked).
         */
        fun handBackToAi(
            optionalNote: String? = null,
            collapseExpanded: Boolean = true
        ): String? {
            val explicit = SupplementInputSanitizer.sanitize(optionalNote).text
            val noteToSend = explicit ?: pendingSupplementNote
            pendingSupplementNote = null
            paused = false
            aiTakeoverNeeded = false
            interactive = false
            takeoverReason = null
            if (collapseExpanded && form == MonitorForm.EXPANDED_TAKEOVER) {
                form = MonitorForm.PIP_MONITOR
            }
            return noteToSend
        }

        fun reset() {
            form = MonitorForm.PIP_MONITOR
            paused = false
            aiTakeoverNeeded = false
            interactive = false
            takeoverReason = null
            pendingSupplementNote = null
        }
    }
}

/**
 * GrassBag Apple iOS 27 Optical Liquid Glass Virtual Screen Monitor & Interactive Takeover Overlay.
 *
 * Flagship Unified Visual & Interaction System (1:1 parity with PR #153 v4):
 *  - Shares [LiquidGlassOverlayKit] WWDC25 AGSL continuous superellipse optics + Android 12+
 *    `Window.setBackgroundBlurRadius(34dp)` real clipped hardware background blur (gracefully
 *    falling back on API < 31, never enabling full-screen `FLAG_BLUR_BEHIND`).
 *  - Strict Apple Concentric Corner Radii:
 *     * `PIP_MONITOR`: `24dp` outer − `6dp` inset = `18dp` inner viewport radius
 *     * `EXPANDED_TAKEOVER`: `26dp` outer − `8dp` inset = `18dp` inner viewport radius
 *     * `MINIMIZED_CAPSULE`: `44dp` Dynamic Island micro-capsule (`22dp` pill radius)
 *  - Restrained `2.0dp` outer silk rim glow: 5-color Apple Siri AGSL marquee while AI operates
 *    in the background, transitioning smoothly to a soft warm-gold breathing glow during pause /
 *    human takeover.
 *  - Keeps its live [TextureView] mounted continuously across all 3 forms so `SurfaceTexture`
 *    never detaches and there is zero black-frame flash.
 *  - Preserves 100% of `f195c72d` & `f8eee8ea` concurrency & Surface ownership safety invariants.
 */
class VirtualDisplayMonitorOverlay private constructor(private val appContext: Context) {

    enum class DisplayMode {
        MONITOR,
        DOCKED_RIGHT,
        DOCKED_LEFT
    }

    enum class SizeTier(val viewportWidthDp: Float) {
        COMPACT(158f),
        STANDARD(196f),
        LARGE(248f);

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

        private const val HARDWARE_BLUR_RADIUS_DP = VirtualMonitorUiPolicy.HARDWARE_BLUR_RADIUS_DP
        private const val OUTER_RADIUS_DP = VirtualMonitorUiPolicy.PIP_OUTER_RADIUS_DP
        private const val BEZEL_PAD_DP = VirtualMonitorUiPolicy.PIP_BEZEL_PAD_DP
        private const val INNER_VIEWPORT_RADIUS_DP = 18f // Concentric: 24dp - 6dp = 18dp
        private const val EXPANDED_OUTER_RADIUS_DP = VirtualMonitorUiPolicy.EXPANDED_OUTER_RADIUS_DP
        private const val EXPANDED_BEZEL_PAD_DP = VirtualMonitorUiPolicy.EXPANDED_BEZEL_PAD_DP
        private const val HEADER_HEIGHT_DP = 36f
        private const val EXPANDED_HEADER_HEIGHT_DP = 38f
        private const val PIP_FOOTER_HEIGHT_DP = 34f
        private const val DOCK_HEIGHT_DP = VirtualMonitorUiPolicy.CAPSULE_HEIGHT_DP
        private const val INPUT_DOCK_MIN_HEIGHT_DP = 50f
        private const val SCREEN_MARGIN_DP = 10f
        private const val DOCK_IDLE_TUCK_MS = 4_200L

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
    private var monitorDialog: Dialog? = null
    private var monitorWindowBgDrawable: GradientDrawable? = null
    private var monitorHardwareBlurActive: Boolean = false
    private var palette: LiquidGlassOverlayKit.GlassPalette = LiquidGlassOverlayKit.readPalette(appContext)

    // Persistent child hierarchy (never destroyed across 3-mode transitions so TextureView never detaches!)
    private var miniPhoneColumn: LinearLayout? = null
    private var headerRowView: LinearLayout? = null
    private var headerMedallion: LiquidGlassOverlayKit.StateMedallionView? = null
    private var headerTitleText: TextView? = null
    private var headerStepChip: TextView? = null
    private var headerDockBtn: LiquidGlassOverlayKit.ConcentricDiscButton? = null
    private var headerExpandBtn: LiquidGlassOverlayKit.ConcentricDiscButton? = null
    private var headerCollapsePipBtn: LiquidGlassOverlayKit.ConcentricDiscButton? = null
    private var headerCloseBtn: LiquidGlassOverlayKit.ConcentricDiscButton? = null

    // Conditional warm-gold AI takeover banner (visible in EXPANDED_TAKEOVER when paused/takeover needed)
    private var expandedTakeoverBanner: LinearLayout? = null
    private var expandedTakeoverHandIcon: LiquidGlassOverlayKit.SfGlyphView? = null
    private var expandedTakeoverTitleText: TextView? = null
    private var expandedTakeoverReasonText: TextView? = null
    private var expandedTakeoverSubHintText: TextView? = null

    private var viewportContainer: FrameLayout? = null
    private var viewportCornerRadiusPx: Float = 0f
    private var textureView: TextureView? = null
    private var ownedSurface: PreviewSurface? = null
    private var fxOverlay: VirtualGestureFxView? = null

    // Field name `standbyOverlay` is verified via reflection by `android_virtual_first_frame_fixture.kt`!
    private var standbyOverlay: View? = null
    private var standbyTitleText: TextView? = null
    private var actionToastText: TextView? = null

    // Subtle floating virtual navigation micro-rail inside bottom-right of canvas during EXPANDED_TAKEOVER
    private var canvasMicroNavRow: LinearLayout? = null
    private var canvasNavBackBtn: LiquidGlassOverlayKit.ConcentricDiscButton? = null
    private var canvasNavHomeBtn: LiquidGlassOverlayKit.ConcentricDiscButton? = null
    private var canvasNavHandoffBtn: LiquidGlassOverlayKit.ConcentricDiscButton? = null

    // Form B (PIP_MONITOR) ultra-light footer
    private var pipFooterRow: LinearLayout? = null
    private var pipStatusText: TextView? = null
    private var pipPauseBtn: LiquidGlassOverlayKit.ConcentricDiscButton? = null
    private var pipSupplementBtn: LiquidGlassOverlayKit.ConcentricDiscButton? = null

    // Form C (EXPANDED_TAKEOVER) supplement trigger + unified semantic action bar
    private var expandedControlsCol: LinearLayout? = null
    private var expandedSupplementSlot: LinearLayout? = null
    private var expandedSupplementHintText: TextView? = null
    private var expandedSupplementIconView: LiquidGlassOverlayKit.SfGlyphView? = null
    private var expandedOperatingActionsRow: LinearLayout? = null
    private var expandedPauseTakeoverPill: LinearLayout? = null
    private var expandedShrinkPipPill: LinearLayout? = null
    private var expandedOpStopPill: LinearLayout? = null
    private var expandedTakeoverActionsCol: LinearLayout? = null
    private var expandedHandBackPrimaryBtn: LinearLayout? = null
    private var expandedSecondaryShrinkPill: LinearLayout? = null
    private var expandedSecondaryStopPill: LinearLayout? = null

    // Form A (MINIMIZED_CAPSULE) Dynamic Island 44dp micro-capsule row
    private var dockedCapsuleRow: LinearLayout? = null
    private var dockedMedallion: LiquidGlassOverlayKit.StateMedallionView? = null
    private var dockedLabelText: TextView? = null
    private var dockedExpandPipBtn: LiquidGlassOverlayKit.ConcentricDiscButton? = null
    private var dockedPauseBtn: LiquidGlassOverlayKit.ConcentricDiscButton? = null
    private var dockedHandBackPill: LinearLayout? = null

    // Zero-obstruction 50dp keyboard-attached Liquid Glass supplement input dock
    private val supplementInputController = FloatingCapsuleInputController()
    private var supplementDialog: Dialog? = null
    private var supplementSurface: LiquidGlassOverlayKit.LiquidGlassSurfaceView? = null
    private var supplementEditText: EditText? = null
    private var supplementSendBtn: LiquidGlassOverlayKit.ConcentricDiscButton? = null
    private var supplementCloseBtn: LiquidGlassOverlayKit.ConcentricDiscButton? = null

    private var snapAnimator: ValueAnimator? = null
    private var actionToastHideRunnable: Runnable? = null
    private var dockTuckRunnable: Runnable? = null
    private var holdPollRunnable: Runnable? = null
    private val holdToStop = PhoneOverlayGeometry.HoldToStopTracker(holdDurationMs = 950L)

    private val uiState = VirtualMonitorUiPolicy.StateMachine()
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

    private var takeoverListenerRegistered = false
    private val takeoverStateListener: (PhoneOverlayController.Companion.TakeoverStateEvent) -> Unit = { ev ->
        mainHandler.post {
            if (container == null) return@post
            if (ev.takeoverNeeded) {
                enterExpandedTakeoverOnMain(
                    reason = ev.reason,
                    initiatedByAi = true,
                    syncPhoneOverlay = false
                )
            } else if (!ev.paused && uiState.aiTakeoverNeeded) {
                uiState.handBackToAi(optionalNote = null, collapseExpanded = true)
                MainHudPauseGeneration.shared.setLatch(interactiveMode, false)
                transitionForm(uiState.form, animate = true)
            } else {
                refreshChromeState()
            }
        }
    }

    private var pulseLoopRunning = false
    private val pulseCallback: Choreographer.FrameCallback = object : Choreographer.FrameCallback {
        private var lastNs = 0L
        override fun doFrame(frameTimeNanos: Long) {
            if (!pulseLoopGate.beginFrame(shouldRunPulseLoop())) {
                pulseLoopRunning = false
                return
            }
            if (frameTimeNanos - lastNs >= 33_000_000L) {
                lastNs = frameTimeNanos
                val phase = ((SystemClock.uptimeMillis() % 2800L).toFloat() / 2800f)
                container?.rimGlowPhase = phase
                headerMedallion?.pulsePhase = phase
                dockedMedallion?.pulsePhase = phase
                (standbyOverlay as? StandbyShimmerView)?.tickPhase(phase)
            }
            pulseLoopRunning = pulseLoopGate.finishFrame(shouldRunPulseLoop())
        }
    }
    private val pulseLoopGate = OverlayPulseLoopGate(
        postFrame = { Choreographer.getInstance().postFrameCallback(pulseCallback) },
        removeFrame = { runCatching { Choreographer.getInstance().removeFrameCallback(pulseCallback) } }
    )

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

    fun isDocked(): Boolean = uiState.form == VirtualMonitorUiPolicy.MonitorForm.MINIMIZED_CAPSULE

    fun isInteractive(): Boolean = interactiveMode.get()

    internal fun currentForm(): VirtualMonitorUiPolicy.MonitorForm = uiState.form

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
                    transitionForm(VirtualMonitorUiPolicy.MonitorForm.PIP_MONITOR, animate = true)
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
            uiState.reset()
            MainHudPauseGeneration.shared.setLatch(interactiveMode, false)
        }

        if (container != null) {
            if (expandFromDock && isDocked()) {
                transitionForm(VirtualMonitorUiPolicy.MonitorForm.PIP_MONITOR, animate = true)
            } else {
                updateViewportDimensions()
                refreshChromeState()
            }
            if (!actionLabel.isNullOrBlank()) pulseActionToast(currentActionLabel)
            return
        }

        mode = DisplayMode.MONITOR
        uiState.expandToPip()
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
            mode = if (toRight) DisplayMode.DOCKED_RIGHT else DisplayMode.DOCKED_LEFT
            uiState.minimizeToCapsule()
            transitionForm(VirtualMonitorUiPolicy.MonitorForm.MINIMIZED_CAPSULE, animate = true)
        }
    }

    fun requestTakeover(
        reason: String? = null,
        initiatedByAi: Boolean = true,
        expandWindow: Boolean = true
    ) {
        mainHandler.post {
            if (container == null) return@post
            if (expandWindow) {
                enterExpandedTakeoverOnMain(
                    reason = reason,
                    initiatedByAi = initiatedByAi,
                    syncPhoneOverlay = true
                )
            } else {
                uiState.pauseFromQuickControl(reason)
                MainHudPauseGeneration.shared.transition {
                    SafetyGate.setPaused(true)
                }
                PhoneOverlayController.peekInstance()?.syncPausedState(true)
                refreshChromeState()
                relayoutCurrentWindow()
            }
        }
    }

    fun handBackToAi(optionalNote: String? = null) {
        mainHandler.post {
            if (container == null) return@post
            handBackToAiOnMain(optionalNote)
        }
    }

    fun collapseToPip() {
        mainHandler.post {
            if (container == null) return@post
            collapseToPipOnMain()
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
            if (isDocked()) relayoutCurrentWindow()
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
            pulseActionToast("输入 · $short")
        }
    }

    fun refreshTheme() {
        mainHandler.post {
            palette = LiquidGlassOverlayKit.readPalette(appContext)
            val root = container ?: return@post
            root.palette = palette
            headerMedallion?.palette = palette
            headerDockBtn?.palette = palette
            headerExpandBtn?.palette = palette
            headerCollapsePipBtn?.palette = palette
            headerCloseBtn?.palette = palette
            pipPauseBtn?.palette = palette
            pipSupplementBtn?.palette = palette
            dockedMedallion?.palette = palette
            dockedExpandPipBtn?.palette = palette
            dockedPauseBtn?.palette = palette
            supplementSurface?.palette = palette
            supplementSendBtn?.palette = palette
            supplementCloseBtn?.palette = palette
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
        dismissSupplementDockOnMain(FloatingCapsuleInputController.DismissReason.HIDE_OR_DESTROY)
        if (takeoverListenerRegistered) {
            takeoverListenerRegistered = false
            PhoneOverlayController.removeTakeoverStateListener(takeoverStateListener)
        }
        val dlg = monitorDialog
        monitorDialog = null
        monitorWindowBgDrawable = null
        monitorHardwareBlurActive = false
        if (dlg != null) {
            runCatching { dlg.dismiss() }
        }
        uiState.reset()
        fxOverlay?.clearAll()
        fxOverlay = null
        standbyOverlay = null
        standbyTitleText = null
        actionToastText = null
        miniPhoneColumn = null
        headerRowView = null
        headerMedallion = null
        headerTitleText = null
        headerStepChip = null
        headerDockBtn = null
        headerExpandBtn = null
        headerCollapsePipBtn = null
        headerCloseBtn = null
        expandedTakeoverBanner = null
        expandedTakeoverHandIcon = null
        expandedTakeoverTitleText = null
        expandedTakeoverReasonText = null
        expandedTakeoverSubHintText = null
        viewportContainer = null
        canvasMicroNavRow = null
        canvasNavBackBtn = null
        canvasNavHomeBtn = null
        canvasNavHandoffBtn = null
        pipFooterRow = null
        pipStatusText = null
        pipPauseBtn = null
        pipSupplementBtn = null
        expandedControlsCol = null
        expandedSupplementSlot = null
        expandedSupplementHintText = null
        expandedSupplementIconView = null
        expandedOperatingActionsRow = null
        expandedPauseTakeoverPill = null
        expandedShrinkPipPill = null
        expandedOpStopPill = null
        expandedTakeoverActionsCol = null
        expandedHandBackPrimaryBtn = null
        expandedSecondaryShrinkPill = null
        expandedSecondaryStopPill = null
        dockedCapsuleRow = null
        dockedMedallion = null
        dockedLabelText = null
        dockedExpandPipBtn = null
        dockedPauseBtn = null
        dockedHandBackPill = null
    }

    private fun cancelTimers() {
        stopPulseLoop()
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
    // Window Target, Hardware Blur Dialog & Screen Geometry Helpers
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

    private fun resolvePipViewportDimensions(bounds: ScreenBounds): Pair<Int, Int> {
        val minVw = dp(148f)
        val maxVw = min(dp(260f), (bounds.width * 0.66f).roundToInt().coerceAtLeast(minVw))
        val baseVw = if (customViewportWidthPx > 0) customViewportWidthPx else dp(sizeTier.viewportWidthDp)
        var vw = baseVw.coerceIn(minVw, maxVw)
        val aspect = (virtualH.toFloat() / virtualW.coerceAtLeast(1).toFloat()).coerceIn(1.35f, 2.25f)
        var vh = (vw * aspect).roundToInt()

        val maxAllowedVh = (bounds.height - bounds.safeTop - bounds.safeBottom - dp(156f)).coerceAtLeast(dp(210f))
        if (vh > maxAllowedVh) {
            vh = maxAllowedVh
            vw = (vh / aspect).roundToInt().coerceAtLeast(minVw)
        }
        return vw to vh
    }

    private fun resolveExpandedViewportDimensions(bounds: ScreenBounds, showTakeoverBanner: Boolean): Pair<Int, Int> {
        val bezelPad = dp(EXPANDED_BEZEL_PAD_DP)
        val panelW = min(dp(344f), bounds.width - dp(24f)).coerceAtLeast(dp(260f))
        val maxVw = (panelW - bezelPad * 2).coerceAtLeast(dp(220f))
        val aspect = (virtualH.toFloat() / virtualW.coerceAtLeast(1).toFloat()).coerceIn(1.35f, 2.25f)

        // Reserve clean vertical room for top header, optional takeover banner, supplement slot & action bar.
        val chromeReserveDp = EXPANDED_HEADER_HEIGHT_DP +
            (if (showTakeoverBanner) 86f else 6f) +
            (if (uiState.isTakeoverOrPaused) 142f else 98f) +
            EXPANDED_BEZEL_PAD_DP * 2f + 26f
        val maxVh = (bounds.height - bounds.safeTop - bounds.safeBottom - dp(chromeReserveDp))
            .coerceAtLeast(dp(260f))

        var vw = maxVw
        var vh = (vw * aspect).roundToInt()
        if (vh > maxVh) {
            vh = maxVh
            vw = (vh / aspect).roundToInt().coerceIn(dp(196f), maxVw)
        }
        return vw to vh
    }

    private fun applyMonitorCornerRadius(radiusPx: Float) {
        container?.cornerRadiusPx = radiusPx
        monitorWindowBgDrawable?.cornerRadius = radiusPx
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && monitorHardwareBlurActive) {
            runCatching {
                monitorDialog?.window?.setBackgroundBlurRadius(dp(HARDWARE_BLUR_RADIUS_DP))
            }
        }
    }

    private fun applyMonitorWindowLayout(lp: WindowManager.LayoutParams) {
        LiquidGlassOverlayKit.ensureClearOverlayWindow(lp)
        val dlg = monitorDialog
        if (dlg != null) {
            runCatching {
                dlg.window?.attributes = lp
            }
            return
        }
        val wm = attachedWm ?: return
        val root = container ?: return
        runCatching { wm.updateViewLayout(root, lp) }
    }

    private fun pillDrawable(fillColor: Int, strokeColor: Int, radiusPx: Float): GradientDrawable =
        GradientDrawable().apply {
            shape = GradientDrawable.RECTANGLE
            cornerRadius = radiusPx
            setColor(fillColor)
            setStroke(max(1, dp(0.75f)), strokeColor)
        }

    // -------------------------------------------------------------------------
    // Mounting the iOS 27 Optical Liquid Glass 3-Mode Hierarchy
    // -------------------------------------------------------------------------

    @SuppressLint("ClickableViewAccessibility")
    private fun mountWindow() {
        val target = resolveWindowTarget() ?: return
        val dispId = boundDisplayId
        if (dispId <= Display.DEFAULT_DISPLAY || VirtualDisplayController.activeDisplayId() != dispId) return

        palette = LiquidGlassOverlayKit.readPalette(appContext)
        val bounds = readScreenBounds(target.wm)
        val (vw, vh) = resolvePipViewportDimensions(bounds)
        val bezelPad = dp(BEZEL_PAD_DP)

        val root = LiquidGlassOverlayKit.LiquidGlassSurfaceView(
            context = target.context,
            palette = palette,
            cornerRadiusPx = dpF(OUTER_RADIUS_DP)
        ).apply {
            elevation = dpF(12f)
            rimGlowWidthDp = VirtualMonitorUiPolicy.MINI_SIRI_RIM_WIDTH_DP
            rimGlowMode = LiquidGlassOverlayKit.RimGlowMode.SIRI_RUNNING
        }

        // 1. Unified Monitor Column (serves both Form B PIP_MONITOR and Form C EXPANDED_TAKEOVER)
        val phoneCol = LinearLayout(target.context).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(bezelPad, bezelPad, bezelPad, bezelPad)
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.WRAP_CONTENT
            )
        }

        val headerBar = buildMiniPhoneHeader(target.context)
        headerRowView = headerBar
        phoneCol.addView(headerBar)

        val takeoverBanner = buildExpandedTakeoverBanner(target.context)
        expandedTakeoverBanner = takeoverBanner
        phoneCol.addView(takeoverBanner)

        val vpFrame = buildMiniPhoneViewport(target.context, dispId, vw, vh)
        viewportContainer = vpFrame
        phoneCol.addView(vpFrame)

        val pipFooter = buildPipFooterRow(target.context)
        pipFooterRow = pipFooter
        phoneCol.addView(pipFooter)

        val expandedCol = buildExpandedControlsColumn(target.context)
        expandedControlsCol = expandedCol
        phoneCol.addView(expandedCol)

        miniPhoneColumn = phoneCol
        root.addView(phoneCol)

        // 2. Form A Dynamic Island 44dp Minimized Micro-Capsule (sibling inside root; TextureView never detaches!)
        val dockRow = buildDockedCapsuleRow(target.context)
        dockedCapsuleRow = dockRow
        root.addView(dockRow)

        val totalW = vw + bezelPad * 2
        val totalH = vh + dp(HEADER_HEIGHT_DP) + dp(PIP_FOOTER_HEIGHT_DP) + bezelPad * 2 + dp(8f)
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
            bounds.safeTop + dp(56f)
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
        applyFormLayoutImmediate(bounds)
        refreshChromeState()

        var mountedViaDialog = false
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            mountedViaDialog = runCatching {
                val themedCtx = ContextThemeWrapper(target.context, android.R.style.Theme_Translucent_NoTitleBar)
                val bgDrawable = GradientDrawable().apply {
                    shape = GradientDrawable.RECTANGLE
                    setColor(Color.TRANSPARENT)
                    cornerRadius = root.cornerRadiusPx
                }
                val dlg = Dialog(themedCtx, android.R.style.Theme_Translucent_NoTitleBar)
                dlg.requestWindowFeature(Window.FEATURE_NO_TITLE)
                dlg.setCancelable(false)
                dlg.setCanceledOnTouchOutside(false)
                // Install content view FIRST so PhoneWindow creates mDecor before setBackgroundBlurRadius!
                dlg.setContentView(
                    root,
                    FrameLayout.LayoutParams(
                        FrameLayout.LayoutParams.MATCH_PARENT,
                        FrameLayout.LayoutParams.WRAP_CONTENT
                    )
                )
                val win = dlg.window ?: error("Dialog window unavailable")
                win.setType(target.type)
                win.setDimAmount(0f)
                win.clearFlags(
                    WindowManager.LayoutParams.FLAG_DIM_BEHIND or
                        WindowManager.LayoutParams.FLAG_BLUR_BEHIND
                )
                win.setBackgroundDrawable(bgDrawable)
                win.setBackgroundBlurRadius(dp(HARDWARE_BLUR_RADIUS_DP))
                root.elevation = 0f
                root.hardwareBlurActive = true
                win.attributes = lp
                dlg.show()
                win.attributes = lp
                monitorDialog = dlg
                monitorWindowBgDrawable = bgDrawable
                monitorHardwareBlurActive = true
                true
            }.onFailure {
                (root.parent as? android.view.ViewGroup)?.removeView(root)
                root.hardwareBlurActive = false
                monitorDialog = null
                monitorWindowBgDrawable = null
                monitorHardwareBlurActive = false
            }.getOrDefault(false)
        }

        val mountedOk = if (mountedViaDialog) {
            true
        } else {
            root.hardwareBlurActive = false
            monitorHardwareBlurActive = false
            runCatching {
                target.wm.addView(root, lp)
                true
            }.getOrDefault(false)
        }

        if (mountedOk) {
            if (!takeoverListenerRegistered) {
                takeoverListenerRegistered = true
                PhoneOverlayController.addTakeoverStateListener(takeoverStateListener)
            }
            root.alpha = 0f
            root.scaleX = 0.90f
            root.scaleY = 0.90f
            root.animate()
                .alpha(1f)
                .scaleX(1f)
                .scaleY(1f)
                .setDuration(220L)
                .setInterpolator(OvershootInterpolator(0.82f))
                .start()
            syncPulseLoop()
            pulseActionToast(currentActionLabel)
        } else {
            cancelTimers()
            container = null
            layoutParams = null
            attachedWm = null
            detachPreviewSurfaceLocked()
            clearSubViewRefs()
        }
    }

    // -------------------------------------------------------------------------
    // Header Builders (Clean 2-Button PiP Header & Single-Button Expanded Header)
    // -------------------------------------------------------------------------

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

        // Left: PR #153 v4 parity rotating Siri aurora micro-ring / SF status glyph
        val medallion = LiquidGlassOverlayKit.StateMedallionView(ctx, palette).apply {
            minimalDotMode = true
            medallionDiameterDp = 18f
            layoutParams = LinearLayout.LayoutParams(dp(26f), dp(26f)).apply {
                marginEnd = dp(5f)
            }
        }
        headerMedallion = medallion
        row.addView(medallion)

        val titleTv = TextView(ctx).apply {
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.6f)
            typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            setTextColor(palette.inkPrimary)
        }
        headerTitleText = titleTv
        row.addView(titleTv)

        // Expanded-mode subtle step chip (hidden in compact PiP so header stays ultra-clean)
        val stepChip = TextView(ctx).apply {
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 11.0f)
            typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
            setTextColor(palette.inkSecondary)
            setPadding(dp(8f), dp(3f), dp(8f), dp(3f))
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            ).apply {
                marginStart = dp(6f)
                marginEnd = dp(6f)
            }
            visibility = View.GONE
        }
        headerStepChip = stepChip
        row.addView(stepChip)

        // PiP Header Button 1: Minimize into 44dp Dynamic Island Micro-Capsule (30dp SF disc)
        val dockBtn = LiquidGlassOverlayKit.ConcentricDiscButton(
            context = ctx,
            palette = palette,
            glyph = LiquidGlassOverlayKit.Glyph.MINIMIZE_PILL,
            discDiameterDp = 30f
        ).apply {
            layoutParams = LinearLayout.LayoutParams(dp(32f), dp(34f)).apply {
                marginEnd = dp(4f)
            }
            contentDescription = "收起为微胶囊"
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

        // PiP Header Button 2: Expand to Full Interactive Takeover Window (30dp SF disc)
        val expandBtn = LiquidGlassOverlayKit.ConcentricDiscButton(
            context = ctx,
            palette = palette,
            glyph = LiquidGlassOverlayKit.Glyph.EXPAND_FULL,
            discDiameterDp = 30f
        ).apply {
            layoutParams = LinearLayout.LayoutParams(dp(32f), dp(34f))
            contentDescription = "放大接管"
            setOnClickListener {
                LiquidGlassOverlayKit.performTickHaptic(this)
                enterExpandedTakeoverOnMain(
                    reason = null,
                    initiatedByAi = false,
                    syncPhoneOverlay = true
                )
            }
        }
        headerExpandBtn = expandBtn
        row.addView(expandBtn)

        // Expanded Header Single Button: Collapse Back to PiP Window (30dp SF disc)
        val collapsePipBtn = LiquidGlassOverlayKit.ConcentricDiscButton(
            context = ctx,
            palette = palette,
            glyph = LiquidGlassOverlayKit.Glyph.MINIMIZE_PILL,
            discDiameterDp = 30f
        ).apply {
            layoutParams = LinearLayout.LayoutParams(dp(32f), dp(34f))
            contentDescription = "缩回小窗"
            visibility = View.GONE
            setOnClickListener {
                LiquidGlassOverlayKit.performTickHaptic(this)
                collapseToPipOnMain()
            }
        }
        headerCollapsePipBtn = collapsePipBtn
        row.addView(collapsePipBtn)

        // Ownership-bound close anchor (kept GONE from visual header to preserve ultra-clean
        // 2-button PiP & 1-button Expanded bars; invoked by "结束任务" semantic pill).
        val closeBtn = LiquidGlassOverlayKit.ConcentricDiscButton(
            context = ctx,
            palette = palette,
            glyph = LiquidGlassOverlayKit.Glyph.CLOSE,
            discDiameterDp = 30f
        ).apply {
            layoutParams = LinearLayout.LayoutParams(dp(30f), dp(32f))
            visibility = View.GONE
            contentDescription = "关闭虚拟屏"
            setOnClickListener { closeFromMonitorUi(this) }
        }
        headerCloseBtn = closeBtn
        row.addView(closeBtn)

        // Header is always draggable to reposition the floating PiP window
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
        viewportCornerRadiusPx = dpF(INNER_VIEWPORT_RADIUS_DP)
        val frame = FrameLayout(ctx).apply {
            layoutParams = LinearLayout.LayoutParams(vw, vh).apply {
                gravity = Gravity.CENTER_HORIZONTAL
            }
            background = GradientDrawable().apply {
                shape = GradientDrawable.RECTANGLE
                cornerRadius = viewportCornerRadiusPx
                setColor(Color.parseColor("#0B1117"))
            }
            clipToOutline = true
            outlineProvider = object : ViewOutlineProvider() {
                override fun getOutline(view: View, outline: Outline) {
                    outline.setRoundRect(0, 0, view.width, view.height, viewportCornerRadiusPx)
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

            override fun onSurfaceTextureSizeChanged(st: SurfaceTexture, width: Int, height: Int) {
                if (isCurrent(st)) {
                    // Preserve the virtual display producer's native buffer resolution across
                    // PiP <-> Minimized Capsule (1x1) <-> Expanded Takeover layout resizes so
                    // VirtualDisplayFrameRelay always fills 100% of the rounded viewport cleanly.
                    st.setDefaultBufferSize(virtualW.coerceAtLeast(320), virtualH.coerceAtLeast(480))
                }
            }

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
                setStroke(max(1, dp(0.75f)), Color.argb(68, 255, 255, 255))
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

        // Subtle translucent floating virtual nav micro-pill inside bottom-right of canvas
        // during EXPANDED_TAKEOVER (Back / Home / Handoff to main screen)
        val microNav = LinearLayout(ctx).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(dp(4f), dp(3f), dp(4f), dp(3f))
            background = GradientDrawable().apply {
                shape = GradientDrawable.RECTANGLE
                cornerRadius = dpF(99f)
                setColor(Color.argb(156, 12, 18, 28))
                setStroke(max(1, dp(0.65f)), Color.argb(64, 255, 255, 255))
            }
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.WRAP_CONTENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.BOTTOM or Gravity.END
            ).apply {
                marginEnd = dp(8f)
                bottomMargin = dp(8f)
            }
            visibility = View.GONE
        }

        val darkGlassPalette = palette.copy(
            isDark = true,
            inkPrimary = Color.WHITE,
            innerPillFill = Color.argb(38, 255, 255, 255),
            innerPillStroke = Color.argb(58, 255, 255, 255)
        )
        val navBack = LiquidGlassOverlayKit.ConcentricDiscButton(
            context = ctx,
            palette = darkGlassPalette,
            glyph = LiquidGlassOverlayKit.Glyph.BACK,
            discDiameterDp = 26f
        ).apply {
            layoutParams = LinearLayout.LayoutParams(dp(30f), dp(30f))
            contentDescription = "虚拟屏返回"
            setOnClickListener {
                LiquidGlassOverlayKit.performTickHaptic(this)
                val id = boundDisplayId
                touchExecutor.execute {
                    VirtualDisplayController.injectSystemKey("back", expectedDisplayId = id)
                }
            }
        }
        canvasNavBackBtn = navBack
        microNav.addView(navBack)

        val navHome = LiquidGlassOverlayKit.ConcentricDiscButton(
            context = ctx,
            palette = darkGlassPalette,
            glyph = LiquidGlassOverlayKit.Glyph.HOME,
            discDiameterDp = 26f
        ).apply {
            layoutParams = LinearLayout.LayoutParams(dp(30f), dp(30f)).apply {
                marginStart = dp(2f)
            }
            contentDescription = "虚拟屏主页"
            setOnClickListener {
                LiquidGlassOverlayKit.performTickHaptic(this)
                val id = boundDisplayId
                touchExecutor.execute {
                    VirtualDisplayController.injectSystemKey("home", expectedDisplayId = id)
                }
            }
        }
        canvasNavHomeBtn = navHome
        microNav.addView(navHome)

        val navHandoff = LiquidGlassOverlayKit.ConcentricDiscButton(
            context = ctx,
            palette = darkGlassPalette,
            glyph = LiquidGlassOverlayKit.Glyph.HANDOFF_MAIN,
            discDiameterDp = 26f
        ).apply {
            layoutParams = LinearLayout.LayoutParams(dp(30f), dp(30f)).apply {
                marginStart = dp(2f)
            }
            contentDescription = "切回主屏"
            setOnClickListener { triggerBringToMainScreen(this) }
        }
        canvasNavHandoffBtn = navHandoff
        microNav.addView(navHandoff)

        canvasMicroNavRow = microNav
        frame.addView(microNav)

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
    // Form C Warm-Gold Takeover Banner, Form B Slim Footer & Form C Semantic Action Bar
    // -------------------------------------------------------------------------

    private fun buildExpandedTakeoverBanner(ctx: Context): LinearLayout {
        val card = LinearLayout(ctx).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            ).apply {
                bottomMargin = dp(8f)
            }
            setPadding(dp(11f), dp(9f), dp(11f), dp(9f))
            visibility = View.GONE
        }

        val topRow = LinearLayout(ctx).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        val handIcon = LiquidGlassOverlayKit.SfGlyphView(
            context = ctx,
            glyph = LiquidGlassOverlayKit.Glyph.TAKEOVER_HAND,
            tintColor = palette.amber,
            strokeWidthDp = 1.75f
        ).apply {
            layoutParams = LinearLayout.LayoutParams(dp(16f), dp(16f)).apply {
                marginEnd = dp(6f)
            }
        }
        expandedTakeoverHandIcon = handIcon
        topRow.addView(handIcon)

        val titleTv = TextView(ctx).apply {
            text = "需要你接管操作"
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.8f)
            typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
            setTextColor(palette.amber)
        }
        expandedTakeoverTitleText = titleTv
        topRow.addView(titleTv)
        card.addView(topRow)

        val reasonTv = TextView(ctx).apply {
            text = "遇到需要人工确认的步骤，请直接在下方虚拟屏完成"
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.2f)
            typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
            setTextColor(palette.inkPrimary)
            maxLines = 2
            ellipsize = TextUtils.TruncateAt.END
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            ).apply {
                topMargin = dp(4f)
            }
        }
        expandedTakeoverReasonText = reasonTv
        card.addView(reasonTv)

        val hintTv = TextView(ctx).apply {
            text = "已自动挂起虚拟屏内 AI 自动点击与截屏"
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 11.0f)
            setTextColor(palette.inkSecondary)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            ).apply {
                topMargin = dp(2f)
            }
        }
        expandedTakeoverSubHintText = hintTv
        card.addView(hintTv)

        return card
    }

    private fun buildPipFooterRow(ctx: Context): LinearLayout {
        val row = LinearLayout(ctx).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                dp(PIP_FOOTER_HEIGHT_DP)
            ).apply {
                topMargin = dp(4f)
            }
            setPadding(dp(8f), 0, dp(2f), 0)
        }

        val statusTv = TextView(ctx).apply {
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f).apply {
                marginEnd = dp(6f)
            }
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 11.2f)
            typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            setTextColor(palette.inkSecondary)
        }
        pipStatusText = statusTv
        row.addView(statusTv)

        // Slim quick Pause / Resume disc
        val pauseBtn = LiquidGlassOverlayKit.ConcentricDiscButton(
            context = ctx,
            palette = palette,
            glyph = LiquidGlassOverlayKit.Glyph.PAUSE,
            discDiameterDp = 26f
        ).apply {
            layoutParams = LinearLayout.LayoutParams(dp(30f), dp(PIP_FOOTER_HEIGHT_DP)).apply {
                marginEnd = dp(3f)
            }
            contentDescription = "暂停或继续"
            setOnClickListener {
                LiquidGlassOverlayKit.performTickHaptic(this)
                togglePauseOnMain()
            }
        }
        pipPauseBtn = pauseBtn
        row.addView(pauseBtn)

        // Slim quick Supplement Input disc (opens zero-obstruction 50dp keyboard dock)
        val supplementBtn = LiquidGlassOverlayKit.ConcentricDiscButton(
            context = ctx,
            palette = palette,
            glyph = LiquidGlassOverlayKit.Glyph.KEYBOARD,
            discDiameterDp = 26f
        ).apply {
            layoutParams = LinearLayout.LayoutParams(dp(30f), dp(PIP_FOOTER_HEIGHT_DP))
            contentDescription = "补充一句要求"
            setOnClickListener {
                LiquidGlassOverlayKit.performTickHaptic(this)
                openSupplementDockOnMain()
            }
        }
        pipSupplementBtn = supplementBtn
        row.addView(supplementBtn)

        return row
    }

    private fun buildExpandedControlsColumn(ctx: Context): LinearLayout {
        val col = LinearLayout(ctx).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            ).apply {
                topMargin = dp(8f)
            }
            visibility = View.GONE
        }

        // Single-line optional supplement / hand-back note trigger slot (zero keyboard occlusion)
        val supplementSlot = LinearLayout(ctx).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                dp(36f)
            )
            setPadding(dp(12f), 0, dp(10f), 0)
            setOnClickListener {
                LiquidGlassOverlayKit.performTickHaptic(this)
                openSupplementDockOnMain()
            }
        }
        val slotHint = TextView(ctx).apply {
            text = "随时补充一句要求或附言…"
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.0f)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            setTextColor(palette.inkSecondary)
        }
        expandedSupplementHintText = slotHint
        supplementSlot.addView(slotHint)

        val slotIcon = LiquidGlassOverlayKit.SfGlyphView(
            context = ctx,
            glyph = LiquidGlassOverlayKit.Glyph.KEYBOARD,
            tintColor = palette.inkSecondary,
            strokeWidthDp = 1.65f
        ).apply {
            layoutParams = LinearLayout.LayoutParams(dp(16f), dp(16f))
        }
        expandedSupplementIconView = slotIcon
        supplementSlot.addView(slotIcon)
        expandedSupplementSlot = supplementSlot
        col.addView(supplementSlot)

        // Operating bottom semantic action row: Pause/Takeover · Collapse to PiP · End Task
        val operatingRow = LinearLayout(ctx).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            ).apply {
                topMargin = dp(8f)
            }
        }

        val pauseTakeoverPill = buildSemanticPill(
            ctx = ctx,
            glyph = LiquidGlassOverlayKit.Glyph.PAUSE,
            label = "暂停 / 接管",
            tintColor = palette.inkPrimary,
            fillColor = palette.innerPillFill,
            strokeColor = palette.innerPillStroke
        ) {
            LiquidGlassOverlayKit.performTickHaptic(it)
            enterExpandedTakeoverOnMain(
                reason = "已暂停后台自动操控，可直接在上方虚拟屏触控操作",
                initiatedByAi = false,
                syncPhoneOverlay = true
            )
        }.apply {
            layoutParams = LinearLayout.LayoutParams(0, dp(36f), 1.15f)
        }
        expandedPauseTakeoverPill = pauseTakeoverPill
        operatingRow.addView(pauseTakeoverPill)

        val shrinkPipPill = buildSemanticPill(
            ctx = ctx,
            glyph = null,
            label = "缩回小窗",
            tintColor = palette.inkPrimary,
            fillColor = palette.innerPillFill,
            strokeColor = palette.innerPillStroke
        ) {
            LiquidGlassOverlayKit.performTickHaptic(it)
            collapseToPipOnMain()
        }.apply {
            layoutParams = LinearLayout.LayoutParams(0, dp(36f), 0.90f).apply {
                marginStart = dp(7f)
            }
        }
        expandedShrinkPipPill = shrinkPipPill
        operatingRow.addView(shrinkPipPill)

        val opStopPill = buildSemanticPill(
            ctx = ctx,
            glyph = LiquidGlassOverlayKit.Glyph.STOP,
            label = "结束任务",
            tintColor = palette.rose,
            fillColor = ColorUtils.setAlphaComponent(palette.rose, if (palette.isDark) 38 else 24),
            strokeColor = ColorUtils.setAlphaComponent(palette.rose, if (palette.isDark) 105 else 78)
        ) {
            triggerEndVirtualTask(it)
        }.apply {
            layoutParams = LinearLayout.LayoutParams(0, dp(36f), 0.95f).apply {
                marginStart = dp(7f)
            }
        }
        expandedOpStopPill = opStopPill
        operatingRow.addView(opStopPill)
        expandedOperatingActionsRow = operatingRow
        col.addView(operatingRow)

        // Takeover / Paused bottom semantic action column:
        // Primary full-width: "我已完成，交还 AI 继续" (with SF sparkles glyph)
        // Secondary balanced row: "缩回小窗" + "结束任务"
        val takeoverActions = LinearLayout(ctx).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            ).apply {
                topMargin = dp(8f)
            }
            visibility = View.GONE
        }

        val handBackPrimary = buildSemanticPill(
            ctx = ctx,
            glyph = LiquidGlassOverlayKit.Glyph.HAND_BACK_AI,
            label = "我已完成，交还 AI 继续",
            tintColor = Color.WHITE,
            fillColor = palette.accent,
            strokeColor = ColorUtils.setAlphaComponent(Color.WHITE, 96),
            bold = true
        ) {
            LiquidGlassOverlayKit.performTickHaptic(it)
            handBackToAiOnMain(optionalNote = null)
        }.apply {
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                dp(40f)
            )
        }
        expandedHandBackPrimaryBtn = handBackPrimary
        takeoverActions.addView(handBackPrimary)

        val secondaryRow = LinearLayout(ctx).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            ).apply {
                topMargin = dp(7f)
            }
        }

        val secondaryShrink = buildSemanticPill(
            ctx = ctx,
            glyph = null,
            label = "缩回小窗",
            tintColor = palette.inkPrimary,
            fillColor = palette.innerPillFill,
            strokeColor = palette.innerPillStroke
        ) {
            LiquidGlassOverlayKit.performTickHaptic(it)
            collapseToPipOnMain()
        }.apply {
            layoutParams = LinearLayout.LayoutParams(0, dp(34f), 1.05f)
        }
        expandedSecondaryShrinkPill = secondaryShrink
        secondaryRow.addView(secondaryShrink)

        val secondaryStop = buildSemanticPill(
            ctx = ctx,
            glyph = LiquidGlassOverlayKit.Glyph.STOP,
            label = "结束任务",
            tintColor = palette.rose,
            fillColor = ColorUtils.setAlphaComponent(palette.rose, if (palette.isDark) 38 else 24),
            strokeColor = ColorUtils.setAlphaComponent(palette.rose, if (palette.isDark) 105 else 78)
        ) {
            triggerEndVirtualTask(it)
        }.apply {
            layoutParams = LinearLayout.LayoutParams(0, dp(34f), 0.95f).apply {
                marginStart = dp(7f)
            }
        }
        expandedSecondaryStopPill = secondaryStop
        secondaryRow.addView(secondaryStop)
        takeoverActions.addView(secondaryRow)

        expandedTakeoverActionsCol = takeoverActions
        col.addView(takeoverActions)

        return col
    }

    private fun buildSemanticPill(
        ctx: Context,
        glyph: LiquidGlassOverlayKit.Glyph?,
        label: String,
        tintColor: Int,
        fillColor: Int,
        strokeColor: Int,
        bold: Boolean = false,
        onClick: (View) -> Unit
    ): LinearLayout = LinearLayout(ctx).apply {
        orientation = LinearLayout.HORIZONTAL
        gravity = Gravity.CENTER
        setPadding(dp(11f), 0, dp(11f), 0)
        background = pillDrawable(fillColor, strokeColor, dpF(99f))
        if (glyph != null) {
            val icon = LiquidGlassOverlayKit.SfGlyphView(
                context = ctx,
                glyph = glyph,
                tintColor = tintColor,
                strokeWidthDp = 1.75f
            ).apply {
                layoutParams = LinearLayout.LayoutParams(dp(14f), dp(14f)).apply {
                    marginEnd = dp(5f)
                }
            }
            addView(icon)
        }
        val tv = TextView(ctx).apply {
            text = label
            setTextSize(TypedValue.COMPLEX_UNIT_SP, if (bold) 13.0f else 12.0f)
            typeface = Typeface.create("sans-serif-medium", if (bold) Typeface.BOLD else Typeface.NORMAL)
            setTextColor(tintColor)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
        }
        addView(tv)
        setOnClickListener(onClick)
    }

    private fun applySemanticPillStyle(
        pill: LinearLayout?,
        tintColor: Int,
        fillColor: Int,
        strokeColor: Int
    ) {
        if (pill == null) return
        pill.background = pillDrawable(fillColor, strokeColor, dpF(99f))
        for (i in 0 until pill.childCount) {
            when (val child = pill.getChildAt(i)) {
                is TextView -> child.setTextColor(tintColor)
                is LiquidGlassOverlayKit.SfGlyphView -> child.tintColor = tintColor
            }
        }
    }

    // -------------------------------------------------------------------------
    // Form A · Dynamic Island 44dp Minimized Micro-Capsule
    // -------------------------------------------------------------------------

    @SuppressLint("ClickableViewAccessibility")
    private fun buildDockedCapsuleRow(ctx: Context): LinearLayout {
        val row = LinearLayout(ctx).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(dp(8f), 0, dp(6f), 0)
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.WRAP_CONTENT,
                dp(DOCK_HEIGHT_DP)
            )
            visibility = View.GONE
        }

        // Left: 18dp rotating Siri aurora micro-ring / SF state icon
        val med = LiquidGlassOverlayKit.StateMedallionView(ctx, palette).apply {
            minimalDotMode = true
            medallionDiameterDp = 18f
            layoutParams = LinearLayout.LayoutParams(dp(26f), dp(DOCK_HEIGHT_DP)).apply {
                marginEnd = dp(5f)
            }
        }
        dockedMedallion = med
        row.addView(med)

        // Middle: Concise single-line summary ("虚拟屏 · 步骤摘要")
        val labelTv = TextView(ctx).apply {
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f).apply {
                marginEnd = dp(7f)
            }
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.8f)
            typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            setTextColor(palette.inkPrimary)
        }
        dockedLabelText = labelTv
        row.addView(labelTv)

        // Right Control 1: Spacious 30dp SF circular button -> Expand PiP / Takeover
        val expandPipBtn = LiquidGlassOverlayKit.ConcentricDiscButton(
            context = ctx,
            palette = palette,
            glyph = LiquidGlassOverlayKit.Glyph.PIP_RESTORE,
            discDiameterDp = 30f
        ).apply {
            layoutParams = LinearLayout.LayoutParams(dp(33f), dp(DOCK_HEIGHT_DP)).apply {
                marginEnd = dp(4f)
            }
            contentDescription = "展开小窗"
            setOnClickListener {
                LiquidGlassOverlayKit.performTickHaptic(this)
                if (uiState.aiTakeoverNeeded) {
                    enterExpandedTakeoverOnMain(
                        reason = uiState.takeoverReason,
                        initiatedByAi = true,
                        syncPhoneOverlay = false
                    )
                } else {
                    collapseToPipOnMain()
                }
            }
        }
        dockedExpandPipBtn = expandPipBtn
        row.addView(expandPipBtn)

        // Right Control 2 (Running): Spacious 30dp SF circular button -> Pause / Takeover
        val pauseBtn = LiquidGlassOverlayKit.ConcentricDiscButton(
            context = ctx,
            palette = palette,
            glyph = LiquidGlassOverlayKit.Glyph.PAUSE,
            discDiameterDp = 30f
        ).apply {
            layoutParams = LinearLayout.LayoutParams(dp(33f), dp(DOCK_HEIGHT_DP))
            contentDescription = "暂停或人工接管"
            setOnClickListener {
                LiquidGlassOverlayKit.performTickHaptic(this)
                enterExpandedTakeoverOnMain(
                    reason = "已暂停后台自动操控，可直接在虚拟屏中操作",
                    initiatedByAi = false,
                    syncPhoneOverlay = true
                )
            }
        }
        dockedPauseBtn = pauseBtn
        row.addView(pauseBtn)

        // Right Control 2' (Takeover / Paused): High-contrast primary pill "[✨ 交还 AI]"
        val handBackPill = LinearLayout(ctx).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                dp(30f)
            )
            setPadding(dp(10f), 0, dp(10f), 0)
            background = pillDrawable(
                palette.accent,
                ColorUtils.setAlphaComponent(Color.WHITE, 96),
                dpF(15f)
            )
            visibility = View.GONE
            setOnClickListener {
                LiquidGlassOverlayKit.performTickHaptic(this)
                handBackToAiOnMain(optionalNote = null)
            }
        }
        val hbIcon = LiquidGlassOverlayKit.SfGlyphView(
            context = ctx,
            glyph = LiquidGlassOverlayKit.Glyph.HAND_BACK_AI,
            tintColor = Color.WHITE,
            strokeWidthDp = 1.6f
        ).apply {
            layoutParams = LinearLayout.LayoutParams(dp(13f), dp(13f)).apply {
                marginEnd = dp(4f)
            }
        }
        handBackPill.addView(hbIcon)
        val hbLabel = TextView(ctx).apply {
            text = "交还 AI"
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.0f)
            typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
            setTextColor(Color.WHITE)
            maxLines = 1
        }
        handBackPill.addView(hbLabel)
        dockedHandBackPill = handBackPill
        row.addView(handBackPill)

        attachDockedCapsuleTouchHandler(med)
        attachDockedCapsuleTouchHandler(labelTv)
        attachDockedCapsuleTouchHandler(row)
        return row
    }

    // -------------------------------------------------------------------------
    // Zero-Obstruction 50dp Keyboard-Attached Supplement Input Dock
    // -------------------------------------------------------------------------

    private fun openSupplementDockOnMain() {
        if (container == null || supplementInputController.isInputOpen) return
        val target = resolveWindowTarget() ?: return
        val bounds = readScreenBounds(target.wm)

        val plan = supplementInputController.openInput(
            currentForm = PhoneOverlayGeometry.HudForm.CAPSULE,
            currentAnchor = PhoneOverlayGeometry.HorizontalAnchor.CENTER,
            currentYFraction = 0.08f
        )
        if (plan.suspendPhoneAutomation) {
            SafetyGate.setSupplementInputActive(true)
        }

        val ctx = target.context
        val surface = LiquidGlassOverlayKit.LiquidGlassSurfaceView(
            context = ctx,
            palette = palette,
            cornerRadiusPx = dpF(25f)
        ).apply {
            auraTone = LiquidGlassOverlayKit.StatusTone.PAUSED
            rimGlowMode = LiquidGlassOverlayKit.RimGlowMode.TAKEOVER_AMBER
            rimGlowWidthDp = 1.8f
        }

        val row = LinearLayout(ctx).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.WRAP_CONTENT
            )
            minimumHeight = dp(INPUT_DOCK_MIN_HEIGHT_DP)
            setPadding(dp(13f), dp(6f), dp(7f), dp(6f))
        }

        val dot = View(ctx).apply {
            layoutParams = LinearLayout.LayoutParams(dp(7f), dp(7f)).apply {
                marginEnd = dp(9f)
            }
            background = GradientDrawable().apply {
                shape = GradientDrawable.OVAL
                setColor(palette.amber)
            }
        }
        row.addView(dot)

        val edit = object : EditText(ctx) {
            override fun onKeyPreIme(keyCode: Int, event: KeyEvent?): Boolean {
                if (keyCode == KeyEvent.KEYCODE_BACK && event?.action == KeyEvent.ACTION_UP) {
                    dismissSupplementDockOnMain(FloatingCapsuleInputController.DismissReason.BACK_KEY)
                    return true
                }
                return super.onKeyPreIme(keyCode, event)
            }
        }.apply {
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
            background = null
            hint = if (uiState.isTakeoverOrPaused) {
                "补充一句附言，交还 AI 时一起发送…"
            } else {
                "随时补充要求或纠正下一步…"
            }
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 13.5f)
            setTextColor(palette.inkPrimary)
            setHintTextColor(palette.inkTertiary)
            minHeight = dp(36f)
            maxLines = 2
            gravity = Gravity.CENTER_VERTICAL
            isFocusable = true
            isFocusableInTouchMode = true
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_CAP_SENTENCES
            imeOptions = EditorInfo.IME_ACTION_SEND or EditorInfo.IME_FLAG_NO_EXTRACT_UI
            setPadding(0, dp(4f), dp(6f), dp(4f))
            uiState.pendingSupplementNote?.let { existing ->
                setText(existing)
                setSelection(existing.length)
            }
            setOnEditorActionListener { _, actionId, event ->
                val isEnterSend = actionId == EditorInfo.IME_ACTION_SEND ||
                    actionId == EditorInfo.IME_ACTION_DONE ||
                    (event != null && event.keyCode == KeyEvent.KEYCODE_ENTER && event.action == KeyEvent.ACTION_DOWN)
                if (isEnterSend) {
                    submitSupplementDockOnMain()
                    true
                } else {
                    false
                }
            }
        }
        supplementEditText = edit
        row.addView(edit)

        val sendBtn = LiquidGlassOverlayKit.ConcentricDiscButton(
            context = ctx,
            palette = palette,
            glyph = LiquidGlassOverlayKit.Glyph.SEND,
            discDiameterDp = 32f
        ).apply {
            isPrimarySolid = true
            highlightColorOverride = palette.accent
            layoutParams = LinearLayout.LayoutParams(dp(38f), dp(38f))
            contentDescription = "发送补充要求"
            setOnClickListener {
                LiquidGlassOverlayKit.performTickHaptic(this)
                submitSupplementDockOnMain()
            }
        }
        supplementSendBtn = sendBtn
        row.addView(sendBtn)

        val closeBtn = LiquidGlassOverlayKit.ConcentricDiscButton(
            context = ctx,
            palette = palette,
            glyph = LiquidGlassOverlayKit.Glyph.CLOSE,
            discDiameterDp = 26f
        ).apply {
            layoutParams = LinearLayout.LayoutParams(dp(34f), dp(36f))
            contentDescription = "收起输入框"
            setOnClickListener {
                LiquidGlassOverlayKit.performTickHaptic(this)
                dismissSupplementDockOnMain(FloatingCapsuleInputController.DismissReason.CLOSE_BUTTON)
            }
        }
        supplementCloseBtn = closeBtn
        row.addView(closeBtn)

        surface.addView(row)
        supplementSurface = surface

        val dockWidth = min(dp(360f), bounds.width - dp(20f)).coerceAtLeast(dp(260f))
        val lp = WindowManager.LayoutParams(
            dockWidth,
            WindowManager.LayoutParams.WRAP_CONTENT,
            target.type,
            plan.windowFlags,
            PixelFormat.TRANSLUCENT
        ).apply {
            gravity = Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL
            y = dp(10f)
            softInputMode = plan.softInputMode
            LiquidGlassOverlayKit.ensureClearOverlayWindow(this)
        }

        val themedCtx = ContextThemeWrapper(ctx, android.R.style.Theme_Translucent_NoTitleBar)
        val dlg = object : Dialog(themedCtx, android.R.style.Theme_Translucent_NoTitleBar) {
            override fun onTouchEvent(event: MotionEvent): Boolean {
                if (event.actionMasked == MotionEvent.ACTION_OUTSIDE) {
                    dismissSupplementDockOnMain(FloatingCapsuleInputController.DismissReason.OUTSIDE_TOUCH)
                    return true
                }
                return super.onTouchEvent(event)
            }
        }
        dlg.requestWindowFeature(Window.FEATURE_NO_TITLE)
        dlg.setCancelable(false)
        dlg.setCanceledOnTouchOutside(false)
        dlg.setContentView(
            surface,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.WRAP_CONTENT
            )
        )
        val win = dlg.window
        if (win != null) {
            win.setType(target.type)
            win.setDimAmount(0f)
            win.clearFlags(
                WindowManager.LayoutParams.FLAG_DIM_BEHIND or
                    WindowManager.LayoutParams.FLAG_BLUR_BEHIND
            )
            val bg = GradientDrawable().apply {
                shape = GradientDrawable.RECTANGLE
                setColor(Color.TRANSPARENT)
                cornerRadius = dpF(25f)
            }
            win.setBackgroundDrawable(bg)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                runCatching {
                    win.setBackgroundBlurRadius(dp(HARDWARE_BLUR_RADIUS_DP))
                    surface.hardwareBlurActive = true
                }
            }
            win.attributes = lp
        }

        runCatching {
            dlg.show()
            win?.attributes = lp
            supplementDialog = dlg
            edit.requestFocus()
            showSoftKeyboardReliably(edit)
        }.onFailure {
            supplementInputController.dismissInput(FloatingCapsuleInputController.DismissReason.HIDE_OR_DESTROY)
            SafetyGate.setSupplementInputActive(false)
            supplementDialog = null
            supplementSurface = null
            supplementEditText = null
        }
    }

    private fun submitSupplementDockOnMain() {
        val raw = supplementEditText?.text?.toString()
        val outcome = supplementInputController.submitInstruction(
            rawText = raw,
            nowMs = SystemClock.uptimeMillis()
        )
        when (outcome) {
            is FloatingCapsuleInputController.SubmitOutcome.Rejected -> {
                if (outcome.reason == "blank" || outcome.reason == "empty") {
                    pulseActionToast("请输入补充内容后再发送")
                }
                return
            }
            is FloatingCapsuleInputController.SubmitOutcome.Accepted -> {
                val note = outcome.text
                closeSupplementWindowAndIme()
                SafetyGate.setSupplementInputActive(false)
                if (uiState.isTakeoverOrPaused) {
                    uiState.queueSupplementNote(note)
                    refreshChromeState()
                    pulseActionToast("已保存附言 · 交还 AI 时将一并发送")
                } else {
                    mainHandler.postDelayed({
                        PhoneOverlayController.getInstance(appContext).handBackToAi(optionalNote = note)
                    }, outcome.closePlan.dispatchDelayMs.coerceAtLeast(0L))
                    pulseActionToast("已补充给后台 AI")
                }
            }
        }
    }

    private fun dismissSupplementDockOnMain(reason: FloatingCapsuleInputController.DismissReason) {
        val plan = supplementInputController.dismissInput(reason)
        closeSupplementWindowAndIme()
        if (plan?.resumePhoneAutomation == true || reason == FloatingCapsuleInputController.DismissReason.HIDE_OR_DESTROY) {
            SafetyGate.setSupplementInputActive(false)
        }
    }

    private fun closeSupplementWindowAndIme() {
        val edit = supplementEditText
        if (edit != null) {
            runCatching {
                val imm = appContext.getSystemService(Context.INPUT_METHOD_SERVICE) as? InputMethodManager
                imm?.hideSoftInputFromWindow(edit.windowToken, 0)
            }
            edit.clearFocus()
        }
        val dlg = supplementDialog
        supplementDialog = null
        supplementSurface = null
        supplementEditText = null
        supplementSendBtn = null
        supplementCloseBtn = null
        if (dlg != null) {
            runCatching { dlg.dismiss() }
        }
    }

    private fun showSoftKeyboardReliably(edit: EditText) {
        fun trigger() {
            if (!supplementInputController.isInputOpen) return
            edit.requestFocus()
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                runCatching { edit.windowInsetsController?.show(WindowInsets.Type.ime()) }
            }
            runCatching {
                val imm = appContext.getSystemService(Context.INPUT_METHOD_SERVICE) as? InputMethodManager
                imm?.showSoftInput(edit, InputMethodManager.SHOW_IMPLICIT)
            }
        }
        edit.post { trigger() }
        edit.postDelayed({ trigger() }, 120L)
    }

    // -------------------------------------------------------------------------
    // Core Interactive Actions (Pause / Takeover / Hand Back / Handoff / Stop)
    // -------------------------------------------------------------------------

    private fun togglePauseOnMain() {
        val nextPaused = !SafetyGate.isPaused()
        if (nextPaused) {
            uiState.pauseFromQuickControl()
        } else {
            uiState.resumeFromQuickControl()
        }
        MainHudPauseGeneration.shared.transition {
            SafetyGate.setPaused(nextPaused)
        }
        PhoneOverlayController.peekInstance()?.syncPausedState(nextPaused)
        refreshChromeState()
        pulseActionToast(if (nextPaused) "已暂停后台操控" else "已继续后台操控")
    }

    private fun enterExpandedTakeoverOnMain(
        reason: String?,
        initiatedByAi: Boolean,
        syncPhoneOverlay: Boolean
    ) {
        val canTouch = canToggleVirtualTakeover(
            displayId = boundDisplayId,
            phase = framePhase,
            hasFrameTicket = VirtualDisplayController.inputFrameTicket(boundDisplayId) != null,
            stopped = SafetyGate.isEmergencyStopped(),
            interactive = interactiveMode.get()
        )
        uiState.enterExpandedTakeover(
            reason = reason,
            initiatedByAi = initiatedByAi,
            canDirectTouch = canTouch,
            pauseAutomation = true
        )
        MainHudPauseGeneration.shared.setLatch(interactiveMode, canTouch)
        MainHudPauseGeneration.shared.transition {
            SafetyGate.setPaused(true)
        }
        if (syncPhoneOverlay) {
            PhoneOverlayController.peekInstance()?.syncPausedState(true)
        }
        mode = DisplayMode.MONITOR
        transitionForm(VirtualMonitorUiPolicy.MonitorForm.EXPANDED_TAKEOVER, animate = true)
        if (!canTouch) {
            pulseActionToast("虚拟屏画面就绪后即可直接触控")
        } else if (initiatedByAi) {
            pulseActionToast("已自动挂起 AI · 请直接在画面中完成操作")
        } else {
            pulseActionToast("已进入放大触控接管模式")
        }
    }

    private fun collapseToPipOnMain() {
        uiState.expandToPip()
        MainHudPauseGeneration.shared.setLatch(interactiveMode, false)
        mode = DisplayMode.MONITOR
        transitionForm(VirtualMonitorUiPolicy.MonitorForm.PIP_MONITOR, animate = true)
    }

    private fun handBackToAiOnMain(optionalNote: String?) {
        val noteToSend = uiState.handBackToAi(optionalNote = optionalNote, collapseExpanded = true)
        MainHudPauseGeneration.shared.setLatch(interactiveMode, false)
        MainHudPauseGeneration.shared.transition {
            SafetyGate.setPaused(false)
        }
        PhoneOverlayController.getInstance(appContext).handBackToAi(optionalNote = noteToSend)
        if (uiState.form == VirtualMonitorUiPolicy.MonitorForm.PIP_MONITOR) {
            mode = DisplayMode.MONITOR
        }
        transitionForm(uiState.form, animate = true)
        pulseActionToast(if (noteToSend != null) "已附言并交还 AI 继续" else "已交还 AI 继续执行")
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

    private fun triggerEndVirtualTask(anchorView: View) {
        LiquidGlassOverlayKit.performTickHaptic(anchorView, heavy = true)
        MainHudPauseGeneration.shared.setLatch(interactiveMode, false)
        MainHudPauseGeneration.shared.transition {
            SafetyGate.triggerEmergencyStop()
        }
        PhoneOverlayController.peekInstance()?.showCompletionAndReturn(
            summary = "已结束虚拟屏任务",
            reason = "emergency_stop",
            autoReturn = false
        )
        val closeBtn = headerCloseBtn
        if (closeBtn != null) {
            closeFromMonitorUi(closeBtn)
        } else {
            refreshChromeState()
            pulseActionToast("已结束任务")
        }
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
    // Interactive Viewport Touch: PiP Tap-Expand / 4-Corner Drag / Pinch vs Takeover 1:1 Stream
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

        var streamActive = false
        var takeoverDownTime = 0L
        var takeoverStartVx = 0f
        var takeoverStartVy = 0f

        val scaleDetector = ScaleGestureDetector(
            vp.context,
            object : ScaleGestureDetector.SimpleOnScaleGestureListener() {
                override fun onScaleBegin(detector: ScaleGestureDetector): Boolean {
                    if (interactiveMode.get() || uiState.form != VirtualMonitorUiPolicy.MonitorForm.PIP_MONITOR) return false
                    pinching = true
                    val curW = viewportContainer?.layoutParams?.width ?: dp(sizeTier.viewportWidthDp)
                    customViewportWidthPx = curW
                    return true
                }

                override fun onScale(detector: ScaleGestureDetector): Boolean {
                    if (interactiveMode.get() || uiState.form != VirtualMonitorUiPolicy.MonitorForm.PIP_MONITOR) return false
                    val b = readScreenBounds()
                    val minW = dp(148f)
                    val maxW = min(dp(260f), (b.width * 0.66f).roundToInt().coerceAtLeast(minW))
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
                if (uiState.form == VirtualMonitorUiPolicy.MonitorForm.PIP_MONITOR) {
                    scaleDetector.onTouchEvent(ev)
                    if (ev.pointerCount > 1) {
                        pinching = true
                        return@setOnTouchListener true
                    }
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
                        if (draggingWindow && uiState.form == VirtualMonitorUiPolicy.MonitorForm.PIP_MONITOR) {
                            moveExpandedWindowDuringDrag(lp, wm, root, startWinX + dx.roundToInt(), startWinY + dy.roundToInt())
                        }
                        return@setOnTouchListener true
                    }
                    MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                        velocityTracker?.addMovement(ev)
                        velocityTracker?.computeCurrentVelocity(1000)
                        val vx = velocityTracker?.xVelocity ?: 0f
                        val vy = velocityTracker?.yVelocity ?: 0f
                        velocityTracker?.recycle()
                        velocityTracker = null

                        if (!pinching && !draggingWindow && ev.actionMasked == MotionEvent.ACTION_UP) {
                            // Single tap on PiP viewport smoothly expands directly into Takeover mode!
                            if (uiState.form == VirtualMonitorUiPolicy.MonitorForm.PIP_MONITOR) {
                                LiquidGlassOverlayKit.performTickHaptic(vp)
                                enterExpandedTakeoverOnMain(
                                    reason = null,
                                    initiatedByAi = false,
                                    syncPhoneOverlay = true
                                )
                            } else {
                                pulseActionToast("虚拟屏画面就绪后即可直接触控")
                            }
                        } else if (draggingWindow && uiState.form == VirtualMonitorUiPolicy.MonitorForm.PIP_MONITOR) {
                            finishPipWindowDrag(lp, wm, root, vx, vy)
                        }
                        draggingWindow = false
                        pinching = false
                        return@setOnTouchListener true
                    }
                }
                return@setOnTouchListener false
            }

            // Interactive Direct Touch Mode (Form C EXPANDED_TAKEOVER): 1:1 streaming touch into virtual display!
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
            if (uiState.form != VirtualMonitorUiPolicy.MonitorForm.PIP_MONITOR) return@setOnTouchListener false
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
                    val vy = velocityTracker?.yVelocity ?: 0f
                    velocityTracker?.recycle()
                    velocityTracker = null
                    if (dragging) {
                        finishPipWindowDrag(lp, wm, root, vx, vy)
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
        applyMonitorWindowLayout(lp)
    }

    private fun finishPipWindowDrag(
        lp: WindowManager.LayoutParams,
        wm: WindowManager,
        root: View,
        vxPerSec: Float,
        vyPerSec: Float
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
            mode = if (foldSide == PhoneOverlayGeometry.EdgeSide.LEFT) {
                DisplayMode.DOCKED_LEFT
            } else {
                DisplayMode.DOCKED_RIGHT
            }
            uiState.minimizeToCapsule()
            transitionForm(VirtualMonitorUiPolicy.MonitorForm.MINIMIZED_CAPSULE, animate = true)
            return
        }

        val margin = dp(SCREEN_MARGIN_DP)
        val h = max(root.height, dp(220f))
        val (targetX, targetY) = VirtualMonitorUiPolicy.snapPipToSafeCorner(
            rawLeftX = lp.x,
            rawTopY = lp.y,
            windowWidth = w,
            windowHeight = h,
            screenWidth = b.width,
            screenHeight = b.height,
            safeTop = b.safeTop,
            safeBottom = b.safeBottom,
            marginPx = margin,
            velocityXPerSec = vxPerSec,
            velocityYPerSec = vyPerSec
        )
        savedMonitorX = targetX
        savedMonitorY = targetY
        savePrefs()
        animateWindowTo(targetX, targetY)
    }

    // -------------------------------------------------------------------------
    // Minimized Dynamic Island Capsule: Tap-Expand, Drag-Snap, 1s Hold-to-Stop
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
                        val w = max(root.width, lp.width)
                        val h = dp(DOCK_HEIGHT_DP)
                        val margin = dp(8f)
                        lp.x = (startWinX + dx.roundToInt()).coerceIn(margin, (b.width - w - margin).coerceAtLeast(margin))
                        lp.y = (startWinY + dy.roundToInt()).coerceIn(
                            b.safeTop + dp(6f),
                            (b.height - b.safeBottom - h - dp(8f)).coerceAtLeast(b.safeTop)
                        )
                        applyMonitorWindowLayout(lp)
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
                        if (uiState.aiTakeoverNeeded) {
                            enterExpandedTakeoverOnMain(
                                reason = uiState.takeoverReason,
                                initiatedByAi = true,
                                syncPhoneOverlay = false
                            )
                        } else {
                            collapseToPipOnMain()
                        }
                    } else {
                        val b = readScreenBounds(wm)
                        val w = max(root.width, lp.width)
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
                        val margin = dp(10f)
                        val targetX = if (w >= b.width - dp(60f)) {
                            ((b.width - w) / 2).coerceAtLeast(margin)
                        } else if (side == PhoneOverlayGeometry.EdgeSide.LEFT) {
                            margin
                        } else {
                            (b.width - w - margin).coerceAtLeast(margin)
                        }
                        animateWindowTo(targetX, savedDockY)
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
    // 3-Mode Transitions, Concentric Viewport Resizing & Chrome State Sync
    // -------------------------------------------------------------------------

    private fun transitionForm(nextForm: VirtualMonitorUiPolicy.MonitorForm, animate: Boolean) {
        val root = container ?: return
        val wm = attachedWm ?: return
        val lp = layoutParams ?: return
        val prevForm = uiState.form

        if (prevForm == VirtualMonitorUiPolicy.MonitorForm.PIP_MONITOR &&
            nextForm != VirtualMonitorUiPolicy.MonitorForm.PIP_MONITOR
        ) {
            savedMonitorX = lp.x
            savedMonitorY = lp.y
        }

        when (nextForm) {
            VirtualMonitorUiPolicy.MonitorForm.MINIMIZED_CAPSULE -> {
                if (mode == DisplayMode.MONITOR) mode = DisplayMode.DOCKED_RIGHT
                uiState.minimizeToCapsule()
            }
            VirtualMonitorUiPolicy.MonitorForm.PIP_MONITOR -> {
                mode = DisplayMode.MONITOR
                uiState.expandToPip()
            }
            VirtualMonitorUiPolicy.MonitorForm.EXPANDED_TAKEOVER -> {
                mode = DisplayMode.MONITOR
            }
        }

        dockTucked = false
        dockTuckRunnable?.let { mainHandler.removeCallbacks(it) }
        savePrefs()

        val bounds = readScreenBounds(wm)
        applyFormLayoutImmediate(bounds)
        refreshChromeState()
        applyMonitorWindowLayout(lp)

        if (!isDocked()) {
            LiquidGlassOverlayKit.EdgeSlotRegistry.virtualMonitorDockSlot = null
            root.alpha = 1f
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                root.systemGestureExclusionRects = emptyList()
            }
        }

        if (animate) {
            root.scaleX = 0.94f
            root.scaleY = 0.94f
            root.animate()
                .scaleX(1f)
                .scaleY(1f)
                .alpha(1f)
                .setDuration(195L)
                .setInterpolator(DecelerateInterpolator(1.65f))
                .start()
        }
    }

    private fun relayoutCurrentWindow() {
        val wm = attachedWm ?: return
        val lp = layoutParams ?: return
        val bounds = readScreenBounds(wm)
        applyFormLayoutImmediate(bounds)
        applyMonitorWindowLayout(lp)
    }

    private fun applyFormLayoutImmediate(bounds: ScreenBounds) {
        val root = container ?: return
        val lp = layoutParams ?: return
        val form = uiState.form
        val spec = VirtualMonitorUiPolicy.specForForm(form)

        when (form) {
            VirtualMonitorUiPolicy.MonitorForm.PIP_MONITOR -> {
                val (vw, vh) = resolvePipViewportDimensions(bounds)
                val bezelPad = dp(spec.bezelPaddingDp)
                viewportCornerRadiusPx = dpF(spec.innerViewportRadiusDp)

                miniPhoneColumn?.apply {
                    setPadding(bezelPad, bezelPad, bezelPad, bezelPad)
                    alpha = 1f
                }
                headerRowView?.apply {
                    visibility = View.VISIBLE
                    layoutParams = (layoutParams as LinearLayout.LayoutParams).apply {
                        height = dp(HEADER_HEIGHT_DP)
                        bottomMargin = dp(4f)
                    }
                }
                expandedTakeoverBanner?.visibility = View.GONE
                viewportContainer?.apply {
                    layoutParams = LinearLayout.LayoutParams(vw, vh).apply {
                        gravity = Gravity.CENTER_HORIZONTAL
                    }
                    (background as? GradientDrawable)?.cornerRadius = viewportCornerRadiusPx
                    invalidateOutline()
                }
                canvasMicroNavRow?.visibility = View.GONE
                (actionToastText?.layoutParams as? FrameLayout.LayoutParams)?.let { tlp ->
                    tlp.bottomMargin = dp(8f)
                    actionToastText?.layoutParams = tlp
                }
                pipFooterRow?.visibility = View.VISIBLE
                expandedControlsCol?.visibility = View.GONE
                dockedCapsuleRow?.visibility = View.GONE

                applyMonitorCornerRadius(dpF(spec.outerRadiusDp))

                val totalW = vw + bezelPad * 2
                val totalH = vh + dp(HEADER_HEIGHT_DP) + dp(PIP_FOOTER_HEIGHT_DP) + bezelPad * 2 + dp(8f)
                val margin = dp(SCREEN_MARGIN_DP)
                lp.width = totalW
                lp.height = WindowManager.LayoutParams.WRAP_CONTENT
                lp.x = (if (savedMonitorX != Int.MIN_VALUE) savedMonitorX else (bounds.width - totalW - margin))
                    .coerceIn(margin, (bounds.width - totalW - margin).coerceAtLeast(margin))
                lp.y = (if (savedMonitorY != Int.MIN_VALUE) savedMonitorY else (bounds.safeTop + dp(56f)))
                    .coerceIn(
                        bounds.safeTop + margin,
                        (bounds.height - bounds.safeBottom - totalH - margin).coerceAtLeast(bounds.safeTop + margin)
                    )
            }

            VirtualMonitorUiPolicy.MonitorForm.EXPANDED_TAKEOVER -> {
                val showBanner = uiState.isTakeoverOrPaused || SafetyGate.isPaused()
                val (vw, vh) = resolveExpandedViewportDimensions(bounds, showBanner)
                val bezelPad = dp(spec.bezelPaddingDp)
                viewportCornerRadiusPx = dpF(spec.innerViewportRadiusDp)

                miniPhoneColumn?.apply {
                    setPadding(bezelPad, bezelPad, bezelPad, bezelPad)
                    alpha = 1f
                }
                headerRowView?.apply {
                    visibility = View.VISIBLE
                    layoutParams = (layoutParams as LinearLayout.LayoutParams).apply {
                        height = dp(EXPANDED_HEADER_HEIGHT_DP)
                        bottomMargin = dp(6f)
                    }
                }
                expandedTakeoverBanner?.visibility = if (showBanner) View.VISIBLE else View.GONE
                viewportContainer?.apply {
                    layoutParams = LinearLayout.LayoutParams(vw, vh).apply {
                        gravity = Gravity.CENTER_HORIZONTAL
                    }
                    (background as? GradientDrawable)?.cornerRadius = viewportCornerRadiusPx
                    invalidateOutline()
                }
                canvasMicroNavRow?.visibility = View.VISIBLE
                (actionToastText?.layoutParams as? FrameLayout.LayoutParams)?.let { tlp ->
                    tlp.bottomMargin = dp(48f)
                    actionToastText?.layoutParams = tlp
                }
                pipFooterRow?.visibility = View.GONE
                expandedControlsCol?.visibility = View.VISIBLE
                dockedCapsuleRow?.visibility = View.GONE

                applyMonitorCornerRadius(dpF(spec.outerRadiusDp))

                val panelW = min(dp(344f), bounds.width - dp(24f)).coerceAtLeast(vw + bezelPad * 2)
                miniPhoneColumn?.measure(
                    View.MeasureSpec.makeMeasureSpec(panelW, View.MeasureSpec.EXACTLY),
                    View.MeasureSpec.makeMeasureSpec(bounds.height - bounds.safeTop - bounds.safeBottom, View.MeasureSpec.AT_MOST)
                )
                val estH = (miniPhoneColumn?.measuredHeight ?: (vh + dp(196f))).coerceAtLeast(vh + dp(120f))
                val (cx, cy) = VirtualMonitorUiPolicy.computeExpandedWindowOrigin(
                    windowWidth = panelW,
                    windowHeight = estH,
                    screenWidth = bounds.width,
                    screenHeight = bounds.height,
                    safeTop = bounds.safeTop,
                    safeBottom = bounds.safeBottom,
                    marginPx = dp(SCREEN_MARGIN_DP)
                )
                lp.width = panelW
                lp.height = WindowManager.LayoutParams.WRAP_CONTENT
                lp.x = cx
                lp.y = cy
            }

            VirtualMonitorUiPolicy.MonitorForm.MINIMIZED_CAPSULE -> {
                // Keep TextureView attached at 1x1 zero-alpha so SurfaceTexture NEVER detaches!
                miniPhoneColumn?.apply {
                    setPadding(0, 0, 0, 0)
                    alpha = 0f
                }
                headerRowView?.visibility = View.GONE
                expandedTakeoverBanner?.visibility = View.GONE
                pipFooterRow?.visibility = View.GONE
                expandedControlsCol?.visibility = View.GONE
                canvasMicroNavRow?.visibility = View.GONE
                viewportContainer?.layoutParams = LinearLayout.LayoutParams(1, 1)

                dockedCapsuleRow?.visibility = View.VISIBLE
                applyMonitorCornerRadius(dpF(spec.outerRadiusDp))

                refreshChromeState()
                val maxCapsuleW = min(dp(344f), bounds.width - dp(24f)).coerceAtLeast(dp(236f))
                dockedCapsuleRow?.measure(
                    View.MeasureSpec.makeMeasureSpec(maxCapsuleW, View.MeasureSpec.AT_MOST),
                    View.MeasureSpec.makeMeasureSpec(dp(DOCK_HEIGHT_DP), View.MeasureSpec.EXACTLY)
                )
                val pillW = (dockedCapsuleRow?.measuredWidth ?: dp(276f))
                    .coerceIn(dp(236f), maxCapsuleW)
                val side = if (mode == DisplayMode.DOCKED_LEFT) {
                    PhoneOverlayGeometry.EdgeSide.LEFT
                } else {
                    PhoneOverlayGeometry.EdgeSide.RIGHT
                }
                val defaultY = bounds.safeTop + dp(10f)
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
                lp.x = ((bounds.width - pillW) / 2).coerceAtLeast(dp(10f))
                lp.y = resolvedY

                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    root.systemGestureExclusionRects = listOf(Rect(0, 0, pillW + dp(12f), dp(DOCK_HEIGHT_DP + 10f)))
                }
            }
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

    private fun updateViewportDimensions() {
        if (uiState.form != VirtualMonitorUiPolicy.MonitorForm.PIP_MONITOR) return
        val root = container ?: return
        val wm = attachedWm ?: return
        val lp = layoutParams ?: return
        val b = readScreenBounds(wm)
        val (vw, vh) = resolvePipViewportDimensions(b)
        val bezelPad = dp(BEZEL_PAD_DP)

        viewportContainer?.layoutParams = LinearLayout.LayoutParams(vw, vh).apply {
            gravity = Gravity.CENTER_HORIZONTAL
        }
        val totalW = vw + bezelPad * 2
        val margin = dp(SCREEN_MARGIN_DP)
        lp.width = totalW
        lp.x = lp.x.coerceIn(margin, (b.width - totalW - margin).coerceAtLeast(margin))
        savedMonitorX = lp.x
        applyMonitorWindowLayout(lp)
    }

    private fun refreshChromeState() {
        val stopped = SafetyGate.isEmergencyStopped()
        val paused = SafetyGate.isPaused() || uiState.paused
        val labels = virtualMonitorLabels(
            displayId = boundDisplayId,
            phase = framePhase,
            app = currentAppLabel,
            steps = stepCount.get(),
            stopped = stopped,
            paused = paused,
            interactive = interactiveMode.get()
        )
        val takingOver = labels.takingOver || uiState.aiTakeoverNeeded
        val isTakeoverOrPaused = paused || takingOver

        val tone = when {
            stopped -> LiquidGlassOverlayKit.StatusTone.STOPPED
            completedFlag -> LiquidGlassOverlayKit.StatusTone.COMPLETED
            uiState.aiTakeoverNeeded -> LiquidGlassOverlayKit.StatusTone.WAITING
            paused || takingOver -> LiquidGlassOverlayKit.StatusTone.PAUSED
            framePhase != MonitorFramePhase.VERIFIED -> LiquidGlassOverlayKit.StatusTone.ACTIVE
            else -> LiquidGlassOverlayKit.StatusTone.ACTIVE
        }

        val rimMode = VirtualMonitorUiPolicy.resolveRimGlowMode(
            stopped = stopped,
            paused = paused,
            takeoverNeeded = uiState.aiTakeoverNeeded,
            interactive = takingOver,
            completed = completedFlag
        )
        container?.auraTone = tone
        container?.rimGlowMode = rimMode
        headerMedallion?.tone = tone
        dockedMedallion?.tone = tone

        // Standby shimmer visibility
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
        syncPulseLoop()

        val stepNum = stepCount.get()
        val cleanApp = currentAppLabel.trim().takeIf { it.isNotEmpty() && it != "虚拟屏" }
        val cleanAction = currentActionLabel.trim()

        when (uiState.form) {
            VirtualMonitorUiPolicy.MonitorForm.PIP_MONITOR -> {
                headerDockBtn?.visibility = View.VISIBLE
                headerExpandBtn?.visibility = View.VISIBLE
                headerCollapsePipBtn?.visibility = View.GONE
                headerStepChip?.visibility = View.GONE

                val pipHeader = when {
                    stopped -> "${cleanApp ?: "虚拟屏"} · 已结束"
                    uiState.aiTakeoverNeeded -> "${cleanApp ?: "虚拟屏"} · 待接管"
                    paused -> "${cleanApp ?: "虚拟屏"} · 已暂停"
                    cleanApp != null -> cleanApp
                    stepNum > 0 -> "虚拟屏 · 步骤 $stepNum"
                    else -> "后台虚拟屏"
                }
                headerTitleText?.text = pipHeader
                headerTitleText?.setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.6f)
                headerTitleText?.setTextColor(
                    when {
                        stopped -> palette.rose
                        isTakeoverOrPaused -> palette.amber
                        else -> palette.inkPrimary
                    }
                )

                val footerSummary = when {
                    stopped -> "已停止后台操控"
                    uiState.aiTakeoverNeeded -> "需要你接管 · 轻点画面放大"
                    paused -> "已暂停 · 轻点画面直接接管"
                    cleanAction.isNotEmpty() && cleanAction != "后台独立运行 · 不抢占主屏" ->
                        if (stepNum > 0) "步骤 $stepNum · $cleanAction" else cleanAction
                    stepNum > 0 -> "步骤 $stepNum · 轻点画面可接管"
                    else -> "后台运行中 · 轻点画面接管"
                }
                pipStatusText?.text = footerSummary
                pipStatusText?.setTextColor(
                    if (isTakeoverOrPaused) palette.amber else palette.inkSecondary
                )

                pipPauseBtn?.glyph = if (paused) {
                    LiquidGlassOverlayKit.Glyph.PLAY
                } else {
                    LiquidGlassOverlayKit.Glyph.PAUSE
                }
                pipPauseBtn?.isHighlighted = paused
            }

            VirtualMonitorUiPolicy.MonitorForm.EXPANDED_TAKEOVER -> {
                headerDockBtn?.visibility = View.GONE
                headerExpandBtn?.visibility = View.GONE
                headerCollapsePipBtn?.visibility = View.VISIBLE

                headerTitleText?.text = when {
                    stopped -> "虚拟屏 · 任务已结束"
                    uiState.aiTakeoverNeeded -> "虚拟屏 · 需要你接管"
                    else -> "虚拟屏实时操控"
                }
                headerTitleText?.setTextSize(TypedValue.COMPLEX_UNIT_SP, 13.8f)
                headerTitleText?.setTextColor(
                    when {
                        stopped -> palette.rose
                        uiState.aiTakeoverNeeded -> palette.amber
                        else -> palette.inkPrimary
                    }
                )

                headerStepChip?.apply {
                    if (stepNum > 0 || cleanApp != null) {
                        visibility = View.VISIBLE
                        text = buildString {
                            if (cleanApp != null) append(cleanApp)
                            if (stepNum > 0) {
                                if (isNotEmpty()) append(" · ")
                                append("步骤 $stepNum")
                            }
                        }
                        setTextColor(palette.inkSecondary)
                        background = pillDrawable(
                            palette.innerPillFill,
                            palette.innerPillStroke,
                            dpF(99f)
                        )
                    } else {
                        visibility = View.GONE
                    }
                }

                // Warm-gold takeover banner
                expandedTakeoverBanner?.apply {
                    visibility = if (isTakeoverOrPaused && !stopped) View.VISIBLE else View.GONE
                    background = pillDrawable(
                        ColorUtils.setAlphaComponent(palette.amber, if (palette.isDark) 40 else 28),
                        ColorUtils.setAlphaComponent(palette.amber, if (palette.isDark) 128 else 96),
                        dpF(16f)
                    )
                }
                expandedTakeoverHandIcon?.tintColor = palette.amber
                expandedTakeoverTitleText?.apply {
                    text = if (uiState.aiTakeoverNeeded) "需要你接管操作" else "已暂停自动操控 · 直接触控中"
                    setTextColor(palette.amber)
                }
                expandedTakeoverReasonText?.apply {
                    text = uiState.takeoverReason
                        ?: if (uiState.aiTakeoverNeeded) {
                            "遇到图形验证码或登录确认，请直接在下方虚拟屏画面中完成"
                        } else {
                            "你已接管虚拟屏，可直接点击、滑动或操作应用，完成后交还 AI"
                        }
                    setTextColor(palette.inkPrimary)
                }
                expandedTakeoverSubHintText?.setTextColor(
                    ColorUtils.setAlphaComponent(palette.inkPrimary, if (palette.isDark) 184 else 166)
                )

                // Supplement slot styling
                val queuedNote = uiState.pendingSupplementNote
                expandedSupplementSlot?.background = pillDrawable(
                    if (queuedNote != null) {
                        ColorUtils.setAlphaComponent(palette.emerald, if (palette.isDark) 34 else 22)
                    } else {
                        ColorUtils.setAlphaComponent(palette.inkPrimary, if (palette.isDark) 20 else 13)
                    },
                    if (queuedNote != null) {
                        ColorUtils.setAlphaComponent(palette.emerald, if (palette.isDark) 110 else 80)
                    } else {
                        ColorUtils.setAlphaComponent(palette.inkPrimary, if (palette.isDark) 36 else 24)
                    },
                    dpF(18f)
                )
                expandedSupplementHintText?.apply {
                    text = if (queuedNote != null) "已附言：$queuedNote" else "随时补充一句要求或附言…"
                    setTextColor(
                        if (queuedNote != null) {
                            palette.emerald
                        } else {
                            ColorUtils.setAlphaComponent(palette.inkPrimary, if (palette.isDark) 188 else 166)
                        }
                    )
                }
                expandedSupplementIconView?.tintColor = if (queuedNote != null) {
                    palette.emerald
                } else {
                    ColorUtils.setAlphaComponent(palette.inkPrimary, if (palette.isDark) 200 else 178)
                }

                expandedOperatingActionsRow?.visibility = if (isTakeoverOrPaused) View.GONE else View.VISIBLE
                expandedTakeoverActionsCol?.visibility = if (isTakeoverOrPaused) View.VISIBLE else View.GONE
                val neutralFill = palette.innerPillFill
                val neutralStroke = palette.innerPillStroke
                val roseFill = ColorUtils.setAlphaComponent(palette.rose, if (palette.isDark) 38 else 24)
                val roseStroke = ColorUtils.setAlphaComponent(palette.rose, if (palette.isDark) 105 else 78)
                applySemanticPillStyle(expandedPauseTakeoverPill, palette.inkPrimary, neutralFill, neutralStroke)
                applySemanticPillStyle(expandedShrinkPipPill, palette.inkPrimary, neutralFill, neutralStroke)
                applySemanticPillStyle(expandedOpStopPill, palette.rose, roseFill, roseStroke)
                applySemanticPillStyle(
                    expandedHandBackPrimaryBtn,
                    Color.WHITE,
                    palette.accent,
                    ColorUtils.setAlphaComponent(Color.WHITE, 96)
                )
                applySemanticPillStyle(expandedSecondaryShrinkPill, palette.inkPrimary, neutralFill, neutralStroke)
                applySemanticPillStyle(expandedSecondaryStopPill, palette.rose, roseFill, roseStroke)
            }

            VirtualMonitorUiPolicy.MonitorForm.MINIMIZED_CAPSULE -> {
                val capsuleText = when {
                    stopped -> "虚拟屏 · 已结束"
                    uiState.aiTakeoverNeeded -> "虚拟屏 · 等待你接管"
                    paused -> "虚拟屏 · 已暂停"
                    cleanAction.isNotEmpty() && cleanAction != "后台独立运行 · 不抢占主屏" ->
                        "虚拟屏 · $cleanAction"
                    cleanApp != null && stepNum > 0 -> "虚拟屏 · $cleanApp · 步骤 $stepNum"
                    cleanApp != null -> "虚拟屏 · $cleanApp"
                    else -> virtualDockLabel(
                        displayId = boundDisplayId,
                        steps = stepNum,
                        stopped = stopped,
                        paused = paused,
                        interactive = takingOver
                    )
                }
                dockedLabelText?.text = capsuleText
                dockedLabelText?.setTextColor(
                    when {
                        stopped -> palette.rose
                        isTakeoverOrPaused -> palette.amber
                        else -> palette.inkPrimary
                    }
                )
                dockedPauseBtn?.visibility = if (isTakeoverOrPaused) View.GONE else View.VISIBLE
                dockedHandBackPill?.apply {
                    visibility = if (isTakeoverOrPaused && !stopped) View.VISIBLE else View.GONE
                    background = pillDrawable(
                        palette.accent,
                        ColorUtils.setAlphaComponent(Color.WHITE, 96),
                        dpF(15f)
                    )
                }
            }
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
        val lp = layoutParams ?: return
        val startX = lp.x
        val startY = lp.y
        if (startX == targetX && startY == targetY) return

        snapAnimator?.cancel()
        val anim = ValueAnimator.ofFloat(0f, 1f).apply {
            duration = 210L
            interpolator = DecelerateInterpolator(1.75f)
            addUpdateListener { va ->
                if (container !== root) return@addUpdateListener
                val f = va.animatedFraction
                lp.x = (startX + (targetX - startX) * f).roundToInt()
                lp.y = (startY + (targetY - startY) * f).roundToInt()
                applyMonitorWindowLayout(lp)
            }
        }
        snapAnimator = anim
        anim.start()
    }

    private fun shouldRunPulseLoop(): Boolean = shouldRunVirtualMonitorPulse(
        hasContainer = container != null,
        rimGlowMode = container?.rimGlowMode ?: LiquidGlassOverlayKit.RimGlowMode.NONE,
        standbyVisible = standbyOverlay?.visibility == View.VISIBLE
    )

    private fun ensurePulseLoop() {
        pulseLoopGate.start(shouldRunPulseLoop())
        pulseLoopRunning = pulseLoopGate.isRunning
    }

    private fun stopPulseLoop() {
        pulseLoopGate.stop()
        pulseLoopRunning = false
    }

    private fun syncPulseLoop() {
        pulseLoopGate.sync(shouldRunPulseLoop())
        pulseLoopRunning = pulseLoopGate.isRunning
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
        private val glowMatrix = Matrix()
        private var cachedWidth = -1f
        private var cachedHeight = -1f
        private var cachedIsDark = false
        private var cachedAccent = 0
        private var bgShader: LinearGradient? = null
        private var glowShader: RadialGradient? = null

        companion object {
            private val BG_TOP_DARK = 0xFF111B24.toInt()
            private val BG_TOP_LIGHT = 0xFFE6EFF5.toInt()
            private val BG_BOT_DARK = 0xFF0B1218.toInt()
            private val BG_BOT_LIGHT = 0xFFD9E6EE.toInt()
        }

        init {
            setWillNotDraw(false)
        }

        fun updatePalette(p: LiquidGlassOverlayKit.GlassPalette) {
            if (palette == p) return
            palette = p
            bgShader = null
            glowShader = null
            invalidate()
        }

        fun tickPhase(p: Float) {
            if (visibility == VISIBLE) {
                phase = p
                invalidate()
            }
        }

        private fun ensureShaders(w: Float, h: Float) {
            if (bgShader != null &&
                glowShader != null &&
                cachedWidth == w &&
                cachedHeight == h &&
                cachedIsDark == palette.isDark &&
                cachedAccent == palette.accent
            ) {
                return
            }
            val bgTop = if (palette.isDark) BG_TOP_DARK else BG_TOP_LIGHT
            val bgBot = if (palette.isDark) BG_BOT_DARK else BG_BOT_LIGHT
            bgShader = LinearGradient(0f, 0f, 0f, h, bgTop, bgBot, Shader.TileMode.CLAMP)
            glowShader = RadialGradient(
                0f,
                0f,
                max(w, h) * 0.55f,
                ColorUtils.setAlphaComponent(palette.accent, if (palette.isDark) 42 else 28),
                Color.TRANSPARENT,
                Shader.TileMode.CLAMP
            )
            cachedWidth = w
            cachedHeight = h
            cachedIsDark = palette.isDark
            cachedAccent = palette.accent
        }

        override fun onDraw(canvas: Canvas) {
            val w = width.toFloat()
            val h = height.toFloat()
            if (w <= 1f || h <= 1f) return
            ensureShaders(w, h)
            paint.shader = bgShader
            canvas.drawRect(0f, 0f, w, h, paint)

            val cx = w * (0.2f + 0.6f * (0.5f + 0.5f * kotlin.math.sin(phase * Math.PI.toFloat() * 2f)))
            val radial = glowShader ?: return
            glowMatrix.setTranslate(cx, h * 0.45f)
            radial.setLocalMatrix(glowMatrix)
            paint.shader = radial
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

        private val swipeDashEffect = DashPathEffect(floatArrayOf(12f, 0f), 0f)
        private val trailMatrix = Matrix()
        private val trailMatrixValues = floatArrayOf(
            1f, 0f, 0f,
            0f, 1f, 0f,
            0f, 0f, 1f
        )
        private var cachedTrailAccent = 0
        private var trailShader: LinearGradient? = null

        private val fxPaint = Paint(Paint.ANTI_ALIAS_FLAG)
        private val trailPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            strokeCap = Paint.Cap.ROUND
            strokeWidth = LiquidGlassOverlayKit.dpF(context, 3.2f)
            pathEffect = swipeDashEffect
        }
        private val swipePath = Path()
        private val badgeRect = RectF()
        private val textPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
            textSize = LiquidGlassOverlayKit.dpF(context, 10.5f)
        }

        fun updatePalette(p: LiquidGlassOverlayKit.GlassPalette) {
            if (palette == p) return
            palette = p
            trailShader = null
            invalidate()
        }

        private fun ensureTrailShader(): LinearGradient {
            val existing = trailShader
            if (existing != null && cachedTrailAccent == palette.accent) return existing
            val created = LinearGradient(
                0f, 0f, 1f, 0f,
                ColorUtils.setAlphaComponent(palette.accent, 24),
                ColorUtils.setAlphaComponent(palette.accent, 215),
                Shader.TileMode.CLAMP
            )
            cachedTrailAccent = palette.accent
            trailShader = created
            return created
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

            var tapIdx = 0
            while (tapIdx < taps.size) {
                val t = taps[tapIdx]
                val el = now - t.startMs
                if (el >= t.ttlMs) {
                    taps.removeAt(tapIdx)
                    continue
                }
                tapIdx++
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

            var swipeIdx = 0
            while (swipeIdx < swipes.size) {
                val s = swipes[swipeIdx]
                val el = now - s.startMs
                if (el >= s.ttlMs) {
                    swipes.removeAt(swipeIdx)
                    continue
                }
                swipeIdx++
                active = true
                val frac = (el.toFloat() / s.ttlMs.toFloat()).coerceIn(0f, 1f)
                val head = (frac * 1.4f).coerceIn(0f, 1f)
                val fade = (1f - frac).coerceIn(0f, 1f)
                val sx = s.nx1 * w
                val sy = s.ny1 * h
                val hx = sx + (s.nx2 * w - sx) * head
                val hy = sy + (s.ny2 * h - sy) * head

                val dx = hx - sx
                val dy = hy - sy
                val m = trailMatrixValues
                if (dx != 0f || dy != 0f) {
                    m[Matrix.MSCALE_X] = dx
                    m[Matrix.MSKEW_X] = -dy
                    m[Matrix.MSKEW_Y] = dy
                    m[Matrix.MSCALE_Y] = dx
                } else {
                    m[Matrix.MSCALE_X] = 1f
                    m[Matrix.MSKEW_X] = 0f
                    m[Matrix.MSKEW_Y] = 0f
                    m[Matrix.MSCALE_Y] = 1f
                }
                m[Matrix.MTRANS_X] = sx
                m[Matrix.MTRANS_Y] = sy
                trailMatrix.setValues(m)
                val shader = ensureTrailShader()
                shader.setLocalMatrix(trailMatrix)
                trailPaint.shader = shader
                trailPaint.alpha = (255 * fade).roundToInt().coerceIn(0, 255)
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

internal fun shouldRunVirtualMonitorPulse(
    hasContainer: Boolean,
    rimGlowMode: LiquidGlassOverlayKit.RimGlowMode,
    standbyVisible: Boolean
): Boolean = hasContainer && (rimGlowMode != LiquidGlassOverlayKit.RimGlowMode.NONE || standbyVisible)

/**
 * Single-flight Choreographer frame-callback lifecycle gate shared by
 * [VirtualDisplayMonitorOverlay] and [PhoneOverlayController].
 * Prevents duplicate registrations, stale/re-entrant rescheduling, and lost
 * wakeups when an overlay window is torn down and recreated in the same frame.
 */
internal class OverlayPulseLoopGate(
    private val postFrame: () -> Unit,
    private val removeFrame: () -> Unit
) {
    var isRunning: Boolean = false
        private set

    fun start(shouldRun: Boolean = true): Boolean {
        if (!shouldRun || isRunning) return false
        isRunning = true
        try {
            postFrame()
        } catch (t: Throwable) {
            isRunning = false
            throw t
        }
        return true
    }

    fun stop(): Boolean {
        val wasRunning = isRunning
        isRunning = false
        if (wasRunning) {
            removeFrame()
        }
        return wasRunning
    }

    fun sync(shouldRun: Boolean) {
        if (shouldRun) {
            start(true)
        } else {
            stop()
        }
    }

    fun beginFrame(shouldRun: Boolean): Boolean {
        if (!isRunning || !shouldRun) {
            isRunning = false
            return false
        }
        return true
    }

    fun finishFrame(shouldRun: Boolean): Boolean {
        if (!isRunning || !shouldRun) {
            isRunning = false
            return false
        }
        try {
            postFrame()
        } catch (t: Throwable) {
            isRunning = false
            throw t
        }
        return true
    }
}
