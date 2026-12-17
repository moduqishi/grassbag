package dev.grassbag.grassbag

import android.animation.Animator
import android.animation.AnimatorListenerAdapter
import android.animation.ValueAnimator
import android.content.Context
import android.content.res.ColorStateList
import android.content.res.Configuration
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.ColorFilter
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
import android.graphics.drawable.Drawable
import android.graphics.drawable.GradientDrawable
import android.graphics.drawable.RippleDrawable
import android.hardware.display.DisplayManager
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
import android.view.HapticFeedbackConstants
import android.view.MotionEvent
import android.view.Surface
import android.view.TextureView
import android.view.View
import android.view.ViewConfiguration
import android.view.ViewOutlineProvider
import android.view.WindowInsets
import android.view.WindowManager
import android.view.animation.DecelerateInterpolator
import android.view.animation.OvershootInterpolator
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.TextView
import androidx.core.graphics.ColorUtils
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.hypot
import kotlin.math.min
import kotlin.math.sin

/**
 * Floating preview for GrassBag's isolated Android VirtualDisplay.
 *
 * Features:
 * - Live hardware-accelerated `TextureView` preview of the background virtual display (`displayId > 0`)
 * - Integrated real-time AI gesture telemetry overlay (tap ripples, long-press rings, swipe trails, typing pill)
 * - 3 smoothly switchable viewport sizes (Compact 148dp / Standard 188dp / Large 256dp)
 * - Magnetic edge-docked Liquid Glass pill mode (retains the underlying virtual display)
 * - Interactive Takeover toggle (`接管`): directly tap/swipe inside the floating monitor to control the virtual app
 * - Persistent pause, takeover and emergency stop controls; screen changes are explicit options
 */
class VirtualDisplayMonitorOverlay private constructor(private val appContext: Context) {

    private enum class SizeTier(val widthDp: Int, val badge: String) {
        COMPACT(150, "小"),
        STANDARD(192, "中"),
        LARGE(254, "大")
    }

