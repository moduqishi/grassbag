package dev.grassbag.grassbag

import android.animation.Animator
import android.animation.AnimatorListenerAdapter
import android.animation.ValueAnimator
import android.content.Context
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
 * Apple iOS 26/27 Liquid Glass Floating PiP Monitor Window for GrassBag's Isolated Virtual Display.
 *
 * Features:
 * - Live hardware-accelerated `TextureView` preview of the background virtual display (`displayId > 0`)
 * - Integrated real-time AI gesture telemetry overlay (tap ripples, long-press rings, swipe trails, typing pill)
 * - 3 smoothly switchable viewport sizes (Compact 148dp / Standard 188dp / Large 256dp)
 * - Magnetic edge-docked Liquid Glass pill mode (retains the underlying virtual display)
 * - Interactive Takeover toggle (`接管`): directly tap/swipe inside the floating monitor to control the virtual app
 * - 1-tap `主屏` (move app to Display 0), `暂停/继续`, and `急停` controls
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
    private var appTitleView: TextView? = null
    private var stepBadgeView: TextView? = null
    private var actionSubtitleView: TextView? = null
    private var pauseBtnView: TextView? = null
    private var interactiveBtnView: TextView? = null
    private var statusDotView: View? = null
    private var dockLabelView: TextView? = null
    private var snapAnimator: ValueAnimator? = null
    private var bezelDrawable: LiquidGlassBezelDrawable? = null

    private var mode: DisplayMode = DisplayMode.MONITOR
    private var sizeTier: SizeTier = SizeTier.STANDARD
    private var interactiveMode = AtomicBoolean(false)
    private var boundDisplayId = Display.INVALID_DISPLAY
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

    fun show(
        width: Int = 720,
        height: Int = 1560,
        appLabel: String? = null,
        actionLabel: String? = null,
        expandFromDock: Boolean = false,
        displayId: Int = VirtualDisplayController.activeDisplayId()
    ) {
        mainHandler.post {
            if (displayId <= Display.DEFAULT_DISPLAY ||
                displayId != VirtualDisplayController.activeDisplayId()
            ) return@post
            val differentDisplay = displayId != boundDisplayId
            boundDisplayId = displayId
            if (width > 0 && height > 0) {
                virtualW = width
                virtualH = height
            }
            if (!appLabel.isNullOrBlank() || differentDisplay) currentAppLabel = appLabel ?: "虚拟屏"
            if (!actionLabel.isNullOrBlank() || differentDisplay) currentActionLabel = actionLabel ?: "等待虚拟屏画面"
            if (expandFromDock || differentDisplay) mode = DisplayMode.MONITOR
            if (differentDisplay) interactiveMode.set(false)
            if (container != null) {
                if (expandFromDock || differentDisplay) rebuildCurrentWindow(animate = true)
                else refreshLabelsAndState()
                return@post
            }
            attachWindow(animate = true)
        }
    }

    fun dock(toRight: Boolean = true) {
        mainHandler.post {
            if (container == null) return@post
            mode = if (toRight) DisplayMode.DOCKED_RIGHT else DisplayMode.DOCKED_LEFT
            interactiveMode.set(false)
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
            snapAnimator?.cancel()
            snapAnimator = null
            detachPreviewSurfaceLocked()
            val view = container
            val wm = attachedWm
            container = null
            attachedWm = null
            layoutParams = null
            clearViewRefs()
            if (view != null && wm != null) {
                view.animate().cancel()
                if (immediate) {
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
        appTitleView = null
        stepBadgeView = null
        actionSubtitleView = null
        pauseBtnView = null
        interactiveBtnView = null
        statusDotView = null
        dockLabelView = null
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

        val bezel = LiquidGlassBezelDrawable(
            dark = dark,
            accentPrimary = accentPrimary,
            accentHi = accentHi,
            cornerRadiusPx = dp(ctx, 24).toFloat(),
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
            setPadding(pad, pad, pad, pad)
            elevation = dp(ctx, 14).toFloat()
            clipToOutline = true
            outlineProvider = object : ViewOutlineProvider() {
                override fun getOutline(view: View, outline: Outline) {
                    outline.setRoundRect(0, 0, view.width, view.height, dp(ctx, 24).toFloat())
                }
            }
        }

        // ---- 1. Top Liquid Glass Header (drag handle + live orb + app label + quick controls) ----
        val header = LinearLayout(ctx).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(dp(ctx, 5), dp(ctx, 2), dp(ctx, 3), dp(ctx, 6))
        }

        val dot = View(ctx).apply {
            background = GradientDrawable().apply {
                shape = GradientDrawable.OVAL
                setColor(if (SafetyGate.isPaused()) Color.parseColor("#F5A623") else accentHi)
            }
        }
        statusDotView = dot
        header.addView(dot, LinearLayout.LayoutParams(dp(ctx, 7), dp(ctx, 7)).apply {
            marginEnd = dp(ctx, 5)
        })

        val titleTv = TextView(ctx).apply {
            text = currentAppLabel.ifBlank { "虚拟屏" }
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 11.5f)
            typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
            setTextColor(if (dark) Color.parseColor("#F4F8FC") else Color.parseColor("#111A24"))
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
        }
        appTitleView = titleTv
        header.addView(titleTv, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))

        val stepTv = TextView(ctx).apply {
            text = if (stepCount.get() > 0) "#${stepCount.get()}" else "LIVE"
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 9.5f)
            typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
            setTextColor(accentHi)
            background = GradientDrawable().apply {
                cornerRadius = dp(ctx, 9).toFloat()
                setColor(ColorUtils.setAlphaComponent(accentPrimary, if (dark) 54 else 32))
            }
            setPadding(dp(ctx, 5), dp(ctx, 1), dp(ctx, 5), dp(ctx, 1))
        }
        stepBadgeView = stepTv
        header.addView(stepTv, LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply {
            marginStart = dp(ctx, 4)
            marginEnd = dp(ctx, 4)
        })

        // Size cycle pill (小/中/大)
        header.addView(buildIconPill(ctx, sizeTier.badge, dark, accentPrimary) {
            val next = when (sizeTier) {
                SizeTier.COMPACT -> SizeTier.STANDARD
                SizeTier.STANDARD -> SizeTier.LARGE
                SizeTier.LARGE -> SizeTier.COMPACT
            }
            sizeTier = next
            rebuildCurrentWindow(animate = true)
        })

        // Dock / collapse pill
        header.addView(buildIconPill(ctx, "—", dark, accentPrimary) {
            val curX = layoutParams?.x ?: 0
            dock(toRight = curX + cardW / 2 >= bounds.width / 2)
        }.apply {
            (layoutParams as? LinearLayout.LayoutParams)?.marginStart = dp(ctx, 3)
        })

        // Close pill
        header.addView(buildIconPill(ctx, "✕", dark, Color.parseColor("#FF5E57")) {
            VirtualDisplayController.stop(hideMonitor = true)
        }.apply {
            (layoutParams as? LinearLayout.LayoutParams)?.marginStart = dp(ctx, 3)
        })

        attachDragBehavior(header, root, wm, params, cardW, bounds)
        shell.addView(header, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT))

        // ---- 2. Rounded Hardware-Accelerated Live Virtual Screen Viewport ----
        val viewportRadius = dp(ctx, 16).toFloat()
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
                if (ownedSurface === old) ownedSurface = null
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
                if (textureView !== tv || ownedSurface !== source || listenerSurface !== source || frameAvailable) return
                frameAvailable = true
                val standby = standbyOverlay ?: return
                standby.animate().alpha(0f).setDuration(220L)
                    .withEndAction { standby.visibility = View.GONE }
                    .start()
            }
        }
        textureView = tv
        viewportFrame.addView(tv, FrameLayout.LayoutParams(FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT))

        // Standby shimmer overlay before first frame arrives
        val standby = LinearLayout(ctx).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER
            setPadding(dp(ctx, 12), dp(ctx, 12), dp(ctx, 12), dp(ctx, 12))
            // Every new TextureView must stay covered until that very surface draws.
            visibility = View.VISIBLE
            addView(TextView(ctx).apply {
                text = "✦"
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 22f)
                setTextColor(accentHi)
                gravity = Gravity.CENTER
            })
            addView(TextView(ctx).apply {
                text = "等待虚拟屏画面\n不占用主屏幕"
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 10.5f)
                setTextColor(Color.parseColor("#BFD2E6"))
                gravity = Gravity.CENTER
                setLineSpacing(dp(ctx, 2).toFloat(), 1f)
            })
        }
        standbyOverlay = standby
        viewportFrame.addView(standby, FrameLayout.LayoutParams(FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT))

        // Live AI gesture telemetry overlay (tap ripples, swipe comet trails, typing pills)
        val fx = VirtualGestureFxView(ctx, accentPrimary, accentHi)
        fxOverlay = fx
        viewportFrame.addView(fx, FrameLayout.LayoutParams(FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT))

        // Viewport touch handling:
        // - In interactive takeover mode: map touches directly into VirtualDisplay tap/swipe!
        // - In normal monitor mode: drag anywhere on the preview to reposition smoothly!
        attachViewportInteraction(viewportFrame, root, wm, params, cardW, bounds, previewDisplayId)

        shell.addView(viewportFrame, LinearLayout.LayoutParams(innerW, viewportH))

        // ---- 3. Bottom Action Ticker & Liquid Glass Pill Controls ----
        val actionTv = TextView(ctx).apply {
            text = currentActionLabel
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 10.2f)
            setTextColor(if (dark) Color.parseColor("#B8CBE0") else Color.parseColor("#3B4D61"))
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            setPadding(dp(ctx, 4), dp(ctx, 5), dp(ctx, 4), dp(ctx, 5))
        }
        actionSubtitleView = actionTv
        shell.addView(actionTv, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT))

        val controls = LinearLayout(ctx).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }

        val pauseBtn = buildActionPill(
            ctx = ctx,
            label = if (SafetyGate.isPaused()) "继续" else "暂停",
            bg = ColorUtils.setAlphaComponent(accentPrimary, if (dark) 48 else 28),
            fg = if (dark) Color.parseColor("#EAF4FF") else accentPrimary
        ) {
            val next = !SafetyGate.isPaused()
            SafetyGate.setPaused(next)
            PhoneOverlayController.getInstance(appContext).syncPausedState(next)
            updateStatus(actionLabel = if (next) "已暂停虚拟屏操作" else "已恢复执行")
        }
        pauseBtnView = pauseBtn
        controls.addView(pauseBtn, LinearLayout.LayoutParams(0, dp(ctx, 25), 1f))

        val interactBtn = buildActionPill(
            ctx = ctx,
            label = if (interactiveMode.get()) "监看" else "接管",
            bg = if (interactiveMode.get()) Color.parseColor("#3834C759") else ColorUtils.setAlphaComponent(if (dark) Color.WHITE else Color.BLACK, if (dark) 26 else 14),
            fg = if (interactiveMode.get()) Color.parseColor("#34C759") else (if (dark) Color.parseColor("#E6EEF7") else Color.parseColor("#243344"))
        ) {
            val nowInteractive = !interactiveMode.get()
            interactiveMode.set(nowInteractive)
            updateStatus(
                actionLabel = if (nowInteractive) "已接管 · 可直接在浮窗内点击滑动" else "已切回监看模式"
            )
            refreshLabelsAndState()
        }
        interactiveBtnView = interactBtn
        controls.addView(interactBtn, LinearLayout.LayoutParams(0, dp(ctx, 25), 1f).apply {
            marginStart = dp(ctx, 4)
        })

        val mainBtn = buildActionPill(
            ctx = ctx,
            label = "主屏",
            bg = ColorUtils.setAlphaComponent(if (dark) Color.WHITE else Color.BLACK, if (dark) 22 else 12),
            fg = if (dark) Color.parseColor("#D8E6F5") else Color.parseColor("#28394C")
        ) {
            touchIoExecutor.execute {
                val moved = VirtualDisplayController.bringCurrentAppToMainDisplay(appContext)
                if (moved) {
                    updateStatus(actionLabel = "已切到主屏继续操作")
                }
            }
        }
        controls.addView(mainBtn, LinearLayout.LayoutParams(0, dp(ctx, 25), 0.92f).apply {
            marginStart = dp(ctx, 4)
        })

        val stopBtn = buildActionPill(
            ctx = ctx,
            label = "急停",
            bg = Color.parseColor("#38FF453A"),
            fg = Color.parseColor("#FF5C52")
        ) {
            SafetyGate.triggerEmergencyStop()
            PhoneOverlayController.getInstance(appContext).hideHud()
            updateStatus(actionLabel = "已触发急停保护")
        }
        controls.addView(stopBtn, LinearLayout.LayoutParams(0, dp(ctx, 25), 0.92f).apply {
            marginStart = dp(ctx, 4)
        })

        shell.addView(controls, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT))

        root.addView(shell, FrameLayout.LayoutParams(cardW, FrameLayout.LayoutParams.WRAP_CONTENT))

        // Restore or default right-aligned PiP placement below status bar
        val minY = bounds.topInset + dp(ctx, 12)
        val maxY = (bounds.height - bounds.bottomInset - viewportH - dp(ctx, 96)).coerceAtLeast(minY)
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
            isClickable = true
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
            val steps = stepCount.get()
            text = if (steps > 0) "虚拟屏 · ${steps}步" else "虚拟屏 · ${currentAppLabel.take(6)}"
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 11.5f)
            typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
            setTextColor(if (dark) Color.parseColor("#F2F7FC") else Color.parseColor("#131D29"))
            maxLines = 1
        }
        dockLabelView = label
        pill.addView(label)

        root.addView(pill, FrameLayout.LayoutParams(FrameLayout.LayoutParams.WRAP_CONTENT, FrameLayout.LayoutParams.WRAP_CONTENT))

        val pillW = dp(ctx, 112)
        val minY = bounds.topInset + dp(ctx, 24)
        val maxY = (bounds.height - bounds.bottomInset - dp(ctx, 84)).coerceAtLeast(minY)
        params.width = WindowManager.LayoutParams.WRAP_CONTENT
        params.height = WindowManager.LayoutParams.WRAP_CONTENT
        params.x = if (mode == DisplayMode.DOCKED_LEFT) dp(ctx, 6) else (bounds.width - pillW - dp(ctx, 6)).coerceAtLeast(dp(ctx, 6))
        params.y = if (savedMonitorY != Int.MIN_VALUE) savedMonitorY.coerceIn(minY, maxY) else (bounds.topInset + dp(ctx, 120)).coerceIn(minY, maxY)
        attachDragBehavior(pill, root, wm, params, pillW, bounds, isDockedPill = true)
    }

    private fun buildIconPill(
        ctx: Context,
        glyph: String,
        dark: Boolean,
        tint: Int,
        onClick: () -> Unit
    ): TextView = TextView(ctx).apply {
        text = glyph
        gravity = Gravity.CENTER
        setTextSize(TypedValue.COMPLEX_UNIT_SP, 10f)
        typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
        setTextColor(if (dark) Color.parseColor("#E6F0FA") else tint)
        background = GradientDrawable().apply {
            cornerRadius = dp(ctx, 10).toFloat()
            setColor(ColorUtils.setAlphaComponent(tint, if (dark) 44 else 24))
        }
        layoutParams = LinearLayout.LayoutParams(dp(ctx, 21), dp(ctx, 20))
        setOnClickListener {
            it.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
            onClick()
        }
    }

    private fun buildActionPill(
        ctx: Context,
        label: String,
        bg: Int,
        fg: Int,
        onClick: () -> Unit
    ): TextView = TextView(ctx).apply {
        text = label
        gravity = Gravity.CENTER
        setTextSize(TypedValue.COMPLEX_UNIT_SP, 10.5f)
        typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
        setTextColor(fg)
        background = GradientDrawable().apply {
            cornerRadius = dp(ctx, 12).toFloat()
            setColor(bg)
        }
        setOnClickListener {
            it.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
            onClick()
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
                        val maxY = (bounds.height - bounds.bottomInset - dp(v.context, 90)).coerceAtLeast(minY)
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
                    touchFrame = if (inInteractive) VirtualDisplayController.inputFrameTicket(previewDisplayId) else null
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
                        val maxY = (bounds.height - bounds.bottomInset - dp(v.context, 140)).coerceAtLeast(minY)
                        params.x = (startWinX + dx.toInt()).coerceIn(-cardW / 3, bounds.width - cardW * 2 / 3)
                        params.y = (startWinY + dy.toInt()).coerceIn(minY, maxY)
                        runCatching { if (root.isAttachedToWindow) wm.updateViewLayout(root, params) }
                    }
                    true
                }
                MotionEvent.ACTION_UP -> {
                    val frame = touchFrame.also { touchFrame = null }
                    if (inInteractive) {
                        if (frame == null || !VirtualDisplayController.isInputFrameCurrent(frame)) {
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

    private fun refreshLabelsAndState() {
        val dark = isDarkPalette()
        val (accentPrimary, accentHi) = resolveAccentColors()
        val paused = SafetyGate.isPaused()
        val interactive = interactiveMode.get()
        appTitleView?.text = currentAppLabel.ifBlank { "虚拟屏" }
        stepBadgeView?.text = if (stepCount.get() > 0) "#${stepCount.get()}" else "LIVE"
        actionSubtitleView?.text = currentActionLabel
        pauseBtnView?.text = if (paused) "继续" else "暂停"
        interactiveBtnView?.apply {
            text = if (interactive) "监看" else "接管"
            setTextColor(if (interactive) Color.parseColor("#34C759") else (if (dark) Color.parseColor("#E6EEF7") else Color.parseColor("#243344")))
            background = GradientDrawable().apply {
                cornerRadius = dp(context, 12).toFloat()
                setColor(
                    if (interactive) Color.parseColor("#3834C759")
                    else ColorUtils.setAlphaComponent(if (dark) Color.WHITE else Color.BLACK, if (dark) 26 else 14)
                )
            }
        }
        (statusDotView?.background as? GradientDrawable)?.setColor(
            when {
                paused -> Color.parseColor("#F5A623")
                interactive -> Color.parseColor("#34C759")
                else -> accentHi
            }
        )
        val steps = stepCount.get()
        dockLabelView?.text = if (steps > 0) "虚拟屏 · ${steps}步" else "虚拟屏 · ${currentAppLabel.take(6)}"
        bezelDrawable?.setVisualState(
            when {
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
        initialState: VisualState
    ) : Drawable() {
        enum class VisualState { ACTIVE, PAUSED, INTERACTIVE, COMPLETED }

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
                VisualState.INTERACTIVE -> Color.parseColor("#34C759")
                VisualState.COMPLETED -> Color.parseColor("#30D158")
            }

            // 1. Ceramic frosted glass base gradient
            val baseTop = if (dark) Color.parseColor("#EA121A24") else Color.parseColor("#EEF5FAFF")
            val baseBot = if (dark) Color.parseColor("#F00C131C") else Color.parseColor("#F0E6EFF8")
            fillPaint.shader = LinearGradient(0f, rect.top, 0f, rect.bottom, baseTop, baseBot, Shader.TileMode.CLAMP)
            canvas.drawRoundRect(rect, cornerRadiusPx, cornerRadiusPx, fillPaint)

            // 2. Top-left specular glass sheen
            val sheenTop = ColorUtils.setAlphaComponent(Color.WHITE, if (dark) 30 else 120)
            val sheenMid = ColorUtils.setAlphaComponent(tintColor, if (dark) 18 else 14)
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
                    ColorUtils.setAlphaComponent(Color.WHITE, if (dark) 120 else 210),
                    ColorUtils.setAlphaComponent(tintColor, if (dark) 155 else 135),
                    ColorUtils.setAlphaComponent(accentPrimary, if (dark) 95 else 72)
                ),
                floatArrayOf(0f, 0.45f, 1f),
                Shader.TileMode.CLAMP
            )
            canvas.drawRoundRect(rect, cornerRadiusPx, cornerRadiusPx, rimPaint)

            // 4. Crisp inner glass bevel
            innerBevelPaint.color = ColorUtils.setAlphaComponent(Color.WHITE, if (dark) 22 else 88)
            canvas.drawRoundRect(innerRect, (cornerRadiusPx - 2f).coerceAtLeast(4f), (cornerRadiusPx - 2f).coerceAtLeast(4f), innerBevelPaint)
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