    private enum class DisplayMode {
        MONITOR,
        DOCKED_LEFT,
        DOCKED_RIGHT
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private val touchIoExecutor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "gb-vdisp-touch").apply { isDaemon = true }
    }

    @Volatile
    private var container: FrameLayout? = null
    private var layoutParams: WindowManager.LayoutParams? = null
    private var attachedWm: WindowManager? = null
    private var textureView: TextureView? = null
    private class PreviewSurface(val surface: Surface) {
        private var released = false

        fun release() {
            if (released) return
            released = true
            VirtualDisplayController.detachPreviewSurface(surface)
            surface.release()
        }
    }

    private var ownedSurface: PreviewSurface? = null
    private var fxOverlay: VirtualGestureFxView? = null
    private var standbyOverlay: View? = null
    private var refreshMonitorChrome: (() -> Unit)? = null
    private var disposeMonitorChrome: (() -> Unit)? = null
    private var statusDotView: View? = null
    private var snapAnimator: ValueAnimator? = null
    private var bezelDrawable: LiquidGlassBezelDrawable? = null

    private var mode: DisplayMode = DisplayMode.MONITOR
    private var sizeTier: SizeTier = SizeTier.STANDARD
    private val interactiveMode = AtomicBoolean(false)
    @Volatile private var boundDisplayId = Display.INVALID_DISPLAY
    // null while mounted means this is the user's explicit preview, not a task window.
    @Volatile private var taskOwner: PhoneDisplayTurns.Turn? = null
    private val stepCount = AtomicInteger(0)

    private var virtualW: Int = 720
    private var virtualH: Int = 1560
    private var currentAppLabel: String = "虚拟屏"
    private var currentActionLabel: String = "后台独立运行 · 不占用主屏"
    private var savedMonitorX: Int = Int.MIN_VALUE
    private var savedMonitorY: Int = Int.MIN_VALUE

    fun isVisible(): Boolean = container != null

    fun isDocked(): Boolean = mode != DisplayMode.MONITOR

    fun isInteractive(): Boolean = interactiveMode.get()

    /** UI thread only. Includes the docked handle as well as the expanded controls. */
    internal fun gestureSurface(): View? = container

    fun show(
        width: Int = 720,
        height: Int = 1560,
        appLabel: String? = null,
        actionLabel: String? = null,
        expandFromDock: Boolean = false,
        displayId: Int = VirtualDisplayController.activeDisplayId()
    ) {
        mainHandler.post {
            showNow(width, height, appLabel, actionLabel, expandFromDock, displayId, owner = null)
        }
    }

    internal fun showTaskIfReady(displayId: Int) {
        val step = SafetyGate.displayTurns.pending(displayId) ?: return
        mainHandler.post {
            if (SafetyGate.displayTurns.pending(displayId) !== step ||
                !SafetyGate.isTurnActiveForSession(step.turn.session, step.turn.id) ||
                SafetyGate.isEmergencyStoppedForCall(step.turn.id) ||
                VirtualDisplayController.inputFrameTicket(displayId) == null
            ) return@post
            // Do not steal a manually opened preview, nor undo a user's dock or takeover.
            if (container != null && boundDisplayId == displayId) {
                if (taskOwner != null) taskOwner = step.turn
                if (step.expand && isDocked()) {
                    mode = DisplayMode.MONITOR
                    rebuildCurrentWindow(animate = true)
                }
                return@post
            }
            val (width, height) = VirtualDisplayController.displaySize()
            showNow(width, height, currentAppLabel, currentActionLabel, false, displayId, step.turn)
        }
    }

    internal fun dismissRetiredTask() {
        mainHandler.post {
            val owner = taskOwner ?: return@post
            if (!SafetyGate.displayTurns.owns(owner)) dismiss(immediate = true, displayId = boundDisplayId)
        }
    }

    private fun showNow(
        width: Int, height: Int, appLabel: String?, actionLabel: String?,
        expandFromDock: Boolean, displayId: Int, owner: PhoneDisplayTurns.Turn?
    ) {
        if (displayId <= Display.DEFAULT_DISPLAY ||
            displayId != VirtualDisplayController.activeDisplayId()
        ) return
        val differentDisplay = displayId != boundDisplayId
        boundDisplayId = displayId
        taskOwner = owner
        if (width > 0 && height > 0) {
            virtualW = width
            virtualH = height
        }
        if (!appLabel.isNullOrBlank() || differentDisplay) currentAppLabel = appLabel ?: "虚拟屏"
        if (!actionLabel.isNullOrBlank() || differentDisplay) currentActionLabel = actionLabel ?: "等待虚拟屏画面"
        if (expandFromDock || differentDisplay) mode = DisplayMode.MONITOR
        if (differentDisplay) MainHudPauseGeneration.shared.setLatch(interactiveMode, false)
        if (container != null) {
            if (expandFromDock || differentDisplay) rebuildCurrentWindow(animate = true)
            else refreshLabelsAndState()
            return
        }
        attachWindow(animate = true)
    }

    fun dock(toRight: Boolean = true) {
        mainHandler.post {
            if (container == null) return@post
            mode = if (toRight) DisplayMode.DOCKED_RIGHT else DisplayMode.DOCKED_LEFT
            MainHudPauseGeneration.shared.setLatch(interactiveMode, false)
            detachPreviewSurfaceLocked()
            rebuildCurrentWindow(animate = true)
        }
    }

    fun updateStatus(
        actionLabel: String? = null,
        appLabel: String? = null,
        incrementStep: Boolean = false,
        completed: Boolean = false
    ) {
        if (!actionLabel.isNullOrBlank()) currentActionLabel = actionLabel
        if (!appLabel.isNullOrBlank()) currentAppLabel = appLabel
        if (incrementStep) stepCount.incrementAndGet()
        mainHandler.post {
            if (container == null) return@post
            bezelDrawable?.setVisualState(
                when {
                    completed -> LiquidGlassBezelDrawable.VisualState.COMPLETED
                    SafetyGate.isPaused() -> LiquidGlassBezelDrawable.VisualState.PAUSED
                    interactiveMode.get() -> LiquidGlassBezelDrawable.VisualState.INTERACTIVE
                    else -> LiquidGlassBezelDrawable.VisualState.ACTIVE
                }
            )
            refreshLabelsAndState()
        }
    }

    fun resetSteps() {
        stepCount.set(0)
        mainHandler.post { refreshLabelsAndState() }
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
            fxOverlay?.emitTypeBadge(if (clean.length > 16) clean.take(16) + "…" else clean)
        }
    }

    fun refreshTheme() {
        mainHandler.post {
            if (container != null) {
                rebuildCurrentWindow(animate = false)
            }
        }
    }

    fun dismiss(immediate: Boolean = false, displayId: Int? = null) {
        val doDismiss = dismiss@{
            if (displayId != null && displayId != boundDisplayId) return@dismiss
            boundDisplayId = Display.INVALID_DISPLAY
            taskOwner = null
            MainHudPauseGeneration.shared.setLatch(interactiveMode, false)
            stepCount.set(0)
            snapAnimator?.cancel()
            snapAnimator = null
            detachPreviewSurfaceLocked()
            val view = container
            val wm = attachedWm
            val params = layoutParams
            container = null
            attachedWm = null
            layoutParams = null
            clearViewRefs()
            if (view != null && wm != null) {
                view.animate().cancel()
                // Once detached from hit testing, a fading view must no longer accept touches.
                val safeToFade = !immediate && params != null && runCatching {
                    params.flags = params.flags or WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE
                    wm.updateViewLayout(view, params)
                }.isSuccess
                if (!safeToFade) {
                    runCatching { if (view.isAttachedToWindow) wm.removeViewImmediate(view) }
                } else {
                    view.animate()
                        .alpha(0f)
                        .scaleX(0.88f)
                        .scaleY(0.88f)
                        .setDuration(180L)
                        .setInterpolator(DecelerateInterpolator())
                        .setListener(object : AnimatorListenerAdapter() {
                            override fun onAnimationEnd(animation: Animator) {
                                runCatching { if (view.isAttachedToWindow) wm.removeViewImmediate(view) }
                            }
                        })
                        .start()
                }
            }
        }
        if (immediate && Looper.myLooper() == Looper.getMainLooper()) {
            doDismiss()
        } else {
            mainHandler.post(doDismiss)
        }
    }

    private fun detachPreviewSurfaceLocked() {
        val previous = ownedSurface
        ownedSurface = null
        textureView = null
        previous?.release()
    }

    private fun clearViewRefs() {
        fxOverlay?.stopImmediately()
        fxOverlay = null
        standbyOverlay = null
        disposeMonitorChrome?.invoke()
        disposeMonitorChrome = null
        refreshMonitorChrome = null
        statusDotView = null
        bezelDrawable = null
    }

    private fun resolveWindowTarget(): Triple<Context, WindowManager, Int>? {
        val svc = GrassBagAccessibilityService.current()
        if (svc != null) {
            val wm = svc.getSystemService(Context.WINDOW_SERVICE) as? WindowManager
            if (wm != null) {
                return Triple(svc, wm, WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY)
            }
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M && Settings.canDrawOverlays(appContext)) {
            val wm = appContext.getSystemService(Context.WINDOW_SERVICE) as? WindowManager
            if (wm != null) {
                val type = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
                } else {
                    @Suppress("DEPRECATION")
                    WindowManager.LayoutParams.TYPE_PHONE
                }
                return Triple(appContext, wm, type)
            }
        }
        return null
    }

    private fun isDarkPalette(): Boolean {
        val sp = appContext.getSharedPreferences("gb_native_ui_v1", Context.MODE_PRIVATE)
        val systemDark = (appContext.resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK) ==
            Configuration.UI_MODE_NIGHT_YES
        val followSystem = sp.getBoolean("followSystemTheme", !sp.contains("isDark"))
        return if (followSystem) systemDark else sp.getBoolean("isDark", systemDark)
    }

    private fun resolveAccentColors(): Pair<Int, Int> {
        val sp = appContext.getSharedPreferences("gb_native_ui_v1", Context.MODE_PRIVATE)
        val dark = isDarkPalette()
        val defaultPrimary = if (dark) Color.parseColor("#54AAE8") else Color.parseColor("#2A78B5")
        val defaultHi = if (dark) Color.parseColor("#84C6F5") else Color.parseColor("#4D9CD6")
        return sp.getInt("accentPrimary", defaultPrimary) to sp.getInt("accentHi", defaultHi)
    }

    private data class ScreenBounds(val width: Int, val height: Int, val topInset: Int, val bottomInset: Int)

    private fun screenBounds(ctx: Context, wm: WindowManager): ScreenBounds {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val m = runCatching { wm.currentWindowMetrics }.getOrNull()
            if (m != null && m.bounds.width() > 0 && m.bounds.height() > 0) {
                val insets = runCatching {
                    m.windowInsets.getInsetsIgnoringVisibility(
                        WindowInsets.Type.systemBars() or WindowInsets.Type.displayCutout()
                    )
                }.getOrNull()
                return ScreenBounds(
                    width = m.bounds.width(),
                    height = m.bounds.height(),
                    topInset = insets?.top ?: dp(ctx, 28),
                    bottomInset = insets?.bottom ?: dp(ctx, 24)
                )
            }
        }
        val dm = ctx.resources.displayMetrics
        return ScreenBounds(dm.widthPixels.coerceAtLeast(360), dm.heightPixels.coerceAtLeast(640), dp(ctx, 28), dp(ctx, 24))
    }

    private fun attachWindow(animate: Boolean) {
        val target = resolveWindowTarget() ?: return
        val (ctx, wm, winType) = target
        val root = FrameLayout(ctx)
        val params = WindowManager.LayoutParams(
            WindowManager.LayoutParams.WRAP_CONTENT,
            WindowManager.LayoutParams.WRAP_CONTENT,
            winType,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN or
                WindowManager.LayoutParams.FLAG_HARDWARE_ACCELERATED,
            PixelFormat.TRANSLUCENT
        ).apply {
            avoidPhoneKeyboard()
            gravity = Gravity.TOP or Gravity.START
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                layoutInDisplayCutoutMode = WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
            }
        }
        container = root
        layoutParams = params
        attachedWm = wm
        populateWindowContent(ctx, wm, root, params)
        val added = runCatching {
            wm.addView(root, params)
            true
        }.getOrDefault(false)
        if (!added) {
            detachPreviewSurfaceLocked()
            container = null
            layoutParams = null
            attachedWm = null
            clearViewRefs()
            return
        }
        if (animate) {
            root.alpha = 0f
            root.scaleX = 0.86f
            root.scaleY = 0.86f
            root.animate()
                .alpha(1f)
                .scaleX(1f)
                .scaleY(1f)
                .setDuration(260L)
                .setInterpolator(OvershootInterpolator(1.05f))
                .start()
        }
    }

    private fun rebuildCurrentWindow(animate: Boolean) {
        val root = container ?: return
        val params = layoutParams ?: return
        val wm = attachedWm ?: return
        val ctx = root.context
        detachPreviewSurfaceLocked()
        clearViewRefs()
        root.removeAllViews()
        populateWindowContent(ctx, wm, root, params)
        runCatching { if (root.isAttachedToWindow) wm.updateViewLayout(root, params) }
        if (animate) {
            root.scaleX = 0.94f
            root.scaleY = 0.94f
            root.animate()
                .scaleX(1f)
                .scaleY(1f)
                .setDuration(190L)
                .setInterpolator(DecelerateInterpolator())
                .start()
        }
    }

    private fun populateWindowContent(
        ctx: Context,
        wm: WindowManager,
        root: FrameLayout,
        params: WindowManager.LayoutParams
    ) {
        val dark = isDarkPalette()
        val (accentPrimary, accentHi) = resolveAccentColors()
        val bounds = screenBounds(ctx, wm)

        if (mode != DisplayMode.MONITOR) {
            buildDockedPill(ctx, wm, root, params, bounds, dark, accentPrimary, accentHi)
            return
        }

        val cardW = min(dp(ctx, sizeTier.widthDp), (bounds.width * 0.72f).toInt()).coerceAtLeast(dp(ctx, 138))
        val pad = dp(ctx, 7)
        val innerW = (cardW - pad * 2).coerceAtLeast(dp(ctx, 110))
        val aspect = (virtualH.toFloat() / virtualW.coerceAtLeast(1).toFloat()).coerceIn(1.65f, 2.25f)
        val maxViewportH = (bounds.height * 0.52f).toInt().coerceAtLeast(dp(ctx, 200))
        val viewportH = min((innerW * aspect).toInt(), maxViewportH)

        val bezelRadius = dp(ctx, 27).toFloat()
        val bezel = LiquidGlassBezelDrawable(
            dark = dark,
            accentPrimary = accentPrimary,
            accentHi = accentHi,
            cornerRadiusPx = bezelRadius,
            quiet = true,
            initialState = when {
                SafetyGate.isPaused() -> LiquidGlassBezelDrawable.VisualState.PAUSED
                interactiveMode.get() -> LiquidGlassBezelDrawable.VisualState.INTERACTIVE
                else -> LiquidGlassBezelDrawable.VisualState.ACTIVE
            }
        )
        bezelDrawable = bezel

        val shell = LinearLayout(ctx).apply {
            orientation = LinearLayout.VERTICAL
            background = bezel
            setPadding(0, pad, 0, pad)
            clipToOutline = true
            outlineProvider = object : ViewOutlineProvider() {
                override fun getOutline(view: View, outline: Outline) {
                    outline.setRoundRect(0, 0, view.width, view.height, bezelRadius)
                }
            }
        }

        val ink = Color.parseColor(if (dark) "#F5F9FF" else "#0F1E2E")
        val quietInk = Color.parseColor(if (dark) "#BED0E2" else "#40556B")
        // On light glass include our own red button wash when selecting the text ink.
        val stopInk = Color.parseColor(if (dark) "#FFA8A3" else "#A52E2A")
        val minimumControl = dp(ctx, 48)
        val activeInk = Color.parseColor(if (dark) "#96E2CA" else "#0B5D4A")
        val pausedInk = Color.parseColor(if (dark) "#E9BC78" else "#775421")
        val header = LinearLayout(ctx).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            minimumHeight = minimumControl
            setPaddingRelative(dp(ctx, 10), 0, 0, 0)
        }
        val screenLabel = TextView(ctx).apply {
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
            setTypeface(Typeface.create("sans-serif-medium", Typeface.NORMAL))
            setTextColor(ink)
            includeFontPadding = false
            maxLines = 2
            ellipsize = TextUtils.TruncateAt.END
            accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
        }
        val appTitle = TextView(ctx).apply {
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
            setTypeface(Typeface.create("sans-serif-medium", Typeface.BOLD))
            setTextColor(ink)
            includeFontPadding = false
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
        }
        val identity = LinearLayout(ctx).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_VERTICAL
            addView(screenLabel)
            addView(appTitle)
        }
        header.addView(identity, LinearLayout.LayoutParams(0, -2, 1f))
        attachDragBehavior(header, root, wm, params, cardW, bounds)
        shell.addView(header, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT))

        // ---- 2. Rounded Hardware-Accelerated Live Virtual Screen Viewport ----
        val viewportRadius = dp(ctx, 19).toFloat()
        val viewportFrame = FrameLayout(ctx).apply {
            background = GradientDrawable(
                GradientDrawable.Orientation.TOP_BOTTOM,
                intArrayOf(
                    if (dark) Color.parseColor("#0B1119") else Color.parseColor("#121A24"),
                    if (dark) Color.parseColor("#111B27") else Color.parseColor("#182330")
                )
            ).apply {
                cornerRadius = viewportRadius
            }
            clipToOutline = true
            outlineProvider = object : ViewOutlineProvider() {
                override fun getOutline(view: View, outline: Outline) {
                    outline.setRoundRect(0, 0, view.width, view.height, viewportRadius)
                }
            }
        }

        val previewDisplayId = boundDisplayId
        val standbyTitle = TextView(ctx).apply {
            gravity = Gravity.CENTER
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
            setTypeface(Typeface.create("sans-serif-medium", Typeface.NORMAL))
            setTextColor(Color.parseColor(if (dark) "#F5F9FF" else "#0F1E2E"))
        }
        val standbyHint = TextView(ctx).apply {
            gravity = Gravity.CENTER
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
            setTextColor(quietInk)
        }
        val standby = LinearLayout(ctx).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER
            setBackgroundColor(Color.parseColor(if (dark) "#16222F" else "#E9F0F7"))
            setPadding(dp(ctx, 14), dp(ctx, 12), dp(ctx, 14), dp(ctx, 12))
            accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
            addView(ImageView(ctx).apply {
                scaleType = ImageView.ScaleType.FIT_CENTER
                setImageDrawable(MonitorIcon(MonitorGlyph.SCREEN, quietInk))
                importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
            }, LinearLayout.LayoutParams(dp(ctx, 23), dp(ctx, 23)).apply { bottomMargin = dp(ctx, 8) })
            addView(standbyTitle)
            addView(standbyHint, LinearLayout.LayoutParams(-2, -2).apply { topMargin = dp(ctx, 4) })
        }
        standbyOverlay = standby
        val frameNotice = MonitorFrameNotice(mainHandler) { phase ->
            if (phase == MonitorFramePhase.VERIFIED) {
                standby.animate().alpha(0f).setDuration(170L)
                    .withEndAction {
                        // A loss can happen while the reveal is still in flight.
                        if (standby.alpha == 0f) standby.visibility = View.GONE
                    }.start()
            } else {
                standby.animate().cancel()
                standby.alpha = 1f
                standby.visibility = View.VISIBLE
                standbyTitle.text = if (phase == MonitorFramePhase.WAITING) "等待画面" else "暂无画面"
                standbyHint.text = "画面恢复后可接管"
            }
            refreshMonitorChrome?.invoke()
        }
        frameNotice.awaitFrame()

        val tv = TextureView(ctx)
        tv.isOpaque = false
        tv.surfaceTextureListener = object : TextureView.SurfaceTextureListener {
            private var listenerSurface: PreviewSurface? = null
            private var frameAvailable = false

            override fun onSurfaceTextureAvailable(st: SurfaceTexture, w: Int, h: Int) {
                if (textureView !== tv || previewDisplayId != VirtualDisplayController.activeDisplayId()) return
                st.setDefaultBufferSize(virtualW, virtualH)
                releaseListenerSurface()
                val surface = PreviewSurface(Surface(st))
                listenerSurface = surface
                frameAvailable = false
                frameNotice.awaitFrame()
                if (VirtualDisplayController.attachPreviewSurface(
                        surface.surface, previewDisplayId, onFrameProven = { revealVerifiedFrame(surface) }
                    ) { reqW, reqH ->
                        if (textureView === tv && frameAvailable && tv.isAvailable) {
                            runCatching { tv.getBitmap(reqW, reqH) }.getOrNull()
                        } else {
                            null
                        }
                    }
                ) {
                    ownedSurface = surface
                } else {
                    releaseListenerSurface()
                    frameNotice.unavailable()
                }
            }

            override fun onSurfaceTextureSizeChanged(st: SurfaceTexture, w: Int, h: Int) {
                if (textureView === tv) st.setDefaultBufferSize(virtualW, virtualH)
            }

            override fun onSurfaceTextureDestroyed(st: SurfaceTexture): Boolean {
                releaseListenerSurface()
                return true
            }

            private fun releaseListenerSurface() {
                val old = listenerSurface ?: return
                listenerSurface = null
                frameAvailable = false
                if (ownedSurface === old) {
                    ownedSurface = null
                    frameNotice.unavailable()
                }
                old.release()
            }

            override fun onSurfaceTextureUpdated(st: SurfaceTexture) {
                val source = listenerSurface ?: return
                if (textureView !== tv || ownedSurface !== source ||
                    !VirtualDisplayController.notePreviewFrame(previewDisplayId, source.surface, st.timestamp)
                ) return
                revealVerifiedFrame(source)
            }

            private fun revealVerifiedFrame(source: PreviewSurface) {
                if (textureView !== tv || ownedSurface !== source || listenerSurface !== source) return
                frameAvailable = true  // Keep the existing provider contract for the direct fallback.
                frameNotice.verified()
            }
        }
        textureView = tv
        viewportFrame.addView(tv, FrameLayout.LayoutParams(-1, -1))
        viewportFrame.addView(standby, FrameLayout.LayoutParams(-1, -1))

        // Live AI gesture telemetry overlay (tap ripples, swipe comet trails, typing pills)
        val fx = VirtualGestureFxView(ctx, accentPrimary, accentHi)
        fxOverlay = fx
        viewportFrame.addView(fx, FrameLayout.LayoutParams(FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT))

        // Viewport touch handling:
        // - In interactive takeover mode: map touches directly into VirtualDisplay tap/swipe!
        // - In normal monitor mode: drag anywhere on the preview to reposition smoothly!
        attachViewportInteraction(viewportFrame, root, wm, params, cardW, bounds, previewDisplayId)

        // Under IME / large-text constraints give the complete action rail priority.
        shell.addView(viewportFrame, LinearLayout.LayoutParams(innerW, viewportH, 1f).apply {
            marginStart = pad
            marginEnd = pad
        })

        // The rail stays outside the picture, even during takeover. Only this
        // explicit options panel covers it, so a normal tap is never repurposed.
        val options = LinearLayout(ctx).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(ctx, 10), dp(ctx, 8), dp(ctx, 10), dp(ctx, 5))
        }
        val optionsScroll = android.widget.ScrollView(ctx).apply {
            background = GradientDrawable().apply {
                cornerRadius = dp(ctx, 13).toFloat()
                setColor(Color.parseColor(if (dark) "#23322C" else "#F6F9F6"))
            }
            clipToOutline = true
            isClickable = true
            overScrollMode = View.OVER_SCROLL_IF_CONTENT_SCROLLS
            accessibilityPaneTitle = "虚拟屏选项"
            addView(options, FrameLayout.LayoutParams(-1, -2))
        }
        val optionsLayer = FrameLayout(ctx).apply {
            setBackgroundColor(ColorUtils.setAlphaComponent(Color.BLACK, if (dark) 112 else 52))
            visibility = View.GONE
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
            addView(optionsScroll, FrameLayout.LayoutParams(-1, -2, Gravity.BOTTOM).apply {
                setMargins(dp(ctx, 5), dp(ctx, 5), dp(ctx, 5), dp(ctx, 5))
            })
        }
        viewportFrame.addView(optionsLayer, FrameLayout.LayoutParams(-1, -1))
        val optionDetail = TextView(ctx).apply {
            setTextColor(quietInk)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 10.5f)
            maxLines = 3
            ellipsize = TextUtils.TruncateAt.END
            setPadding(dp(ctx, 3), dp(ctx, 6), dp(ctx, 3), dp(ctx, 6))
        }
        options.addView(optionDetail, LinearLayout.LayoutParams(-1, -2))
        fun option(label: String, description: String = label, action: () -> Unit) {
            val item = MonitorMenuButton(ctx).apply {
                text = label
                contentDescription = description
                gravity = Gravity.CENTER_VERTICAL or Gravity.START
                setTextColor(if (label == "关闭虚拟屏") stopInk else ink)
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
                setPadding(dp(ctx, 5), 0, dp(ctx, 5), 0)
                setTypeface(Typeface.create("sans-serif-medium", Typeface.NORMAL))
                background = monitorRipple(ctx, ink)
                minimumHeight = minimumControl
                isFocusable = true
                setOnClickListener {
                    performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
                    action()
                }
            }
            options.addView(item, LinearLayout.LayoutParams(-1, -2))
        }
        var optionsOpen = false
        fun toggleOptions(open: Boolean) {
            optionsOpen = open
            optionsLayer.visibility = if (open) View.VISIBLE else View.GONE
            standby.importantForAccessibility = if (open) View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS
                else View.IMPORTANT_FOR_ACCESSIBILITY_AUTO
            refreshMonitorChrome?.invoke()
        }
        optionsLayer.setOnClickListener { toggleOptions(false) }
        option("预览大小 · ${sizeTier.badge}", "调整预览大小，当前${sizeTier.badge}") {
            sizeTier = when (sizeTier) {
                SizeTier.COMPACT -> SizeTier.STANDARD
                SizeTier.STANDARD -> SizeTier.LARGE
                SizeTier.LARGE -> SizeTier.COMPACT
            }
            rebuildCurrentWindow(animate = true)
        }
        option("贴边收起") {
            val curX = layoutParams?.x ?: 0
            dock(toRight = curX + cardW / 2 >= bounds.width / 2)
        }
        option("切回主屏", "明确在主屏继续当前应用") {
            val owner = taskOwner
            fun ownsPreview() = container === root && boundDisplayId == previewDisplayId &&
                taskOwner === owner && (owner == null || SafetyGate.displayTurns.owns(owner))
            if (!root.isAttachedToWindow || !ownsPreview()) return@option
            toggleOptions(false)
            val ticket = if (frameNotice.phase == MonitorFramePhase.VERIFIED)
                VirtualDisplayController.captureUiHandoff(previewDisplayId, ::ownsPreview) else null
            if (ticket == null) {
                updateStatus(actionLabel = "请确认虚拟屏画面后重试")
                return@option
            }
            touchIoExecutor.execute {
                val moved = VirtualDisplayController.handoffCurrentVirtualAppToMainFromUi(appContext, ticket)
                mainHandler.post {
                    if (ownsPreview()) {
                        updateStatus(actionLabel = if (moved) "已切到主屏继续操作" else "未确认切回主屏，请手动检查")
                    }
                }
            }
        }
        option("关闭虚拟屏", "关闭虚拟屏，不同于急停") {
            VirtualDisplayController.stop(hideMonitor = true)
        }

        val rail = LinearLayout(ctx).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            background = GradientDrawable().apply {
                cornerRadius = dp(ctx, 16).toFloat()
                setColor(Color.parseColor(if (dark) "#183F566F" else "#148A9EB3"))
            }
        }
        val pauseBtn = buildMonitorButton(ctx, ink, labelBelow = true) {
            val next = !SafetyGate.isPaused()
            SafetyGate.setPaused(next)
            PhoneOverlayController.getInstance(appContext).syncPausedState(next)
            updateStatus(actionLabel = if (next) "已暂停虚拟屏操作" else "已恢复执行")
        }
        fun takeoverAllowed(interactive: Boolean, stopped: Boolean): Boolean =
            canToggleVirtualTakeover(previewDisplayId, frameNotice.phase,
                !interactive && !stopped && frameNotice.phase == MonitorFramePhase.VERIFIED &&
                    VirtualDisplayController.inputFrameTicket(previewDisplayId) != null,
                stopped, interactive)
        val interactBtn = buildMonitorButton(ctx, ink, labelBelow = true) {
            if (root !== container || !root.isAttachedToWindow || boundDisplayId != previewDisplayId) {
                return@buildMonitorButton
            }
            val wasInteractive = interactiveMode.get()
            if (!takeoverAllowed(wasInteractive, SafetyGate.isEmergencyStopped())) {
                // A frame can be invalidated after draw but before the touch is dispatched.
                refreshMonitorChrome?.invoke()
                return@buildMonitorButton
            }
            toggleOptions(false)
            val nowInteractive = !wasInteractive
            MainHudPauseGeneration.shared.setLatch(interactiveMode, nowInteractive)
            updateStatus(
                actionLabel = if (nowInteractive) "已接管虚拟屏" else "已切回监看模式"
            )
            refreshLabelsAndState()
        }
        val stopBtn = buildMonitorButton(ctx, stopInk, labelBelow = true, emphasized = true) {
            SafetyGate.triggerEmergencyStop()
            PhoneOverlayController.getInstance(appContext).hideHud()
            updateStatus(actionLabel = "已触发急停保护")
        }
        val moreBtn = buildMonitorButton(ctx, ink, labelBelow = false) {
            toggleOptions(!optionsOpen)
        }
        val narrowRail = cardW < minimumControl * 3
        fun addControl(to: LinearLayout, button: MonitorControl) =
            to.addView(button, LinearLayout.LayoutParams(0, -2, 1f))
        addControl(rail, pauseBtn)
        addControl(rail, interactBtn)
        if (!narrowRail) addControl(rail, stopBtn)
        header.addView(moreBtn, LinearLayout.LayoutParams(minimumControl, -2))
        shell.addView(rail, LinearLayout.LayoutParams(-1, -2))
        if (narrowRail) {
            val lastRail = LinearLayout(ctx).apply { gravity = Gravity.CENTER }
            lastRail.addView(stopBtn, LinearLayout.LayoutParams(minimumControl, -2))
            shell.addView(lastRail, LinearLayout.LayoutParams(-1, -2))
        }

        var alive = true
        refreshMonitorChrome = monitor@{
            if (!alive) return@monitor
            val paused = SafetyGate.isPaused()
            val stopped = SafetyGate.isEmergencyStopped()
            val interactive = interactiveMode.get()
            val labels = virtualMonitorLabels(
                previewDisplayId, frameNotice.phase, currentAppLabel, stepCount.get(), stopped, paused, interactive
            )
            // With no app title, use the available second line for the entire safety label.
            val caption = if (labels.app.isBlank()) labels.status.replaceFirst(" · ", "\n") else labels.status
            if (screenLabel.text != caption) screenLabel.text = caption
            if (screenLabel.contentDescription != labels.status) screenLabel.contentDescription = labels.status
            screenLabel.setTextColor(when {
                stopped -> stopInk
                frameNotice.phase != MonitorFramePhase.VERIFIED -> quietInk
                paused -> pausedInk
                labels.takingOver -> activeInk
                else -> quietInk
            })
            if (appTitle.text != labels.app) appTitle.text = labels.app
            appTitle.visibility = if (labels.app.isBlank()) View.GONE else View.VISIBLE
            if (interactBtn.isSelected != labels.takingOver) {
                interactBtn.isSelected = labels.takingOver
                interactBtn.background = monitorRipple(ctx, activeInk, labels.takingOver)
            }
            if (optionsOpen) {
                val steps = stepCount.get()
                val detail = if (frameNotice.phase != MonitorFramePhase.VERIFIED) labels.status else
                    listOfNotNull(currentAppLabel.takeUnless { it == "虚拟屏" },
                        if (steps > 0) "${steps}步" else null, currentActionLabel)
                        .joinToString(" · ")
                if (optionDetail.text != detail) optionDetail.text = detail
            }
            pauseBtn.face(if (paused) MonitorGlyph.PLAY else MonitorGlyph.PAUSE,
                if (paused) "继续" else "暂停", if (paused) "继续 AI 手机操控" else "暂停 AI 手机操控",
                if (paused) pausedInk else ink)
            val canToggle = takeoverAllowed(interactive, stopped)
            interactBtn.isEnabled = canToggle
            val interactCaption = when {
                interactive -> "退出接管，恢复监看"
                canToggle -> "接管虚拟屏"
                stopped -> "已急停，不能接管"
                else -> "画面尚未就绪，恢复后可接管"
            }
            interactBtn.face(if (interactive) MonitorGlyph.WATCH else MonitorGlyph.TAKE,
                if (interactive) "监看" else if (canToggle) "接管" else "不可接管",
                interactCaption, when {
                    labels.takingOver -> activeInk
                    !canToggle -> quietInk
                    else -> ink
                })
            stopBtn.face(MonitorGlyph.STOP, "急停", "急停手机操控", stopInk)
            moreBtn.face(if (optionsOpen) MonitorGlyph.CLOSE else MonitorGlyph.MORE,
                if (optionsOpen) "收起" else "选项", if (optionsOpen) "收起虚拟屏选项" else "展开虚拟屏选项", ink)
        }
        refreshLabelsAndState()

        val dm = ctx.getSystemService(DisplayManager::class.java)
        var displayWasOn = dm?.getDisplay(previewDisplayId)?.state == Display.STATE_ON
        fun observeDisplay() {
            val display = dm?.getDisplay(previewDisplayId)
            val on = display?.isValid == true && display.state == Display.STATE_ON
            if (!on) frameNotice.unavailable()
            else if (!displayWasOn && frameNotice.phase != MonitorFramePhase.VERIFIED) frameNotice.awaitFrame()
            displayWasOn = on
        }
        val displayListener = object : DisplayManager.DisplayListener {
            override fun onDisplayAdded(id: Int) = Unit
            override fun onDisplayChanged(id: Int) { if (alive && id == previewDisplayId) observeDisplay() }
            override fun onDisplayRemoved(id: Int) { if (alive && id == previewDisplayId) frameNotice.unavailable() }
        }
        val watchingDisplay = dm != null && runCatching { dm.registerDisplayListener(displayListener, mainHandler) }.isSuccess
        observeMonitorState {
            alive = false
            frameNotice.close()
            standby.animate().cancel()
            if (watchingDisplay) runCatching { dm?.unregisterDisplayListener(displayListener) }
        }

        root.addView(shell, FrameLayout.LayoutParams(cardW, FrameLayout.LayoutParams.WRAP_CONTENT))

        // Restore or default right-aligned PiP placement below status bar
        val minY = bounds.topInset + dp(ctx, 12)
        val reservedChrome = dp(ctx, if (narrowRail) 158 else 110)
        val maxY = (bounds.height - bounds.bottomInset - viewportH - reservedChrome).coerceAtLeast(minY)
        val defaultX = (bounds.width - cardW - dp(ctx, 12)).coerceAtLeast(dp(ctx, 8))
        params.x = if (savedMonitorX != Int.MIN_VALUE) {
            savedMonitorX.coerceIn(dp(ctx, 6), (bounds.width - cardW - dp(ctx, 6)).coerceAtLeast(dp(ctx, 6)))
        } else {
            defaultX
        }
        params.y = if (savedMonitorY != Int.MIN_VALUE) {
            savedMonitorY.coerceIn(minY, maxY)
        } else {
            (bounds.topInset + dp(ctx, 68)).coerceIn(minY, maxY)
        }
        params.width = cardW
        params.height = WindowManager.LayoutParams.WRAP_CONTENT
    }

    private fun buildDockedPill(
        ctx: Context,
        wm: WindowManager,
        root: FrameLayout,
        params: WindowManager.LayoutParams,
        bounds: ScreenBounds,
        dark: Boolean,
        accentPrimary: Int,
        accentHi: Int
    ) {
        val pillRadius = dp(ctx, 20).toFloat()
        val bezel = LiquidGlassBezelDrawable(
            dark = dark,
            accentPrimary = accentPrimary,
            accentHi = accentHi,
            cornerRadiusPx = pillRadius,
            initialState = if (SafetyGate.isPaused()) LiquidGlassBezelDrawable.VisualState.PAUSED else LiquidGlassBezelDrawable.VisualState.ACTIVE
        )
        bezelDrawable = bezel

        val pill = LinearLayout(ctx).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            background = bezel
            elevation = dp(ctx, 12).toFloat()
            setPadding(dp(ctx, 10), dp(ctx, 7), dp(ctx, 11), dp(ctx, 7))
        }
        val dockTarget = object : FrameLayout(ctx) {
            override fun getAccessibilityClassName(): CharSequence = "android.widget.Button"
        }.apply {
            // Keep the visible pill and original dock coordinates. Its
            // transparent surrounding height supplies the missing touch area.
            minimumHeight = dp(ctx, 48)
            minimumWidth = dp(ctx, 48)
            addView(pill, FrameLayout.LayoutParams(-2, -2, Gravity.CENTER_VERTICAL))
            isFocusable = true
            contentDescription = "展开虚拟屏预览"
            tooltipText = "展开虚拟屏预览"
            setOnClickListener { clicked ->
                val expectedMode = mode
                val expectedDisplay = boundDisplayId
                // Replacing the clicked view during touch dispatch can send it a
                // reentrant CANCEL while the root is removing its children.
                mainHandler.post {
                    if (root !== container || !clicked.isAttachedToWindow ||
                        expectedMode == DisplayMode.MONITOR || mode != expectedMode ||
                        expectedDisplay <= Display.DEFAULT_DISPLAY ||
                        boundDisplayId != expectedDisplay ||
                        VirtualDisplayController.activeDisplayId() != expectedDisplay
                    ) return@post
                    clicked.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
                    mode = DisplayMode.MONITOR
                    rebuildCurrentWindow(animate = true)
                }
            }
        }
        pill.importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS
        val dot = View(ctx).apply {
            background = GradientDrawable().apply {
                shape = GradientDrawable.OVAL
                setColor(if (SafetyGate.isPaused()) Color.parseColor("#F5A623") else accentHi)
            }
        }
        statusDotView = dot
        pill.addView(dot, LinearLayout.LayoutParams(dp(ctx, 8), dp(ctx, 8)).apply {
            marginEnd = dp(ctx, 6)
        })

        val label = TextView(ctx).apply {
            maxWidth = (bounds.width * 0.65f).toInt()
            ellipsize = TextUtils.TruncateAt.END
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 11.5f)
            typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
            setTextColor(if (dark) Color.parseColor("#F2F7FC") else Color.parseColor("#131D29"))
            maxLines = 1
        }
        pill.addView(label)
        refreshMonitorChrome = {
            val caption = virtualDockLabel(
                boundDisplayId, stepCount.get(), SafetyGate.isEmergencyStopped(), SafetyGate.isPaused(), interactiveMode.get()
            )
            if (label.text != caption) {
                label.text = caption
                dockTarget.contentDescription = "$caption，展开虚拟屏预览"
            }
        }
        observeMonitorState()
        refreshLabelsAndState()

        root.addView(dockTarget, FrameLayout.LayoutParams(FrameLayout.LayoutParams.WRAP_CONTENT, FrameLayout.LayoutParams.WRAP_CONTENT))

        // Font scaling and multi-digit display IDs can make the pill wider than 112dp.
        dockTarget.measure(
            View.MeasureSpec.makeMeasureSpec(bounds.width, View.MeasureSpec.AT_MOST),
            View.MeasureSpec.makeMeasureSpec(0, View.MeasureSpec.UNSPECIFIED)
        )
        val pillW = dockTarget.measuredWidth.coerceAtLeast(dp(ctx, 48))
        val minY = bounds.topInset + dp(ctx, 24)
        val maxY = (bounds.height - bounds.bottomInset - dp(ctx, 84)).coerceAtLeast(minY)
        params.width = WindowManager.LayoutParams.WRAP_CONTENT
        params.height = WindowManager.LayoutParams.WRAP_CONTENT
        params.x = if (mode == DisplayMode.DOCKED_LEFT) dp(ctx, 6) else (bounds.width - pillW - dp(ctx, 6)).coerceAtLeast(dp(ctx, 6))
        params.y = if (savedMonitorY != Int.MIN_VALUE) savedMonitorY.coerceIn(minY, maxY) else (bounds.topInset + dp(ctx, 120)).coerceIn(minY, maxY)
        attachDragBehavior(dockTarget, root, wm, params, pillW, bounds, isDockedPill = true)
    }

    private fun buildMonitorButton(ctx: Context, ink: Int, labelBelow: Boolean,
                                   emphasized: Boolean = false, action: () -> Unit): MonitorControl =
        MonitorControl(ctx, labelBelow).apply {
            background = monitorRipple(ctx, ink, emphasized)
            isFocusable = true
            setOnClickListener {
                performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
                action()
            }
        }

    private fun monitorRipple(ctx: Context, ink: Int, emphasized: Boolean = false): RippleDrawable {
        fun surface(color: Int) = GradientDrawable().apply {
            cornerRadius = dp(ctx, 15).toFloat()
            setColor(color)
        }
        return RippleDrawable(
            ColorStateList.valueOf(ColorUtils.setAlphaComponent(ink, 38)),
            if (emphasized) surface(ColorUtils.setAlphaComponent(ink, 24)) else null,
            surface(Color.WHITE)
        )
    }

    private enum class MonitorGlyph { PAUSE, PLAY, TAKE, WATCH, STOP, MORE, CLOSE, SCREEN }

    private class MonitorMenuButton(ctx: Context) : TextView(ctx) {
        override fun getAccessibilityClassName(): CharSequence = "android.widget.Button"
    }

    private class MonitorControl(ctx: Context, labelBelow: Boolean) : LinearLayout(ctx) {
        private data class Face(val glyph: MonitorGlyph, val label: String, val description: String, val tint: Int)
        private var face: Face? = null
        private val iconView = ImageView(ctx).apply {
            scaleType = ImageView.ScaleType.FIT_CENTER
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
        }
        private val titleView = if (labelBelow) TextView(ctx).apply {
            gravity = Gravity.CENTER
            includeFontPadding = false
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 11.5f)
            setTypeface(Typeface.create("sans-serif-medium", Typeface.NORMAL))
            maxLines = 2
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
        } else null

        init {
            orientation = VERTICAL
            gravity = Gravity.CENTER
            minimumWidth = dp(context, 48)
            minimumHeight = dp(context, 48)
            addView(iconView, LayoutParams(dp(context, 18), dp(context, 18)))
            titleView?.let {
                addView(it, LayoutParams(-2, -2).apply { topMargin = dp(context, 3) })
            }
        }

        fun face(glyph: MonitorGlyph, label: String, description: String, tint: Int) {
            val next = Face(glyph, label, description, tint)
            if (next == face) return
            face = next
            contentDescription = description
            tooltipText = description
            titleView?.text = label
            titleView?.setTextColor(tint)
            iconView.setImageDrawable(MonitorIcon(glyph, tint))
        }

        override fun getAccessibilityClassName(): CharSequence = "android.widget.Button"
    }

    private class MonitorIcon(private val glyph: MonitorGlyph, tint: Int) : Drawable() {
        private val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = tint
            strokeWidth = 1.9f
            strokeCap = Paint.Cap.ROUND
            strokeJoin = Paint.Join.ROUND
        }
        private val path = Path()

        override fun draw(canvas: Canvas) {
            val b = bounds
            if (b.isEmpty) return
            val save = canvas.save()
            canvas.translate(b.left.toFloat(), b.top.toFloat())
            canvas.scale(b.width() / 24f, b.height() / 24f)
            paint.style = Paint.Style.STROKE
            when (glyph) {
                MonitorGlyph.PAUSE -> {
                    canvas.drawLine(9f, 5.5f, 9f, 18.5f, paint)
                    canvas.drawLine(15f, 5.5f, 15f, 18.5f, paint)
                }
                MonitorGlyph.PLAY -> {
                    path.rewind(); path.moveTo(8f, 5.5f); path.lineTo(18.5f, 12f)
                    path.lineTo(8f, 18.5f); path.close()
                    canvas.drawPath(path, paint)
                }
                MonitorGlyph.TAKE -> {
                    path.rewind()
                    path.moveTo(5.5f, 10f); path.lineTo(5.5f, 5.5f); path.lineTo(10f, 5.5f)
                    path.moveTo(14f, 5.5f); path.lineTo(18.5f, 5.5f); path.lineTo(18.5f, 10f)
                    path.moveTo(18.5f, 14f); path.lineTo(18.5f, 18.5f); path.lineTo(14f, 18.5f)
                    path.moveTo(10f, 18.5f); path.lineTo(5.5f, 18.5f); path.lineTo(5.5f, 14f)
                    canvas.drawPath(path, paint)
                    canvas.drawCircle(12f, 12f, 2f, paint)
                }
                MonitorGlyph.WATCH -> {
                    path.rewind(); path.moveTo(4.5f, 12f)
                    path.cubicTo(8.5f, 6.5f, 15.5f, 6.5f, 19.5f, 12f)
                    path.cubicTo(15.5f, 17.5f, 8.5f, 17.5f, 4.5f, 12f)
                    canvas.drawPath(path, paint)
                    canvas.drawCircle(12f, 12f, 2f, paint)
                }
                MonitorGlyph.STOP -> {
                    paint.style = Paint.Style.FILL
                    canvas.drawRoundRect(6.5f, 6.5f, 17.5f, 17.5f, 2f, 2f, paint)
                }
                MonitorGlyph.MORE -> {
                    paint.style = Paint.Style.FILL
                    for (x in intArrayOf(6, 12, 18)) canvas.drawCircle(x.toFloat(), 12f, 1.25f, paint)
                }
                MonitorGlyph.CLOSE -> {
                    canvas.drawLine(7f, 7f, 17f, 17f, paint)
                    canvas.drawLine(17f, 7f, 7f, 17f, paint)
                }
                MonitorGlyph.SCREEN -> {
                    canvas.drawRoundRect(4f, 5.5f, 20f, 16.5f, 2.5f, 2.5f, paint)
                    canvas.drawLine(9.5f, 19.5f, 14.5f, 19.5f, paint)
                }
            }
            canvas.restoreToCount(save)
        }

        override fun getIntrinsicWidth() = 24
        override fun getIntrinsicHeight() = 24
        override fun setAlpha(alpha: Int) { paint.alpha = alpha; invalidateSelf() }
        override fun setColorFilter(filter: ColorFilter?) { paint.colorFilter = filter; invalidateSelf() }
        @Suppress("DEPRECATION")
        override fun getOpacity(): Int = PixelFormat.TRANSLUCENT
    }

    /** One presentational deadline per fresh consumer, never a frame or device poll. */
    private class MonitorFrameNotice(
        private val handler: Handler,
        private val changed: (MonitorFramePhase) -> Unit,
    ) {
        var phase = MonitorFramePhase.WAITING
            private set
        private var closed = false
        private var initialized = false
        private val timeout = Runnable { if (phase == MonitorFramePhase.WAITING) unavailable() }

        fun awaitFrame() {
            update(MonitorFramePhase.WAITING)
            if (!closed) handler.postDelayed(timeout, 1600L)
        }

        fun unavailable() = update(MonitorFramePhase.MISSING)
        fun verified() = update(MonitorFramePhase.VERIFIED)

        private fun update(next: MonitorFramePhase) {
            if (closed) return
            if (next == MonitorFramePhase.VERIFIED && phase == next) return
            handler.removeCallbacks(timeout)
            if (initialized && phase == next) return
            initialized = true
            phase = next
            changed(next)
        }

        fun close() {
            closed = true
            handler.removeCallbacks(timeout)
        }
    }

    private fun attachDragBehavior(
        handle: View,
        root: FrameLayout,
        wm: WindowManager,
        params: WindowManager.LayoutParams,
        viewWidthPx: Int,
        bounds: ScreenBounds,
        isDockedPill: Boolean = false
    ) {
        val touchSlop = ViewConfiguration.get(handle.context).scaledTouchSlop
        var startRawX = 0f
        var startRawY = 0f
        var startWinX = 0
        var startWinY = 0
        var dragging = false
        handle.setOnTouchListener { v, ev ->
            when (ev.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    snapAnimator?.cancel()
                    startRawX = ev.rawX
                    startRawY = ev.rawY
                    startWinX = params.x
                    startWinY = params.y
                    dragging = false
                    !isDockedPill
                }
                MotionEvent.ACTION_MOVE -> {
                    val dx = ev.rawX - startRawX
                    val dy = ev.rawY - startRawY
                    if (!dragging && hypot(dx.toDouble(), dy.toDouble()) > touchSlop) {
                        dragging = true
                        if (isDockedPill) v.isPressed = false
                    }
                    if (dragging) {
                        val minY = bounds.topInset + dp(v.context, 8)
                        val maxY = (bounds.height - bounds.bottomInset - root.height - dp(v.context, 8)).coerceAtLeast(minY)
                        params.x = (startWinX + dx.toInt()).coerceIn(-viewWidthPx / 3, bounds.width - viewWidthPx * 2 / 3)
                        params.y = (startWinY + dy.toInt()).coerceIn(minY, maxY)
                        runCatching { if (root.isAttachedToWindow) wm.updateViewLayout(root, params) }
                        return@setOnTouchListener true
                    }
                    !isDockedPill
                }
                MotionEvent.ACTION_CANCEL -> {
                    // Android can claim an interrupted edge gesture for Back.
                    // Roll back the uncommitted move without clicking or docking.
                    if (dragging && root === container && v.isAttachedToWindow) {
                        params.x = startWinX
                        params.y = startWinY
                        runCatching { if (root.isAttachedToWindow) wm.updateViewLayout(root, params) }
                    }
                    dragging = false
                    !isDockedPill // Let the pill's native View clear its pressed state.
                }
                MotionEvent.ACTION_UP -> {
                    if (dragging) {
                        dragging = false
                        val margin = dp(v.context, 8)
                        if (!isDockedPill && (params.x < -viewWidthPx / 5 || params.x > bounds.width - viewWidthPx * 4 / 5)) {
                            savedMonitorY = params.y
                            dock(toRight = params.x > bounds.width / 2)
                            return@setOnTouchListener true
                        }
                        val targetX = if (isDockedPill) {
                            if (params.x + viewWidthPx / 2 < bounds.width / 2) margin else (bounds.width - root.width.coerceAtLeast(viewWidthPx) - margin).coerceAtLeast(margin)
                        } else {
                            params.x.coerceIn(margin, (bounds.width - viewWidthPx - margin).coerceAtLeast(margin))
                        }
                        if (!isDockedPill) {
                            savedMonitorX = targetX
                            savedMonitorY = params.y
                        } else {
                            savedMonitorY = params.y
                        }
                        animateSnapX(root, wm, params, targetX)
                        return@setOnTouchListener true
                    }
                    // A docked pill's tap follows the regular click and accessibility path.
                    !isDockedPill
                }
                else -> false
            }
        }
    }

    private fun attachViewportInteraction(
        viewport: FrameLayout,
        root: FrameLayout,
        wm: WindowManager,
        params: WindowManager.LayoutParams,
        cardW: Int,
        bounds: ScreenBounds,
        previewDisplayId: Int
    ) {
        val touchSlop = ViewConfiguration.get(viewport.context).scaledTouchSlop
        var startRawX = 0f
        var startRawY = 0f
        var startLocalX = 0f
        var startLocalY = 0f
        var startWinX = 0
        var startWinY = 0
        var downTimeMs = 0L
        var moved = false
        var touchFrame: VirtualDisplayController.FrameTicket? = null
        fun pictureVisible() = root === container && root.isAttachedToWindow &&
            boundDisplayId == previewDisplayId && standbyOverlay?.visibility == View.GONE
        // A software keyboard or text scale change can resize the picture mid-gesture.
        // Never reinterpret the original touch using the new viewport dimensions.
        viewport.addOnLayoutChangeListener { _, l, t, r, b, oldL, oldT, oldR, oldB ->
            if (r - l != oldR - oldL || b - t != oldB - oldT) touchFrame = null
        }

        viewport.setOnTouchListener { v, ev ->
            val inInteractive = interactiveMode.get()
            when (ev.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    snapAnimator?.cancel()
                    startRawX = ev.rawX
                    startRawY = ev.rawY
                    startLocalX = ev.x
                    startLocalY = ev.y
                    startWinX = params.x
                    startWinY = params.y
                    downTimeMs = SystemClock.elapsedRealtime()
                    touchFrame = if (inInteractive && pictureVisible()) {
                        VirtualDisplayController.inputFrameTicket(previewDisplayId)
                    } else null
                    moved = false
                    true
                }
                MotionEvent.ACTION_MOVE -> {
                    val dx = ev.rawX - startRawX
                    val dy = ev.rawY - startRawY
                    if (!moved && hypot(dx.toDouble(), dy.toDouble()) > touchSlop) {
                        moved = true
                    }
                    if (!inInteractive && moved) {
                        val minY = bounds.topInset + dp(v.context, 8)
                        val maxY = (bounds.height - bounds.bottomInset - root.height - dp(v.context, 8)).coerceAtLeast(minY)
                        params.x = (startWinX + dx.toInt()).coerceIn(-cardW / 3, bounds.width - cardW * 2 / 3)
                        params.y = (startWinY + dy.toInt()).coerceIn(minY, maxY)
                        runCatching { if (root.isAttachedToWindow) wm.updateViewLayout(root, params) }
                    }
                    true
                }
                MotionEvent.ACTION_UP -> {
                    val frame = touchFrame.also { touchFrame = null }
                    if (inInteractive) {
                        if (frame == null || !pictureVisible() || !VirtualDisplayController.isInputFrameCurrent(frame)) {
                            if (boundDisplayId == previewDisplayId && root.isAttachedToWindow) {
                                updateStatus(actionLabel = "画面暂未就绪 · 未执行触控")
                            }
                            return@setOnTouchListener true
                        }
                        val vw = v.width.coerceAtLeast(1).toFloat()
                        val vh = v.height.coerceAtLeast(1).toFloat()
                        val vx1 = (startLocalX / vw).coerceIn(0f, 1f) * virtualW
                        val vy1 = (startLocalY / vh).coerceIn(0f, 1f) * virtualH
                        val vx2 = (ev.x / vw).coerceIn(0f, 1f) * virtualW
                        val vy2 = (ev.y / vh).coerceIn(0f, 1f) * virtualH
                        val elapsed = (SystemClock.elapsedRealtime() - downTimeMs).coerceIn(40L, 1200L)
                        val dist = hypot((ev.x - startLocalX).toDouble(), (ev.y - startLocalY).toDouble())
                        touchIoExecutor.execute {
                            if (!interactiveMode.get() || boundDisplayId != previewDisplayId) return@execute
                            if (dist > touchSlop * 1.5) {
                                VirtualDisplayController.injectSwipe(vx1, vy1, vx2, vy2, durationMs = elapsed.coerceIn(120L, 520L),
                                    expectedDisplayId = previewDisplayId, expectedFrame = frame)
                            } else {
                                VirtualDisplayController.injectTap(vx1, vy1, durationMs = if (elapsed >= 420L) elapsed else 40L, label = "手动触控",
                                    expectedDisplayId = previewDisplayId, expectedFrame = frame)
                            }
                        }
                    } else if (moved) {
                        val margin = dp(v.context, 8)
                        if (params.x < -cardW / 5 || params.x > bounds.width - cardW * 4 / 5) {
                            savedMonitorY = params.y
                            dock(toRight = params.x > bounds.width / 2)
                        } else {
                            val targetX = params.x.coerceIn(margin, (bounds.width - cardW - margin).coerceAtLeast(margin))
                            savedMonitorX = targetX
                            savedMonitorY = params.y
                            animateSnapX(root, wm, params, targetX)
                        }
                    }
                    true
                }
                MotionEvent.ACTION_CANCEL -> {
                    touchFrame = null
                    true
                }
                else -> false
            }
        }
    }

    private fun animateSnapX(root: FrameLayout, wm: WindowManager, params: WindowManager.LayoutParams, targetX: Int) {
        val fromX = params.x
        if (abs(targetX - fromX) < 3) {
            params.x = targetX
            runCatching { if (root.isAttachedToWindow) wm.updateViewLayout(root, params) }
            return
        }
        snapAnimator?.cancel()
        snapAnimator = ValueAnimator.ofInt(fromX, targetX).apply {
            duration = 210L
            interpolator = DecelerateInterpolator(2f)
            addUpdateListener { anim ->
                params.x = anim.animatedValue as Int
                runCatching { if (root.isAttachedToWindow) wm.updateViewLayout(root, params) }
            }
            start()
        }
    }

    /** Both the monitor and the edge pill keep an up-to-date, readable safety state. */
    private fun observeMonitorState(onDispose: () -> Unit = {}) {
        var active = true
        fun refresh() = mainHandler.post { if (active) refreshLabelsAndState() }
        val pauseListener: (Boolean) -> Unit = { refresh() }
        val stopListener: (List<String>) -> Unit = { refresh() }
        SafetyGate.addPauseListener(pauseListener)
        SafetyGate.addEmergencyStopListener(stopListener)
        disposeMonitorChrome = {
            active = false
            SafetyGate.removePauseListener(pauseListener)
            SafetyGate.removeEmergencyStopListener(stopListener)
            onDispose()
        }
    }

    private fun refreshLabelsAndState() {
        val (_, accentHi) = resolveAccentColors()
        val stopped = SafetyGate.isEmergencyStopped()
        val paused = SafetyGate.isPaused()
        val interactive = interactiveMode.get()
        refreshMonitorChrome?.invoke()
        (statusDotView?.background as? GradientDrawable)?.setColor(
            when {
                stopped -> Color.parseColor("#DF4541")
                paused -> Color.parseColor("#F5A623")
                interactive -> Color.parseColor("#34C759")
                else -> accentHi
            }
        )
        bezelDrawable?.setVisualState(
            when {
                stopped -> LiquidGlassBezelDrawable.VisualState.STOPPED
                paused -> LiquidGlassBezelDrawable.VisualState.PAUSED
                interactive -> LiquidGlassBezelDrawable.VisualState.INTERACTIVE
                else -> LiquidGlassBezelDrawable.VisualState.ACTIVE
            }
        )
    }

    /** Multi-layer Apple Liquid Glass chassis drawable with Fresnel rim highlight & dynamic status border. */
    private class LiquidGlassBezelDrawable(
        private val dark: Boolean,
        private val accentPrimary: Int,
        private val accentHi: Int,
        private val cornerRadiusPx: Float,
        initialState: VisualState,
        private val quiet: Boolean = false,
    ) : Drawable() {
        enum class VisualState { ACTIVE, PAUSED, INTERACTIVE, COMPLETED, STOPPED }

        private var state: VisualState = initialState
        private val fillPaint = Paint(Paint.ANTI_ALIAS_FLAG)
        private val sheenPaint = Paint(Paint.ANTI_ALIAS_FLAG)
        private val rimPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            strokeWidth = 2.2f
        }
        private val innerBevelPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            strokeWidth = 1.2f
        }
        private val rect = RectF()
        private val innerRect = RectF()

        fun setVisualState(next: VisualState) {
            if (state != next) {
                state = next
                invalidateSelf()
            }
        }

        override fun draw(canvas: Canvas) {
            val b = bounds
            if (b.isEmpty) return
            rect.set(b.left + 1.5f, b.top + 1.5f, b.right - 1.5f, b.bottom - 1.5f)
            innerRect.set(rect.left + 1.8f, rect.top + 1.8f, rect.right - 1.8f, rect.bottom - 1.8f)

            val tintColor = when (state) {
                VisualState.ACTIVE -> accentHi
                VisualState.PAUSED -> Color.parseColor("#F5A623")
                VisualState.STOPPED -> Color.parseColor("#DF4541")
                VisualState.INTERACTIVE -> Color.parseColor("#34C759")
                VisualState.COMPLETED -> Color.parseColor("#30D158")
            }

            // 1. Ceramic frosted glass base gradient
            val baseTop = Color.parseColor(if (quiet) {
                if (dark) "#F01D2733" else "#FBFAFCFE"
            } else if (dark) "#EA121A24" else "#EEF5FAFF")
            val baseBot = Color.parseColor(if (quiet) {
                if (dark) "#F217202B" else "#F2E9F0F7"
            } else if (dark) "#F00C131C" else "#F0E6EFF8")
            fillPaint.shader = LinearGradient(0f, rect.top, 0f, rect.bottom, baseTop, baseBot, Shader.TileMode.CLAMP)
            canvas.drawRoundRect(rect, cornerRadiusPx, cornerRadiusPx, fillPaint)

            // 2. Top-left specular glass sheen
            val sheenTop = ColorUtils.setAlphaComponent(Color.WHITE, if (quiet) { if (dark) 16 else 63 } else if (dark) 30 else 120)
            val sheenMid = ColorUtils.setAlphaComponent(tintColor, if (quiet) 7 else if (dark) 18 else 14)
            sheenPaint.shader = LinearGradient(
                rect.left, rect.top, rect.right * 0.7f, rect.bottom * 0.55f,
                intArrayOf(sheenTop, sheenMid, Color.TRANSPARENT),
                floatArrayOf(0f, 0.38f, 1f),
                Shader.TileMode.CLAMP
            )
            canvas.drawRoundRect(rect, cornerRadiusPx, cornerRadiusPx, sheenPaint)

            // 3. Outer Fresnel rim highlight tinted by live status
            rimPaint.shader = LinearGradient(
                rect.left, rect.top, rect.right, rect.bottom,
                intArrayOf(
                    ColorUtils.setAlphaComponent(Color.WHITE, if (quiet) { if (dark) 92 else 201 } else if (dark) 120 else 210),
                    ColorUtils.setAlphaComponent(tintColor, if (quiet) 49 else if (dark) 155 else 135),
                    ColorUtils.setAlphaComponent(accentPrimary, if (quiet) 42 else if (dark) 95 else 72)
                ),
                floatArrayOf(0f, 0.45f, 1f),
                Shader.TileMode.CLAMP
            )
            canvas.drawRoundRect(rect, cornerRadiusPx, cornerRadiusPx, rimPaint)

            // 4. Crisp inner glass bevel
            if (!quiet) {
                innerBevelPaint.color = ColorUtils.setAlphaComponent(Color.WHITE, if (dark) 22 else 88)
                canvas.drawRoundRect(innerRect, (cornerRadiusPx - 2f).coerceAtLeast(4f), (cornerRadiusPx - 2f).coerceAtLeast(4f), innerBevelPaint)
            }
        }

        override fun setAlpha(alpha: Int) {
            fillPaint.alpha = alpha
            invalidateSelf()
        }

        override fun setColorFilter(colorFilter: ColorFilter?) {
            fillPaint.colorFilter = colorFilter
            invalidateSelf()
        }

        @Suppress("DEPRECATION")
        override fun getOpacity(): Int = PixelFormat.TRANSLUCENT
    }

    /** Lightweight 60/120Hz hardware canvas rendering AI tap ripples, swipe comets, and typing hints inside the PiP viewport. */
    private class VirtualGestureFxView(
        context: Context,
        private val accentPrimary: Int,
        private val accentHi: Int
    ) : View(context) {
        private data class TapFx(val nx: Float, val ny: Float, val startMs: Long, val durationMs: Long, val isLong: Boolean)
        private data class SwipeFx(val nx1: Float, val ny1: Float, val nx2: Float, val ny2: Float, val startMs: Long, val durationMs: Long)
        private data class TypeFx(val text: String, val startMs: Long)

        private val taps = CopyOnWriteArrayList<TapFx>()
        private val swipes = CopyOnWriteArrayList<SwipeFx>()
        @Volatile
        private var typeFx: TypeFx? = null
        private var loopRunning = false

        private val ringPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE }
        private val dotPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.FILL }
        private val linePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            strokeCap = Paint.Cap.ROUND
        }
        private val pillPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.FILL }
        private val textPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.WHITE
            textSize = TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_SP, 9.5f, resources.displayMetrics)
            typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
            textAlign = Paint.Align.CENTER
        }
        private val pillRect = RectF()

        private val frameCallback = object : Choreographer.FrameCallback {
            override fun doFrame(frameTimeNanos: Long) {
                if (!loopRunning) return
                invalidate()
                if (hasActive()) {
                    Choreographer.getInstance().postFrameCallback(this)
                } else {
                    loopRunning = false
                }
            }
        }

        fun emitTap(nx: Float, ny: Float, label: String?, isLong: Boolean, durationMs: Long) {
            taps.add(TapFx(nx, ny, SystemClock.uptimeMillis(), (durationMs + 420L).coerceIn(420L, 1200L), isLong))
            while (taps.size > 6) taps.removeAt(0)
            ensureLoop()
        }

        fun emitSwipe(nx1: Float, ny1: Float, nx2: Float, ny2: Float, durationMs: Long) {
            swipes.add(SwipeFx(nx1, ny1, nx2, ny2, SystemClock.uptimeMillis(), (durationMs + 420L).coerceIn(480L, 1200L)))
            while (swipes.size > 4) swipes.removeAt(0)
            ensureLoop()
        }

        fun emitTypeBadge(preview: String) {
            typeFx = TypeFx("输入「$preview」", SystemClock.uptimeMillis())
            ensureLoop()
        }

        fun stopImmediately() {
            loopRunning = false
            taps.clear()
            swipes.clear()
            typeFx = null
            runCatching { Choreographer.getInstance().removeFrameCallback(frameCallback) }
        }

        private fun hasActive(): Boolean {
            val now = SystemClock.uptimeMillis()
            taps.removeAll { now - it.startMs > it.durationMs }
            swipes.removeAll { now - it.startMs > it.durationMs }
            val tf = typeFx
            if (tf != null && now - tf.startMs > 1250L) typeFx = null
            return taps.isNotEmpty() || swipes.isNotEmpty() || typeFx != null
        }

        private fun ensureLoop() {
            if (!loopRunning) {
                loopRunning = true
                Choreographer.getInstance().postFrameCallback(frameCallback)
            }
            invalidate()
        }

        override fun onDraw(canvas: Canvas) {
            val w = width.toFloat()
            val h = height.toFloat()
            if (w <= 1f || h <= 1f) return
            val now = SystemClock.uptimeMillis()
            val d = resources.displayMetrics.density

            for (t in taps) {
                val p = ((now - t.startMs).toFloat() / t.durationMs.toFloat()).coerceIn(0f, 1f)
                val cx = t.nx * w
                val cy = t.ny * h
                val alpha = ((1f - p) * 235).toInt().coerceIn(0, 255)
                val r = (5f + p * (if (t.isLong) 24f else 18f)) * d
                ringPaint.strokeWidth = (2.4f - p * 1.2f).coerceAtLeast(1f) * d
                ringPaint.color = ColorUtils.setAlphaComponent(if (t.isLong) Color.parseColor("#FFB84D") else accentHi, alpha)
                canvas.drawCircle(cx, cy, r, ringPaint)

                val coreAlpha = ((1f - p * 1.3f).coerceAtLeast(0f) * 240).toInt()
                if (coreAlpha > 0) {
                    dotPaint.color = ColorUtils.setAlphaComponent(Color.WHITE, coreAlpha)
                    canvas.drawCircle(cx, cy, 3.6f * d, dotPaint)
                }
            }

            for (s in swipes) {
                val p = ((now - s.startMs).toFloat() / s.durationMs.toFloat()).coerceIn(0f, 1f)
                val x1 = s.nx1 * w
                val y1 = s.ny1 * h
                val x2 = s.nx2 * w
                val y2 = s.ny2 * h
                val headFrac = (p * 1.6f).coerceIn(0f, 1f)
                val tailFrac = ((p - 0.18f) * 1.3f).coerceIn(0f, headFrac)
                val sx = x1 + (x2 - x1) * tailFrac
                val sy = y1 + (y2 - y1) * tailFrac
                val ex = x1 + (x2 - x1) * headFrac
                val ey = y1 + (y2 - y1) * headFrac
                val alpha = ((1f - p) * 230).toInt().coerceIn(0, 255)
                linePaint.strokeWidth = 3.2f * d
                linePaint.shader = LinearGradient(
                    sx, sy, ex, ey,
                    ColorUtils.setAlphaComponent(accentPrimary, 0),
                    ColorUtils.setAlphaComponent(accentHi, alpha),
                    Shader.TileMode.CLAMP
                )
                canvas.drawLine(sx, sy, ex, ey, linePaint)
                dotPaint.color = ColorUtils.setAlphaComponent(Color.WHITE, alpha)
                canvas.drawCircle(ex, ey, 3.5f * d, dotPaint)
            }

            val tf = typeFx
            if (tf != null) {
                val age = now - tf.startMs
                if (age <= 1250L) {
                    val alpha = if (age > 950L) ((1250L - age) / 300f * 230f).toInt().coerceIn(0, 230) else 230
                    val tw = textPaint.measureText(tf.text)
                    val padH = 8f * d
                    val pillH = 20f * d
                    val cx = w / 2f
                    val cy = h - 18f * d
                    pillRect.set(cx - tw / 2f - padH, cy - pillH / 2f, cx + tw / 2f + padH, cy + pillH / 2f)
                    pillPaint.color = ColorUtils.setAlphaComponent(Color.parseColor("#111923"), alpha)
                    canvas.drawRoundRect(pillRect, pillH / 2f, pillH / 2f, pillPaint)
                    textPaint.alpha = alpha
                    canvas.drawText(tf.text, cx, cy + 3.2f * d, textPaint)
                }
            }
        }
    }

    companion object {
        @Volatile
        private var instance: VirtualDisplayMonitorOverlay? = null

        fun getInstance(context: Context): VirtualDisplayMonitorOverlay {
            return instance ?: synchronized(this) {
                instance ?: VirtualDisplayMonitorOverlay(context.applicationContext).also { instance = it }
            }
        }

        fun peekInstance(): VirtualDisplayMonitorOverlay? = instance

        private fun dp(ctx: Context, value: Int): Int =
            (value * ctx.resources.displayMetrics.density + 0.5f).toInt()
    }
}
