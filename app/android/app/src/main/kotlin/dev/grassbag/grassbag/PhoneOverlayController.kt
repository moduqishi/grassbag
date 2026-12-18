package dev.grassbag.grassbag

import android.animation.Animator
import android.animation.AnimatorListenerAdapter
import android.animation.ValueAnimator
import android.annotation.SuppressLint
import android.app.Dialog
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.view.ContextThemeWrapper
import android.view.Window
import android.graphics.BlurMaskFilter
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.DashPathEffect
import android.graphics.LinearGradient
import android.graphics.Matrix
import android.graphics.Paint
import android.graphics.Path
import android.graphics.PixelFormat
import android.graphics.Rect
import android.graphics.RectF
import android.graphics.RuntimeShader
import android.graphics.Shader
import android.graphics.SweepGradient
import android.graphics.Typeface
import android.graphics.drawable.Drawable
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.provider.Settings
import android.text.InputType
import android.text.TextUtils
import android.util.Log
import android.util.TypedValue
import android.view.Choreographer
import android.view.Display
import android.view.Gravity
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.RoundedCorner
import android.view.VelocityTracker
import android.view.View
import android.view.ViewConfiguration
import android.view.WindowInsets
import android.view.WindowManager
import android.view.accessibility.AccessibilityWindowInfo
import android.view.animation.DecelerateInterpolator
import android.view.animation.OvershootInterpolator
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputMethodManager
import android.widget.EditText
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import androidx.core.content.edit
import androidx.core.graphics.ColorUtils
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArraySet
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference
import kotlin.math.abs
import kotlin.math.hypot
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * GrassBag Liquid Glass Morphing Capsule & Phone-Control Overlay Engine.
 *
 * Unified 3-Form Morphing Control (`Orb ↔ Capsule ↔ Upward Control Card`):
 *  1. **Capsule (`48dp` height, `24dp` pill radius)**:
 *     - Anchored in the ergonomic lower-center thumb zone (~73% safe height, Left / Center / Right
 *       magnetic horizontal anchors) so one-handed control is effortless and target apps' top
 *       navigation/search bars are never obscured.
 *     - Stabilized dynamic width (`8dp` step grid, instant grow, `1.2s` + `24dp` shrink hysteresis)
 *       eliminates horizontal jitter across rapid agent steps.
 *     - Automatically glides `12dp` above soft keyboards (`TYPE_INPUT_METHOD`) and bottom
 *       Confirmation Cards.
 *     - Concentric controls: Left breathing App/State Medallion (tap to fold into Edge Orb),
 *       Center crisp single-line action label (tap to morph upward into Control Card), Right
 *       concentric `36dp` Pause/Resume disc + rightmost Brick-Rose Stop disc.
 *  2. **Upward Control Card (`Gravity.BOTTOM` anchored)**:
 *     - Expands smoothly upward from the Capsule so the bottom Capsule row, Pause disc, and Stop
 *       disc stay 100% stationary under the user's thumb.
 *     - Displays live App identity, recent step timeline, and quick action pills (`返回 GrassBag`,
 *       `自动返回`, `展开虚拟屏`, `收成浮球`).
 *  3. **Edge-Docked Liquid Glass Orb (`48dp` sphere)**:
 *     - Velocity-aware magnetic edge docking, `3.2s` idle dim & half-bezel tuck with Android 10+
 *       `systemGestureExclusionRects`, non-overlapping slot coordination with the Virtual Screen
 *       docked pill, and **1-second Press-and-Hold progressive Brick-Rose ring for Emergency Stop**.
 */
class PhoneOverlayController private constructor(private val appContext: Context) {

    enum class ConfirmDecision {
        ALLOW_ONCE,
        ALLOW_TURN,
        DENY,
        STOP,
        TIMEOUT,
        UNAVAILABLE
    }

    enum class HandoffDecision {
        CONTINUE,
        STOP,
        TIMEOUT,
        UNAVAILABLE
    }

    companion object {
        private const val TAG = "GrassBagOverlay"
        private const val PREFS_OVERLAY = "gb_phone_overlay_prefs_v3"
        private const val KEY_ANCHOR = "capsule_anchor"
        private const val KEY_Y_FRACTION = "capsule_top_y_fraction"
        private const val KEY_ORB_SIDE = "orb_side"
        private const val KEY_ORB_TOP_Y = "orb_top_y"

        // Sleek iOS 27 Dynamic-Island-inspired compact capsule docked at the top safe edge.
        private const val CAPSULE_HEIGHT_DP = 44f
        private const val CAPSULE_RADIUS_DP = 22f
        private const val CARD_RADIUS_DP = 24f
        private const val INPUT_DOCK_MIN_HEIGHT_DP = 50f
        private const val INPUT_DOCK_RADIUS_DP = 25f
        private const val HARDWARE_BLUR_RADIUS_DP = 34f
        private const val ORB_SIZE_DP = 40f
        private const val SCREEN_MARGIN_DP = 10f
        private const val TOP_DOCK_MARGIN_DP = 6f
        private const val ORB_MARGIN_DP = 8f
        private const val PROMPT_ARM_DELAY_MS = 360L
        private const val CARD_AUTO_COLLAPSE_MS = 14_000L

        data class TakeoverStateEvent(
            val phase: String,
            val paused: Boolean,
            val takeoverNeeded: Boolean,
            val reason: String?
        )

        private val takeoverStateListeners = CopyOnWriteArraySet<(TakeoverStateEvent) -> Unit>()

        fun addTakeoverStateListener(listener: (TakeoverStateEvent) -> Unit) {
            takeoverStateListeners.add(listener)
        }

        fun removeTakeoverStateListener(listener: (TakeoverStateEvent) -> Unit) {
            takeoverStateListeners.remove(listener)
        }
        private const val ORB_IDLE_TUCK_DELAY_MS = 3_200L
        private const val SUPPLEMENT_FEEDBACK_MS = 1_650L

        // Android 13+ (API 33+) Apple Intelligence Siri Full-Screen Marquee Edge Glow AGSL Shader.
        // Hugs device physical rounded corners via exact per-quadrant SDF, flows a luminous 5-color
        // Siri spectrum around the entire bezel with multi-harmonic organic wave crests, a bright
        // pearl-tinted bezel core filament, a velvety inward aurora plume, and twin gliding comets.
        // Center 90%+ of screen returns half4(0.0) immediately for zero obstruction & low GPU cost.
        private const val AGSL_SIRI_EDGE_MARQUEE = """
            uniform float2 uSize;
            uniform float4 uCornerRadii;
            uniform float uTime;
            uniform float uCoreWidth;
            uniform float uFeatherWidth;
            uniform float uOuterAlpha;
            uniform float uInnerAlpha;
            uniform float uGlintAlpha;
            uniform float uWaveAmp;
            uniform half3 uCol0;
            uniform half3 uCol1;
            uniform half3 uCol2;
            uniform half3 uCol3;
            uniform half3 uCol4;

            float pickRadius(float2 p, float4 radii) {
                if (p.x < 0.0) {
                    return p.y < 0.0 ? radii.x : radii.w;
                }
                return p.y < 0.0 ? radii.y : radii.z;
            }

            float sdRoundBox(float2 p, float2 b, float r) {
                float2 q = abs(p) - b + float2(r);
                return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
            }

            float3 sampleSiriSpectrum(float phase) {
                float t = fract(phase) * 5.0;
                float f = fract(t);
                float s = f * f * (3.0 - 2.0 * f);
                float3 c0 = float3(uCol0);
                float3 c1 = float3(uCol1);
                float3 c2 = float3(uCol2);
                float3 c3 = float3(uCol3);
                float3 c4 = float3(uCol4);
                if (t < 1.0) return mix(c0, c1, s);
                if (t < 2.0) return mix(c1, c2, s);
                if (t < 3.0) return mix(c2, c3, s);
                if (t < 4.0) return mix(c3, c4, s);
                return mix(c4, c0, s);
            }

            half4 main(float2 fragCoord) {
                float2 halfSize = uSize * 0.5;
                float2 p = fragCoord - halfSize;
                float r = min(pickRadius(p, uCornerRadii), min(halfSize.x, halfSize.y) * 0.45);
                float d = sdRoundBox(p, halfSize, r);
                if (d > 1.0) {
                    return half4(0.0);
                }
                float inset = max(0.0, -d);
                float maxReach = uFeatherWidth * (2.65 + uWaveAmp * 1.45);
                if (inset > maxReach) {
                    return half4(0.0);
                }

                float edgeClip = smoothstep(1.0, -0.6, d);
                float theta = atan(p.y, p.x);

                // Smooth flowing multi-wave Siri marquee phase around physical screen perimeter
                float swirl = 0.042 * sin(theta * 2.0 + uTime * 1.15)
                            + 0.024 * cos(theta * 4.0 - uTime * 1.85);
                float phase = (theta / 6.2831853) + 0.5 - uTime * 0.23 + swirl;
                float3 siriRgb = sampleSiriSpectrum(phase);
                // Secondary slightly offset chromatic harmonic for lush liquid silk depth
                float3 siriAccent = sampleSiriSpectrum(phase + 0.14);

                // Multi-harmonic organic Siri wave crests (dynamic breathing thickness along edges!)
                float wave = 0.50
                           + 0.26 * sin(theta * 3.0 - uTime * 2.40)
                           + 0.16 * sin(theta * 5.0 + uTime * 1.70 + 1.15)
                           + 0.08 * cos(theta * 2.0 - uTime * 1.05);
                float crest = clamp(wave, 0.0, 1.0);

                float localCore = uCoreWidth * (0.78 + uWaveAmp * 0.58 * crest);
                float localFeather = uFeatherWidth * (0.64 + uWaveAmp * 1.25 * crest);

                // Layer 1: Crisp luminous Siri bezel core filament (pearl-hot center)
                float coreNorm = inset / max(localCore, 1.0);
                float coreMask = exp(-pow(coreNorm, 1.8) * 1.55);
                float coreAlpha = coreMask * uOuterAlpha;

                // Layer 2: Lush soft inward Siri aurora plume (dissolves cleanly before app content)
                float plumeFalloff = exp(-inset / max(localFeather, 1.0))
                                   * (1.0 - smoothstep(localFeather * 1.45, localFeather * 2.55, inset));
                float plumeAlpha = plumeFalloff * uInnerAlpha * (0.78 + 0.34 * crest);

                // Layer 3: Twin opposite traveling white-tinted optical specular comets along bezel
                float c1Angle = fract((theta / 6.2831853) + 0.5 - uTime * 0.34);
                float c2Angle = fract((theta / 6.2831853) + 0.5 + uTime * 0.21 + 0.5);
                float comet1 = pow(max(0.0, cos(c1Angle * 6.2831853)), 18.0);
                float comet2 = pow(max(0.0, cos(c2Angle * 6.2831853)), 22.0) * 0.72;
                float cometBeam = (comet1 + comet2) * exp(-inset / max(localCore * 1.25, 1.5)) * uGlintAlpha;

                float3 plumeRgb = mix(siriRgb, siriAccent, clamp(inset / max(localFeather * 1.8, 1.0), 0.0, 0.65));
                float3 coreRgb = mix(siriRgb, float3(1.0, 0.99, 1.0), clamp(coreMask * 0.44 + cometBeam * 0.55, 0.0, 0.85));

                float combinedAlpha = clamp(plumeAlpha + coreAlpha * (1.0 - plumeAlpha * 0.35) + cometBeam * 0.55, 0.0, 0.98);
                float3 finalRgb = mix(plumeRgb, coreRgb, clamp(coreMask * 0.88 + cometBeam * 0.65, 0.0, 1.0));
                finalRgb = clamp(finalRgb + float3(cometBeam * 0.35), 0.0, 1.0);

                float outA = combinedAlpha * edgeClip;
                return half4(half3(finalRgb) * half(outA), half(outA));
            }
        """

        data class SupplementInstructionEvent(
            val text: String,
            val timestampMs: Long,
            val sessionId: String?
        )

        private val supplementInstructionListeners = CopyOnWriteArraySet<(SupplementInstructionEvent) -> Unit>()

        fun addSupplementInstructionListener(listener: (SupplementInstructionEvent) -> Unit) {
            supplementInstructionListeners.add(listener)
        }

        fun removeSupplementInstructionListener(listener: (SupplementInstructionEvent) -> Unit) {
            supplementInstructionListeners.remove(listener)
        }

        @Volatile
        private var instance: PhoneOverlayController? = null

        fun getInstance(context: Context): PhoneOverlayController =
            instance ?: synchronized(this) {
                instance ?: PhoneOverlayController(context.applicationContext).also { instance = it }
            }

        fun peekInstance(): PhoneOverlayController? = instance
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private val iconExecutor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "gb-hud-icon-loader").apply { isDaemon = true }
    }
    private val iconRequests = HudIconRequests()
    private val appIconCache = ConcurrentHashMap<String, Drawable>()

    @Volatile
    private var attachedA11yService: GrassBagAccessibilityService? = null

    @Volatile
    private var hudSessionActive: Boolean = false

    @Volatile
    private var hudAttached: Boolean = false

    @Volatile
    private var hiddenForScreenshot: Boolean = false

    @Volatile
    private var hiddenForGesture: Boolean = false

    @Volatile
    private var injectingGesture: Boolean = false

    @Volatile
    private var supplementFeedbackText: String? = null
    private var supplementFeedbackClearRunnable: Runnable? = null

    private val inputController = FloatingCapsuleInputController()
    private val takeoverState = PhoneControlTakeoverState()
    private var activeHandoffResolver: ((HandoffDecision) -> Unit)? = null

    @Volatile
    private var stepCounter: Int = 0

    @Volatile
    private var activeAppLabel: String = ""

    @Volatile
    private var activeAppPackage: String = ""

    @Volatile
    private var activeActionLabel: String = "准备操控手机…"

    @Volatile
    private var activeStatusTone: LiquidGlassOverlayKit.StatusTone = LiquidGlassOverlayKit.StatusTone.ACTIVE

    @Volatile
    private var hudForm: PhoneOverlayGeometry.HudForm = PhoneOverlayGeometry.HudForm.CAPSULE

    private val recentSteps = ArrayDeque<String>(6)
    private val stepTimeline = PhoneControlStepTimeline()

    // Persisted placement state (default top-safe-zone centered so content & bottom bars stay unobstructed)
    private var capsuleAnchor: PhoneOverlayGeometry.HorizontalAnchor = PhoneOverlayGeometry.HorizontalAnchor.CENTER
    private var capsuleTopYFraction: Float = PhoneOverlayGeometry.DEFAULT_TOP_ZONE_Y_FRACTION
    private var orbSide: PhoneOverlayGeometry.EdgeSide = PhoneOverlayGeometry.EdgeSide.RIGHT
    private var orbTopYPx: Int = -1
    private var orbTucked: Boolean = false

    // Live views & window handles (accessed on main thread)
    private var palette: LiquidGlassOverlayKit.GlassPalette = LiquidGlassOverlayKit.readPalette(appContext)
    private var hudWindowManager: WindowManager? = null
    private var hudDialog: Dialog? = null
    private var hudWindowBgDrawable: GradientDrawable? = null
    private var hudHardwareBlurActive: Boolean = false
    private var hudLayoutParams: WindowManager.LayoutParams? = null
    private var hudRootSurface: LiquidGlassOverlayKit.LiquidGlassSurfaceView? = null
    private var hudContentColumn: LinearLayout? = null
    private var cardExpandedSection: LinearLayout? = null
    private var cardHeaderMedallion: LiquidGlassOverlayKit.StateMedallionView? = null
    private var cardAppTitleText: TextView? = null
    private var cardStepSubtitleText: TextView? = null
    private var cardCollapseBtn: LiquidGlassOverlayKit.ConcentricDiscButton? = null
    private var cardTakeoverBanner: LinearLayout? = null
    private var cardTakeoverTitleText: TextView? = null
    private var cardTakeoverReasonText: TextView? = null
    private var cardTakeoverHintText: TextView? = null
    private var cardStatusBadgeText: TextView? = null
    private var cardAppIconView: ImageView? = null
    private var cardTimelineContainer: LinearLayout? = null
    private var cardSupplementTriggerRow: LinearLayout? = null
    private var cardSupplementHintText: TextView? = null
    private var cardSupplementIconView: LiquidGlassOverlayKit.SfGlyphView? = null
    private var cardOperatingActionsRow: LinearLayout? = null
    private var cardTakeoverActionsCol: LinearLayout? = null
    private var cardHandBackPrimaryBtn: LinearLayout? = null
    private var cardPauseBtn: TextView? = null
    private var cardAutoReturnBtn: TextView? = null
    private var cardVirtualScreenBtn: TextView? = null

    private var capsuleRow: LinearLayout? = null
    private var capsuleMedallion: LiquidGlassOverlayKit.StateMedallionView? = null
    private var capsuleCenterBox: LinearLayout? = null
    private var capsuleActionText: TextView? = null
    private var capsuleChevronView: ChevronIndicatorView? = null
    private var capsulePauseBtn: LiquidGlassOverlayKit.ConcentricDiscButton? = null
    private var capsuleHandBackPill: LinearLayout? = null
    private var capsuleKeyboardBtn: LiquidGlassOverlayKit.ConcentricDiscButton? = null
    private var capsuleStopBtn: LiquidGlassOverlayKit.ConcentricDiscButton? = null

    // Compact single-line Liquid Glass keyboard supplement input dock (sits flush above IME)
    private var inputDockRow: LinearLayout? = null
    private var inputDockDot: View? = null
    private var inputEditText: EditText? = null
    private var inputSendBtn: LiquidGlassOverlayKit.ConcentricDiscButton? = null
    private var inputCloseBtn: LiquidGlassOverlayKit.ConcentricDiscButton? = null

    private var orbMedallion: LiquidGlassOverlayKit.StateMedallionView? = null
    private var widthStabilizer: PhoneOverlayGeometry.CapsuleWidthStabilizer? = null
    private var hudPositionAnimator: ValueAnimator? = null

    // Prompt overlays (Confirm & Handoff)
    @Volatile
    private var confirmPromptActive: Boolean = false
    private var confirmWindowManager: WindowManager? = null
    private var confirmRootView: View? = null
    private var confirmLayoutParams: WindowManager.LayoutParams? = null
    @Volatile
    private var confirmTopYOnScreen: Int? = null

    @Volatile
    private var handoffPromptActive: Boolean = false
    private var handoffWindowManager: WindowManager? = null
    private var handoffRootView: View? = null
    private var handoffLayoutParams: WindowManager.LayoutParams? = null

    // Full-screen passive visual FX layer (Edge Aurora + Tap/Swipe/Type ripples)
    private var fxWindowManager: WindowManager? = null
    private var fxCanvasView: GestureAuroraFxView? = null

    // Hit-test screen rects updated atomically for `permitsMainGesture` anti-self-tap protection
    private val hudScreenBoundsRef = AtomicReference<Rect?>(null)
    private val confirmScreenBoundsRef = AtomicReference<Rect?>(null)
    private val handoffScreenBoundsRef = AtomicReference<Rect?>(null)

    private var completionHideRunnable: Runnable? = null
    private var cardAutoCollapseRunnable: Runnable? = null
    private var orbTuckRunnable: Runnable? = null
    private var imeWatchRunnable: Runnable? = null
    private var lastKnownImeTopY: Int? = null

    // Smooth 30fps medallion breathing clock while HUD is visible
    private var pulseChoreographerActive = false
    private val pulseFrameCallback: Choreographer.FrameCallback = object : Choreographer.FrameCallback {
        private var lastTickNs = 0L
        override fun doFrame(frameTimeNanos: Long) {
            if (!pulseLoopGate.beginFrame(hudAttached && !hiddenForScreenshot)) {
                pulseChoreographerActive = false
                return
            }
            if (frameTimeNanos - lastTickNs >= 32_000_000L) {
                lastTickNs = frameTimeNanos
                val phase = ((SystemClock.uptimeMillis() % 2800L).toFloat() / 2800f)
                capsuleMedallion?.pulsePhase = phase
                cardHeaderMedallion?.pulsePhase = phase
                orbMedallion?.pulsePhase = phase
            }
            pulseChoreographerActive = pulseLoopGate.finishFrame(hudAttached && !hiddenForScreenshot)
        }
    }
    private val pulseLoopGate = OverlayPulseLoopGate(
        postFrame = { Choreographer.getInstance().postFrameCallback(pulseFrameCallback) },
        removeFrame = { runCatching { Choreographer.getInstance().removeFrameCallback(pulseFrameCallback) } }
    )

    private val holdToStop = PhoneOverlayGeometry.HoldToStopTracker(holdDurationMs = 950L)
    private var holdStopPollRunnable: Runnable? = null

    init {
        loadSavedPlacement()
    }

    private fun loadSavedPlacement() {
        runCatching {
            val sp = appContext.getSharedPreferences(PREFS_OVERLAY, Context.MODE_PRIVATE)
            capsuleAnchor = PhoneOverlayGeometry.HorizontalAnchor.fromKey(sp.getString(KEY_ANCHOR, "CENTER"))
            capsuleTopYFraction = sp.getFloat(KEY_Y_FRACTION, PhoneOverlayGeometry.DEFAULT_TOP_ZONE_Y_FRACTION)
                .coerceIn(0f, 1f)
            orbSide = PhoneOverlayGeometry.EdgeSide.fromKey(sp.getString(KEY_ORB_SIDE, "RIGHT"))
            orbTopYPx = sp.getInt(KEY_ORB_TOP_Y, -1)
        }
    }

    private fun savePlacement() {
        runCatching {
            appContext.getSharedPreferences(PREFS_OVERLAY, Context.MODE_PRIVATE).edit {
                putString(KEY_ANCHOR, capsuleAnchor.name)
                putFloat(KEY_Y_FRACTION, capsuleTopYFraction)
                putString(KEY_ORB_SIDE, orbSide.name)
                putInt(KEY_ORB_TOP_Y, orbTopYPx)
            }
        }
    }

    private fun dp(v: Float): Int = LiquidGlassOverlayKit.dp(appContext, v)
    private fun dpF(v: Float): Float = LiquidGlassOverlayKit.dpF(appContext, v)

    // -------------------------------------------------------------------------
    // Window Context & Display Metrics Resolution
    // -------------------------------------------------------------------------

    private data class OverlayHost(val context: Context, val wm: WindowManager, val windowType: Int)

    private fun resolveOverlayHost(): OverlayHost? {
        val svc = attachedA11yService ?: GrassBagAccessibilityService.current()
        if (svc != null) {
            val wm = svc.getSystemService(Context.WINDOW_SERVICE) as? WindowManager
            if (wm != null) {
                return OverlayHost(svc, wm, WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY)
            }
        }
        if (Settings.canDrawOverlays(appContext)) {
            val wm = appContext.getSystemService(Context.WINDOW_SERVICE) as? WindowManager
            if (wm != null) {
                return OverlayHost(appContext, wm, WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY)
            }
        }
        return null
    }

    private data class ScreenMetrics(
        val width: Int,
        val height: Int,
        val safeTop: Int,
        val safeBottom: Int
    )

    private fun readScreenMetrics(wm: WindowManager? = hudWindowManager): ScreenMetrics {
        val manager = wm ?: (appContext.getSystemService(Context.WINDOW_SERVICE) as? WindowManager)
        if (manager != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val metrics = runCatching { manager.currentWindowMetrics }.getOrNull()
            if (metrics != null) {
                val b = metrics.bounds
                val insets = metrics.windowInsets.getInsetsIgnoringVisibility(
                    WindowInsets.Type.statusBars() or WindowInsets.Type.navigationBars() or WindowInsets.Type.displayCutout()
                )
                return ScreenMetrics(
                    width = b.width().coerceAtLeast(320),
                    height = b.height().coerceAtLeast(480),
                    safeTop = insets.top.coerceAtLeast(dp(24f)),
                    safeBottom = insets.bottom.coerceAtLeast(dp(16f))
                )
            }
        }
        val dm = appContext.resources.displayMetrics
        return ScreenMetrics(
            width = dm.widthPixels.coerceAtLeast(320),
            height = dm.heightPixels.coerceAtLeast(480),
            safeTop = dp(28f),
            safeBottom = dp(20f)
        )
    }

    private fun detectActiveImeTopY(screenHeight: Int): Int? {
        val svc = attachedA11yService ?: GrassBagAccessibilityService.current() ?: return null
        return runCatching {
            val windows = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                svc.windowsOnAllDisplays?.get(Display.DEFAULT_DISPLAY) ?: svc.windows
            } else {
                svc.windows
            }
            val rect = Rect()
            var minTop: Int? = null
            for (win in windows.orEmpty()) {
                if (win.type != AccessibilityWindowInfo.TYPE_INPUT_METHOD) continue
                win.getBoundsInScreen(rect)
                if (rect.height() > dp(64f) && rect.top in 1 until screenHeight) {
                    minTop = if (minTop == null) rect.top else min(minTop!!, rect.top)
                }
            }
            minTop
        }.getOrNull()
    }

    // -------------------------------------------------------------------------
    // Public Lifecycle & Service Attachment API
    // -------------------------------------------------------------------------

    fun attachService(svc: GrassBagAccessibilityService) {
        attachedA11yService = svc
    }

    fun detachService(svc: GrassBagAccessibilityService) {
        if (attachedA11yService === svc) {
            attachedA11yService = null
        }
        dismissAll()
    }

    fun onConfigurationChanged() {
        mainHandler.post {
            palette = LiquidGlassOverlayKit.readPalette(appContext)
            widthStabilizer = null
            if (hudAttached) {
                applyPaletteToHud()
                relayoutHudWindow(animate = false)
            }
            fxCanvasView?.updatePalette(palette)
        }
    }

    fun refreshVisualPreferences() {
        mainHandler.post {
            palette = LiquidGlassOverlayKit.readPalette(appContext)
            if (hudAttached) {
                applyPaletteToHud()
                updateCardQuickControls()
                relayoutHudWindow(animate = false)
            }
            if (hudSessionActive) {
                ensureOrUpdateFxLayer()
            } else if (fxCanvasView?.hasActiveAnimations() == true) {
                fxCanvasView?.updatePalette(palette)
            } else {
                removeFxLayerImmediate()
            }
        }
    }

    fun syncPausedState(paused: Boolean) {
        mainHandler.post {
            if (paused) {
                if (!takeoverState.snapshot().isUserInControl) {
                    takeoverState.pauseByUser()
                }
            } else {
                takeoverState.handBackToAi()
                stepTimeline.resolveTakeoverCompleted(SystemClock.uptimeMillis())
            }
            emitTakeoverStateEvent()
            if (!hudSessionActive && !hudAttached) return@post
            activeStatusTone = when (takeoverState.snapshot().phase) {
                PhoneControlTakeoverState.Phase.TAKEOVER_NEEDED -> LiquidGlassOverlayKit.StatusTone.WAITING
                PhoneControlTakeoverState.Phase.PAUSED -> LiquidGlassOverlayKit.StatusTone.PAUSED
                PhoneControlTakeoverState.Phase.OPERATING -> LiquidGlassOverlayKit.StatusTone.ACTIVE
            }
            if (paused) {
                wakeOrbIfTucked()
            }
            refreshHudControlsState()
            relayoutHudWindow(animate = true)
            updateEdgeGlowMode()
        }
    }

    fun requestUserTakeover(
        reason: String? = null,
        initiatedByAi: Boolean = true,
        expandPanel: Boolean = true
    ) {
        mainHandler.post {
            cancelCompletionTimer()
            cancelCardAutoCollapse()
            hudSessionActive = true
            val snap = if (initiatedByAi) {
                takeoverState.requestAiTakeover(reason)
            } else {
                takeoverState.pauseByUser(reason)
            }
            MainHudPauseGeneration.shared.transition {
                SafetyGate.setPaused(true)
            }
            if (initiatedByAi) {
                stepTimeline.recordTakeoverNeeded(snap.reason.orEmpty(), SystemClock.uptimeMillis())
            }
            activeStatusTone = if (snap.isAiTakeoverNeeded) {
                LiquidGlassOverlayKit.StatusTone.WAITING
            } else {
                LiquidGlassOverlayKit.StatusTone.PAUSED
            }
            emitTakeoverStateEvent()
            ensureHudMounted()
            ensureOrUpdateFxLayer(forTransientFx = true)
            if (expandPanel && !inputController.isInputOpen) {
                morphToForm(PhoneOverlayGeometry.HudForm.CARD)
            } else if (!expandPanel && hudForm != PhoneOverlayGeometry.HudForm.CAPSULE) {
                morphToForm(PhoneOverlayGeometry.HudForm.CAPSULE)
            } else {
                refreshHudControlsState()
                relayoutHudWindow(animate = true)
            }
            updateEdgeGlowMode()
        }
    }

    fun handBackToAi(optionalNote: String? = null) {
        mainHandler.post {
            val resolver = activeHandoffResolver
            activeHandoffResolver = null
            handoffPromptActive = false
            removeHandoffWindowImmediate()

            takeoverState.handBackToAi()
            stepTimeline.resolveTakeoverCompleted(SystemClock.uptimeMillis())
            MainHudPauseGeneration.shared.transition {
                SafetyGate.setPaused(false)
            }
            activeStatusTone = LiquidGlassOverlayKit.StatusTone.ACTIVE
            emitTakeoverStateEvent()

            resolver?.invoke(HandoffDecision.CONTINUE)

            val cleanNote = SupplementInputSanitizer.sanitize(optionalNote).text
            if (cleanNote != null) {
                stepTimeline.recordUserSupplement(cleanNote, SystemClock.uptimeMillis())
                val event = SupplementInstructionEvent(
                    text = cleanNote,
                    timestampMs = System.currentTimeMillis(),
                    sessionId = SafetyGate.activePhoneSessionIds().firstOrNull()
                )
                for (listener in supplementInstructionListeners) {
                    runCatching { listener(event) }
                }
            }

            if (hudAttached) {
                if (hudForm == PhoneOverlayGeometry.HudForm.CARD) {
                    morphToForm(PhoneOverlayGeometry.HudForm.CAPSULE)
                }
                refreshHudControlsState()
                relayoutHudWindow(animate = true)
            }
            if (SafetyGate.isShowEdgeAurora()) {
                ensureOrUpdateFxLayer(forTransientFx = true)
                fxCanvasView?.setGlowMode(EdgeGlowStateEngine.GlowMode.SUPPLEMENT_SENT_PULSE)
            } else {
                updateEdgeGlowMode()
            }
            showSupplementFeedback("已交还 AI 继续", durationMs = 1_500L)
        }
    }

    private fun emitTakeoverStateEvent() {
        val snap = takeoverState.snapshot()
        val evt = TakeoverStateEvent(
            phase = snap.phase.name,
            paused = snap.isUserInControl || SafetyGate.isPaused(),
            takeoverNeeded = snap.isAiTakeoverNeeded,
            reason = snap.reason
        )
        for (listener in takeoverStateListeners) {
            runCatching { listener(evt) }
        }
    }

    fun isHudVisible(): Boolean = hudAttached && !hiddenForScreenshot && !hiddenForGesture

    fun isSupplementInputOpen(): Boolean = inputController.isInputOpen

    fun showSupplementFeedback(message: String, durationMs: Long = SUPPLEMENT_FEEDBACK_MS) {
        val clean = message.trim()
        if (clean.isEmpty()) return
        mainHandler.post {
            supplementFeedbackClearRunnable?.let { mainHandler.removeCallbacks(it) }
            supplementFeedbackText = clean
            if (hudAttached && !inputController.isInputOpen) {
                refreshHudControlsState()
                relayoutHudWindow(animate = true)
            }
            val clearTask = Runnable {
                supplementFeedbackText = null
                supplementFeedbackClearRunnable = null
                if (hudAttached) {
                    refreshHudControlsState()
                    relayoutHudWindow(animate = true)
                }
            }
            supplementFeedbackClearRunnable = clearTask
            mainHandler.postDelayed(clearTask, durationMs.coerceIn(600L, 4_000L))
        }
    }

    fun isHudSessionActive(): Boolean = hudSessionActive

    fun isPromptActive(): Boolean = confirmPromptActive || handoffPromptActive

    fun currentStepCount(): Int = stepCounter

    fun currentAppLabel(): String = activeAppLabel

    fun bringGrassBagToFrontNow(): Boolean {
        val svc = attachedA11yService ?: GrassBagAccessibilityService.current()
        if (svc != null && svc.bringGrassBagToFront()) {
            return true
        }
        return runCatching {
            val intent = Intent(appContext, MainActivity::class.java).apply {
                action = Intent.ACTION_MAIN
                addCategory(Intent.CATEGORY_LAUNCHER)
                addFlags(
                    Intent.FLAG_ACTIVITY_NEW_TASK or
                        Intent.FLAG_ACTIVITY_SINGLE_TOP or
                        Intent.FLAG_ACTIVITY_REORDER_TO_FRONT or
                        Intent.FLAG_ACTIVITY_RESET_TASK_IF_NEEDED
                )
            }
            val pi = PendingIntent.getActivity(
                appContext,
                7791,
                intent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                val allowMode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.BAKLAVA) {
                    android.app.ActivityOptions.MODE_BACKGROUND_ACTIVITY_START_ALLOW_ALWAYS
                } else {
                    @Suppress("DEPRECATION")
                    android.app.ActivityOptions.MODE_BACKGROUND_ACTIVITY_START_ALLOWED
                }
                val opts = android.app.ActivityOptions.makeBasic()
                    .setPendingIntentBackgroundActivityStartMode(allowMode)
                    .toBundle()
                pi.send(appContext, 0, null, null, null, null, opts)
            } else {
                pi.send()
            }
            true
        }.getOrElse {
            runCatching {
                val fallback = Intent(appContext, MainActivity::class.java).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_REORDER_TO_FRONT)
                }
                appContext.startActivity(fallback)
                true
            }.getOrDefault(false)
        }
    }

    fun setInjectingGesture(active: Boolean) {
        injectingGesture = active
        mainHandler.post {
            updateHudTouchableFlags()
        }
    }

    /**
     * Evaluates whether an incoming main-screen tap/swipe overlaps ONLY our own floating capsule/orb,
     * and if so transiently hides the HUD for the exact duration of that gesture so our capsule
     * NEVER blocks or intercepts a single AI tap/swipe. Hard obstacles (Confirm/Handoff cards,
     * Virtual Display monitor, or open supplement keyboard) are NEVER bypassed.
     */
    fun beginGestureAvoidance(
        startX: Float,
        startY: Float,
        endX: Float? = null,
        endY: Float? = null
    ): Boolean {
        val pad = dp(8f)
        fun Rect?.toBox(): CapsuleGestureAvoidancePolicy.Box? =
            this?.let { CapsuleGestureAvoidancePolicy.Box(it.left, it.top, it.right, it.bottom) }

        val virtualBox = VirtualDisplayMonitorOverlay.peekInstance()?.currentScreenBounds().toBox()
        val hudVisibleNow = hudAttached && !hiddenForScreenshot && !hiddenForGesture
        val action = if (endX != null && endY != null) {
            CapsuleGestureAvoidancePolicy.evaluateMainSwipe(
                x1 = startX,
                y1 = startY,
                x2 = endX,
                y2 = endY,
                hudVisible = hudVisibleNow,
                hudInputOpen = inputController.isInputOpen,
                hudBox = hudScreenBoundsRef.get().toBox(),
                confirmActive = confirmPromptActive,
                confirmBox = confirmScreenBoundsRef.get().toBox(),
                handoffActive = handoffPromptActive,
                handoffBox = handoffScreenBoundsRef.get().toBox(),
                virtualMonitorBox = virtualBox,
                padPx = pad
            )
        } else {
            CapsuleGestureAvoidancePolicy.evaluateMainGesture(
                x = startX,
                y = startY,
                hudVisible = hudVisibleNow,
                hudInputOpen = inputController.isInputOpen,
                hudBox = hudScreenBoundsRef.get().toBox(),
                confirmActive = confirmPromptActive,
                confirmBox = confirmScreenBoundsRef.get().toBox(),
                handoffActive = handoffPromptActive,
                handoffBox = handoffScreenBoundsRef.get().toBox(),
                virtualMonitorBox = virtualBox,
                padPx = pad
            )
        }
        if (action != CapsuleGestureAvoidancePolicy.Action.DODGE_HUD_TRANSIENTLY) {
            return false
        }
        return setHiddenForGestureSync(true)
    }

    fun endGestureAvoidance() {
        setHiddenForGestureSync(false)
    }

    private fun setHiddenForGestureSync(hide: Boolean): Boolean {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            return applyHideForGestureOnMain(hide)
        }
        val latch = CountDownLatch(1)
        val changed = AtomicBoolean(false)
        mainHandler.post {
            changed.set(applyHideForGestureOnMain(hide))
            latch.countDown()
        }
        runCatching { latch.await(180L, TimeUnit.MILLISECONDS) }
        return changed.get()
    }

    private fun applyHideForGestureOnMain(hide: Boolean): Boolean {
        if (hiddenForGesture == hide) return false
        hiddenForGesture = hide
        if (hide && hudForm == PhoneOverlayGeometry.HudForm.CARD) {
            morphToForm(PhoneOverlayGeometry.HudForm.CAPSULE)
        }
        if (hudRootSurface != null) {
            applyHudVisualVisibility(hidden = hide || hiddenForScreenshot)
            updateHudTouchableFlags()
            return true
        }
        return false
    }

    /**
     * Prevents synthesized main-screen Accessibility / Shell gestures from ever landing on
     * GrassBag's Confirmation Card, Handoff Card, active supplement keyboard input, Virtual
     * Screen PiP, or visible non-dodged HUD.
     */
    fun permitsMainGesture(x: Float, y: Float): Boolean {
        if (inputController.isInputOpen || SafetyGate.isSupplementInputActive()) {
            return false
        }
        val slop = dp(6f)
        hudScreenBoundsRef.get()?.let { b ->
            if (hudAttached && !hiddenForScreenshot && !hiddenForGesture &&
                MainHudPauseGeneration.touchesSurface(x, y, b.left, b.top, b.width(), b.height(), slop)
            ) return false
        }
        confirmScreenBoundsRef.get()?.let { b ->
            if (confirmPromptActive &&
                MainHudPauseGeneration.touchesSurface(x, y, b.left, b.top, b.width(), b.height(), slop)
            ) return false
        }
        handoffScreenBoundsRef.get()?.let { b ->
            if (handoffPromptActive &&
                MainHudPauseGeneration.touchesSurface(x, y, b.left, b.top, b.width(), b.height(), slop)
            ) return false
        }
        // Also guard the Virtual Screen PiP window if visible on Display 0!
        VirtualDisplayMonitorOverlay.peekInstance()?.currentScreenBounds()?.let { b ->
            if (MainHudPauseGeneration.touchesSurface(x, y, b.left, b.top, b.width(), b.height(), slop)) {
                return false
            }
        }
        return true
    }

    fun hideForCapture(hide: Boolean): Boolean {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            return applyHideForCaptureOnMain(hide)
        }
        val latch = CountDownLatch(1)
        val changed = AtomicBoolean(false)
        mainHandler.post {
            changed.set(applyHideForCaptureOnMain(hide))
            latch.countDown()
        }
        runCatching { latch.await(320L, TimeUnit.MILLISECONDS) }
        return changed.get()
    }

    private fun applyHideForCaptureOnMain(hide: Boolean): Boolean {
        if (hiddenForScreenshot == hide) return false
        hiddenForScreenshot = hide
        if (hide && hudForm == PhoneOverlayGeometry.HudForm.CARD) {
            morphToForm(PhoneOverlayGeometry.HudForm.CAPSULE)
        }
        var touched = false
        if (hudRootSurface != null) {
            applyHudVisualVisibility(hidden = hide || hiddenForGesture)
            touched = true
        }
        fxCanvasView?.let { v ->
            v.visibility = if (hide) View.INVISIBLE else View.VISIBLE
            touched = true
        }
        if (!hide && hudAttached) {
            ensurePulseLoopRunning()
        }
        return touched
    }

    private fun applyHudVisualVisibility(hidden: Boolean) {
        val vis = if (hidden) View.INVISIBLE else View.VISIBLE
        hudRootSurface?.visibility = vis
        hudDialog?.window?.let { win ->
            win.decorView.visibility = vis
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && hudHardwareBlurActive) {
                runCatching {
                    win.setBackgroundBlurRadius(if (hidden) 0 else dp(HARDWARE_BLUR_RADIUS_DP))
                }
            }
        }
    }

    private fun applyHudCornerRadius(radiusPx: Float) {
        hudRootSurface?.cornerRadiusPx = radiusPx
        hudWindowBgDrawable?.cornerRadius = radiusPx
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && hudHardwareBlurActive) {
            val hidden = hiddenForScreenshot || hiddenForGesture
            runCatching {
                hudDialog?.window?.setBackgroundBlurRadius(if (hidden) 0 else dp(HARDWARE_BLUR_RADIUS_DP))
            }
        }
    }

    private fun applyHudWindowLayout(lp: WindowManager.LayoutParams) {
        val dlg = hudDialog
        if (dlg != null) {
            runCatching {
                val win = dlg.window
                if (win != null) {
                    LiquidGlassOverlayKit.ensureClearOverlayWindow(lp)
                    win.attributes = lp
                }
            }
            return
        }
        val wm = hudWindowManager ?: return
        val surface = hudRootSurface ?: return
        LiquidGlassOverlayKit.ensureClearOverlayWindow(lp)
        runCatching { wm.updateViewLayout(surface, lp) }
    }

    fun hideHud() {
        mainHandler.post {
            dismissSupplementInputOnMain(FloatingCapsuleInputController.DismissReason.HIDE_OR_DESTROY)
            cancelCompletionTimer()
            cancelCardAutoCollapse()
            cancelOrbTuckTimer()
            stopImeWatcher()
            hudSessionActive = false
            hiddenForGesture = false
            stepCounter = 0
            recentSteps.clear()
            stepTimeline.clear()
            takeoverState.reset()
            activeHandoffResolver = null
            emitTakeoverStateEvent()
            iconRequests.select(null, appContext.packageName)
            LiquidGlassOverlayKit.EdgeSlotRegistry.phoneControlOrbSlot = null
            removeHudWindowImmediate()
            removeFxLayerImmediate()
        }
    }

    fun dismissAll() {
        mainHandler.post {
            dismissSupplementInputOnMain(FloatingCapsuleInputController.DismissReason.HIDE_OR_DESTROY)
            cancelCompletionTimer()
            cancelCardAutoCollapse()
            cancelOrbTuckTimer()
            stopImeWatcher()
            hudSessionActive = false
            hiddenForGesture = false
            stepCounter = 0
            recentSteps.clear()
            stepTimeline.clear()
            takeoverState.reset()
            activeHandoffResolver = null
            emitTakeoverStateEvent()
            iconRequests.select(null, appContext.packageName)
            LiquidGlassOverlayKit.EdgeSlotRegistry.phoneControlOrbSlot = null
            removeConfirmWindowImmediate()
            removeHandoffWindowImmediate()
            removeHudWindowImmediate()
            removeFxLayerImmediate()
        }
    }

    // -------------------------------------------------------------------------
    // Live Morphing HUD Updates (`showOrUpdateHud` & `showCompletionAndReturn`)
    // -------------------------------------------------------------------------

    fun showOrUpdateHud(
        actionLabel: String,
        appLabel: String? = null,
        incrementStep: Boolean = true,
        appPackage: String? = null,
        toolName: String? = null
    ) {
        mainHandler.post {
            cancelCompletionTimer()
            val startingFreshSession = !hudSessionActive
            hudSessionActive = true
            if (startingFreshSession) {
                stepCounter = 0
                recentSteps.clear()
                stepTimeline.clear()
                // Start every fresh phone-control task in the clean Capsule form (unless already mounted).
                if (!hudAttached) {
                    hudForm = PhoneOverlayGeometry.HudForm.CAPSULE
                    widthStabilizer?.reset()
                }
            }
            if (incrementStep) {
                stepCounter += 1
            }

            val cleanAction = actionLabel.trim().ifBlank { "正在操控手机…" }
            activeActionLabel = cleanAction
            if (!appLabel.isNullOrBlank()) {
                activeAppLabel = appLabel.trim()
            }
            if (!appPackage.isNullOrBlank() && appPackage != activeAppPackage) {
                activeAppPackage = appPackage.trim()
                requestAppIconAsync(activeAppPackage)
            }

            if (cleanAction.isNotEmpty() && recentSteps.firstOrNull() != cleanAction) {
                recentSteps.addFirst(cleanAction)
                while (recentSteps.size > 6) {
                    recentSteps.removeLast()
                }
            }
            val stepDetail = buildString {
                if (!appLabel.isNullOrBlank()) append("当前页面 · ${appLabel.trim()}")
                if (!toolName.isNullOrBlank() && toolName != "debug_showcase") {
                    if (isNotEmpty()) append(" · ")
                    append(toolName.trim())
                }
            }.ifBlank { null }
            stepTimeline.recordAction(cleanAction, stepDetail, SystemClock.uptimeMillis())

            activeStatusTone = when {
                SafetyGate.isPaused() -> LiquidGlassOverlayKit.StatusTone.PAUSED
                isPromptActive() -> LiquidGlassOverlayKit.StatusTone.WAITING
                else -> LiquidGlassOverlayKit.StatusTone.ACTIVE
            }

            ensureHudMounted()
            ensureOrUpdateFxLayer()
            refreshHudControlsState()
            relayoutHudWindow(animate = hudAttached)
            startImeWatcher()
            if (hudForm == PhoneOverlayGeometry.HudForm.ORB && orbTucked) {
                // Keep tucked during routine steps so user's explicit fold-to-orb choice isn't disturbed.
                updateEdgeOrbRegistry()
            }
        }
    }

    fun showCompletionAndReturn(
        summary: String = "",
        reason: String = "completed",
        autoReturn: Boolean = SafetyGate.isAutoReturnEnabled()
    ) {
        mainHandler.post {
            cancelCompletionTimer()
            cancelCardAutoCollapse()
            stopImeWatcher()
            hudSessionActive = false
            val isStopped = SafetyGate.isNonSuccessTurnEndReason(reason)
            stepTimeline.finishSession(
                isError = isStopped,
                summary = summary.trim().takeIf { it.isNotBlank() },
                nowMs = SystemClock.uptimeMillis()
            )
            activeStatusTone = if (isStopped) {
                LiquidGlassOverlayKit.StatusTone.STOPPED
            } else {
                LiquidGlassOverlayKit.StatusTone.COMPLETED
            }
            activeActionLabel = when {
                summary.isNotBlank() -> summary.trim().take(28)
                isStopped && reason == "emergency_stop" -> "已触发急停"
                isStopped -> "任务已停止"
                else -> "手机操控已完成"
            }

            if (hudAttached) {
                if (inputController.isInputOpen) {
                    dismissSupplementInputOnMain(FloatingCapsuleInputController.DismissReason.HIDE_OR_DESTROY)
                }
                if (hudForm == PhoneOverlayGeometry.HudForm.CARD) {
                    morphToForm(PhoneOverlayGeometry.HudForm.CAPSULE)
                } else if (hudForm == PhoneOverlayGeometry.HudForm.ORB) {
                    wakeOrbIfTucked()
                }
                refreshHudControlsState()
                relayoutHudWindow(animate = true)
            }
            if (SafetyGate.isShowEdgeAurora()) {
                ensureOrUpdateFxLayer(forTransientFx = true)
                fxCanvasView?.setGlowMode(
                    if (isStopped) EdgeGlowStateEngine.GlowMode.ERROR_STOPPED
                    else EdgeGlowStateEngine.GlowMode.COMPLETED
                )
            } else {
                fxCanvasView?.setGlowMode(EdgeGlowStateEngine.GlowMode.IDLE)
                if (fxCanvasView?.hasActiveAnimations() != true) {
                    removeFxLayerImmediate()
                }
            }

            if (autoReturn && !isStopped) {
                mainHandler.postDelayed({ bringGrassBagToFrontNow() }, 420L)
            }

            val hideTask = Runnable {
                if (!hudSessionActive) {
                    LiquidGlassOverlayKit.EdgeSlotRegistry.phoneControlOrbSlot = null
                    animateAndRemoveHudWindow()
                    removeFxLayerImmediate()
                }
            }
            completionHideRunnable = hideTask
            mainHandler.postDelayed(hideTask, if (isStopped) 1_650L else 2_100L)
        }
    }

    private fun requestAppIconAsync(pkg: String) {
        val ticket = iconRequests.select(pkg, appContext.packageName) ?: return
        val cleanPkg = ticket.packageName
        if (cleanPkg == null) {
            applyLoadedAppIcon(null)
            return
        }
        appIconCache[cleanPkg]?.let { cached ->
            applyLoadedAppIcon(cached)
            return
        }
        iconExecutor.execute {
            if (!iconRequests.isCurrent(ticket)) return@execute
            val loaded = runCatching {
                appContext.packageManager.getApplicationIcon(cleanPkg)
            }.getOrNull()
            if (loaded != null) {
                if (appIconCache.size > 64) appIconCache.clear()
                appIconCache[cleanPkg] = loaded
            }
            mainHandler.post {
                if (iconRequests.isCurrent(ticket)) {
                    applyLoadedAppIcon(loaded)
                }
            }
        }
    }

    private fun applyLoadedAppIcon(drawable: Drawable?) {
        capsuleMedallion?.appIcon = drawable
        orbMedallion?.appIcon = drawable
        cardAppIconView?.let { iv ->
            if (drawable != null) {
                iv.setImageDrawable(drawable)
                iv.visibility = View.VISIBLE
            } else {
                iv.visibility = View.GONE
            }
        }
    }

    // -------------------------------------------------------------------------
    // Building & Morphing the 3-Form Liquid Glass HUD
    // -------------------------------------------------------------------------

    @SuppressLint("ClickableViewAccessibility")
    private fun ensureHudMounted() {
        if (hudAttached && hudRootSurface != null && hudWindowManager != null) {
            hudRootSurface?.let { existing ->
                existing.animate().cancel()
                existing.scaleX = 1f
                existing.scaleY = 1f
                existing.alpha = if (hudForm == PhoneOverlayGeometry.HudForm.ORB && orbTucked) 0.74f else 1f
                existing.visibility = if (hiddenForScreenshot) View.INVISIBLE else View.VISIBLE
            }
            ensurePulseLoopRunning()
            return
        }
        val host = resolveOverlayHost() ?: run {
            Log.w(TAG, "Cannot mount phone control capsule: neither Accessibility nor Overlay permission available")
            return
        }
        palette = LiquidGlassOverlayKit.readPalette(appContext)
        val metrics = readScreenMetrics(host.wm)
        val minW = dp(192f)
        val maxW = min(dp(332f), (metrics.width - dp(24f)).coerceAtLeast(minW))
        widthStabilizer = PhoneOverlayGeometry.CapsuleWidthStabilizer(
            minWidthPx = minW,
            maxWidthPx = maxW,
            stepPx = dp(8f),
            shrinkSlackPx = dp(24f),
            shrinkHoldMs = 1_200L
        )

        val surface = LiquidGlassOverlayKit.LiquidGlassSurfaceView(
            context = host.context,
            palette = palette,
            cornerRadiusPx = dpF(CAPSULE_RADIUS_DP)
        ).apply {
            elevation = dpF(8f)
            visibility = if (hiddenForScreenshot || hiddenForGesture) View.INVISIBLE else View.VISIBLE
            setOnTouchListener { _, ev ->
                if (ev.actionMasked == MotionEvent.ACTION_OUTSIDE) {
                    if (inputController.isInputOpen) {
                        dismissSupplementInputOnMain(FloatingCapsuleInputController.DismissReason.OUTSIDE_TOUCH)
                        return@setOnTouchListener true
                    }
                    if (hudForm == PhoneOverlayGeometry.HudForm.CARD) {
                        morphToForm(PhoneOverlayGeometry.HudForm.CAPSULE)
                        return@setOnTouchListener true
                    }
                }
                false
            }
        }

        val column = LinearLayout(host.context).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.WRAP_CONTENT
            )
        }

        // 1. Top Pinned Sleek Capsule Header Row (38dp, visible in HudForm.CAPSULE & HudForm.CARD)
        val capRow = buildCapsuleBarRow(host.context)
        column.addView(capRow)

        // 2. Downward Expandable Control Card Section (visible in HudForm.CARD)
        val cardSection = buildCardExpandedSection(host.context)
        column.addView(cardSection)

        // 3. Compact Single-Line Liquid Glass Supplement Input Dock (visible in HudForm.INPUT)
        val inDock = buildInputDockRow(host.context)
        column.addView(inDock)

        surface.addView(column)

        // 4. Dedicated Edge-Docked Liquid Glass Orb / Micro Tab (visible in HudForm.ORB)
        val orbView = buildOrbView(host.context)
        surface.addView(orbView)

        hudRootSurface = surface
        hudContentColumn = column
        cardExpandedSection = cardSection
        capsuleRow = capRow
        inputDockRow = inDock

        val lp = WindowManager.LayoutParams(
            minW,
            dp(CAPSULE_HEIGHT_DP),
            host.windowType,
            baseHudWindowFlags(),
            PixelFormat.TRANSLUCENT
        ).apply {
            gravity = Gravity.TOP or Gravity.START
            softInputMode = OverlayFocusPolicy.compactSoftInputMode()
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                layoutInDisplayCutoutMode = WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS
            } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                layoutInDisplayCutoutMode = WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
            }
            LiquidGlassOverlayKit.ensureClearOverlayWindow(this)
        }

        applyFormVisibilityImmediate(hudForm)
        refreshHudControlsState()
        computeAndApplyHudLayoutParams(lp, metrics, forceExactWidth = true)

        val reportedBlurEnabled = Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
            runCatching { host.wm.isCrossWindowBlurEnabled }.getOrDefault(false)

        var mountedViaDialog = false
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            mountedViaDialog = runCatching {
                val themedCtx = ContextThemeWrapper(host.context, android.R.style.Theme_Translucent_NoTitleBar)
                val bgDrawable = GradientDrawable().apply {
                    shape = GradientDrawable.RECTANGLE
                    setColor(Color.TRANSPARENT)
                    cornerRadius = surface.cornerRadiusPx
                }
                val dlg = object : Dialog(themedCtx, android.R.style.Theme_Translucent_NoTitleBar) {
                    override fun onTouchEvent(event: MotionEvent): Boolean {
                        if (event.actionMasked == MotionEvent.ACTION_OUTSIDE) {
                            if (inputController.isInputOpen) {
                                dismissSupplementInputOnMain(FloatingCapsuleInputController.DismissReason.OUTSIDE_TOUCH)
                                return true
                            }
                            if (hudForm == PhoneOverlayGeometry.HudForm.CARD) {
                                morphToForm(PhoneOverlayGeometry.HudForm.CAPSULE)
                                return true
                            }
                        }
                        return super.onTouchEvent(event)
                    }
                }
                dlg.requestWindowFeature(Window.FEATURE_NO_TITLE)
                dlg.setCancelable(false)
                dlg.setCanceledOnTouchOutside(false)
                // Install content view FIRST so PhoneWindow creates mDecor before setBackgroundBlurRadius!
                dlg.setContentView(
                    surface,
                    FrameLayout.LayoutParams(
                        FrameLayout.LayoutParams.MATCH_PARENT,
                        FrameLayout.LayoutParams.MATCH_PARENT
                    )
                )
                val win = dlg.window ?: error("Dialog window unavailable")
                win.setType(host.windowType)
                win.setDimAmount(0f)
                win.clearFlags(
                    WindowManager.LayoutParams.FLAG_DIM_BEHIND or
                        WindowManager.LayoutParams.FLAG_BLUR_BEHIND
                )
                win.setBackgroundDrawable(bgDrawable)
                win.setBackgroundBlurRadius(
                    if (hiddenForScreenshot || hiddenForGesture) 0 else dp(HARDWARE_BLUR_RADIUS_DP)
                )
                surface.elevation = 0f
                surface.hardwareBlurActive = true
                win.attributes = lp
                dlg.show()
                win.attributes = lp
                hudDialog = dlg
                hudWindowBgDrawable = bgDrawable
                hudHardwareBlurActive = true
                Log.i(TAG, "Mounted Liquid Glass HUD via API 31+ hardware-blur Dialog (reportedCrossWindowBlur=$reportedBlurEnabled)")
                true
            }.onFailure { err ->
                Log.w(TAG, "Hardware-blur Dialog overlay fallback to WindowManager: ${err.message}")
                (surface.parent as? android.view.ViewGroup)?.removeView(surface)
                surface.hardwareBlurActive = false
                hudDialog = null
                hudWindowBgDrawable = null
                hudHardwareBlurActive = false
            }.getOrDefault(false)
        }

        val mountedOk = if (mountedViaDialog) {
            true
        } else {
            surface.hardwareBlurActive = false
            hudHardwareBlurActive = false
            runCatching {
                host.wm.addView(surface, lp)
                true
            }.onFailure { err ->
                Log.e(TAG, "Failed to add Liquid Glass Capsule window: ${err.message}")
            }.getOrDefault(false)
        }

        if (mountedOk) {
            hudWindowManager = host.wm
            hudLayoutParams = lp
            hudAttached = true
            // Entrance micro-spring
            surface.alpha = 0f
            surface.scaleX = 0.88f
            surface.scaleY = 0.88f
            surface.animate()
                .alpha(if (hudForm == PhoneOverlayGeometry.HudForm.ORB && orbTucked) 0.74f else 1f)
                .scaleX(1f)
                .scaleY(1f)
                .setDuration(220L)
                .setInterpolator(OvershootInterpolator(0.9f))
                .start()
            ensurePulseLoopRunning()
        } else {
            hudRootSurface = null
            hudAttached = false
        }
    }

    private fun baseHudWindowFlags(): Int {
        if (inputController.isInputOpen) {
            return OverlayFocusPolicy.inputDockFlags()
        }
        if (hudForm == PhoneOverlayGeometry.HudForm.CARD) {
            return OverlayFocusPolicy.expandedCardFlags(injectingGesture = injectingGesture || hiddenForGesture)
        }
        return OverlayFocusPolicy.compactFlags(injectingGesture = injectingGesture || hiddenForGesture)
    }

    private fun updateHudTouchableFlags() {
        val lp = hudLayoutParams ?: return
        val nextFlags = baseHudWindowFlags()
        if (lp.flags != nextFlags) {
            lp.flags = nextFlags
            applyHudWindowLayout(lp)
        }
    }

    private fun buildCardExpandedSection(ctx: Context): LinearLayout {
        val section = LinearLayout(ctx).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(16f), dp(14f), dp(16f), dp(14f))
            visibility = View.GONE
        }

        // Apple iOS 27 Single-Button Clean Top Bar:
        // Left: Precision geometric state icon + crisp status title + quiet step count
        // Right: ONLY ONE generous 32dp circular frosted Liquid Glass "Collapse" button (zero 3-icon cluster!)
        val topRow = LinearLayout(ctx).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }

        val headerIcon = LiquidGlassOverlayKit.StateMedallionView(ctx, palette).apply {
            minimalDotMode = true
            medallionDiameterDp = 18f
            layoutParams = LinearLayout.LayoutParams(dp(24f), dp(24f)).apply {
                marginEnd = dp(8f)
            }
        }
        cardHeaderMedallion = headerIcon
        topRow.addView(headerIcon)

        val titleGroup = LinearLayout(ctx).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
        }

        val appTitle = TextView(ctx).apply {
            text = "操作手机中"
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 15.0f)
            typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            setTextColor(palette.inkPrimary)
        }
        cardAppTitleText = appTitle
        titleGroup.addView(appTitle)

        val stepSub = TextView(ctx).apply {
            text = "步骤 1 / 5"
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.0f)
            typeface = Typeface.create("sans-serif", Typeface.NORMAL)
            setTextColor(ColorUtils.setAlphaComponent(palette.inkPrimary, if (palette.isDark) 155 else 145))
            setPadding(dp(8f), 0, dp(4f), 0)
            maxLines = 1
        }
        cardStepSubtitleText = stepSub
        titleGroup.addView(stepSub)
        topRow.addView(titleGroup)

        // Single refined circular frosted Collapse button at top-right
        val collapseBtn = LiquidGlassOverlayKit.ConcentricDiscButton(
            context = ctx,
            palette = palette,
            glyph = LiquidGlassOverlayKit.Glyph.CHEVRON_UP,
            isDestructive = false,
            discDiameterDp = 30f
        ).apply {
            layoutParams = LinearLayout.LayoutParams(dp(34f), dp(34f))
            contentDescription = "收起为顶部胶囊"
            setOnClickListener {
                LiquidGlassOverlayKit.performTickHaptic(this)
                morphToForm(PhoneOverlayGeometry.HudForm.CAPSULE)
            }
        }
        cardCollapseBtn = collapseBtn
        topRow.addView(collapseBtn)
        section.addView(topRow)

        // Conditional Warm-Gold "User Takeover Needed / Paused" Alert Banner Card
        val takeoverCard = LinearLayout(ctx).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            ).apply {
                topMargin = dp(12f)
            }
            setPadding(dp(12f), dp(11f), dp(12f), dp(11f))
            background = pillDrawable(
                ColorUtils.setAlphaComponent(palette.amber, if (palette.isDark) 42 else 30),
                ColorUtils.setAlphaComponent(palette.amber, if (palette.isDark) 128 else 96),
                dpF(16f)
            )
            visibility = View.GONE
        }

        val takeoverTop = LinearLayout(ctx).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        val handIcon = LiquidGlassOverlayKit.SfGlyphView(
            context = ctx,
            glyph = LiquidGlassOverlayKit.Glyph.TAKEOVER_HAND,
            tintColor = palette.amber,
            strokeWidthDp = 1.75f
        ).apply {
            layoutParams = LinearLayout.LayoutParams(dp(18f), dp(18f)).apply {
                marginEnd = dp(7f)
            }
        }
        takeoverTop.addView(handIcon)

        val takeoverTitle = TextView(ctx).apply {
            text = "需要你接管操作"
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 13.5f)
            typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
            setTextColor(palette.amber)
        }
        cardTakeoverTitleText = takeoverTitle
        takeoverTop.addView(takeoverTitle)
        takeoverCard.addView(takeoverTop)

        val takeoverReason = TextView(ctx).apply {
            text = "遇到图形/滑块验证码，请手动完成后交还 AI"
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.8f)
            typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
            setTextColor(palette.inkPrimary)
            setLineSpacing(dpF(2f), 1.05f)
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            ).apply {
                topMargin = dp(5f)
            }
        }
        cardTakeoverReasonText = takeoverReason
        takeoverCard.addView(takeoverReason)

        val takeoverHint = TextView(ctx).apply {
            text = "已暂停自动触控与截屏，请直接在下方操作手机"
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 11.4f)
            setTextColor(ColorUtils.setAlphaComponent(palette.inkPrimary, if (palette.isDark) 185 else 168))
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            ).apply {
                topMargin = dp(3f)
            }
        }
        cardTakeoverHintText = takeoverHint
        takeoverCard.addView(takeoverHint)

        cardTakeoverBanner = takeoverCard
        section.addView(takeoverCard)

        // Subtle hairline divider above step timeline
        val divider1 = View(ctx).apply {
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                max(1, dp(0.75f))
            ).apply {
                topMargin = dp(11f)
                bottomMargin = dp(9f)
            }
            setBackgroundColor(palette.hairlineDivider)
        }
        section.addView(divider1)

        // Scrollable DSHGo-style detailed step timeline (comfortably displays 4-5 steps)
        val scroll = object : ScrollView(ctx) {
            override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
                val maxH = dp(216f)
                val boundedSpec = View.MeasureSpec.makeMeasureSpec(maxH, View.MeasureSpec.AT_MOST)
                super.onMeasure(widthMeasureSpec, boundedSpec)
            }
        }.apply {
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            )
            isVerticalScrollBarEnabled = false
            overScrollMode = View.OVER_SCROLL_NEVER
        }

        val timeline = LinearLayout(ctx).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.WRAP_CONTENT
            )
        }
        cardTimelineContainer = timeline
        scroll.addView(timeline)
        section.addView(scroll)

        // Embedded interactive Liquid Glass supplement mini-slot ("随时补充一句要求…")
        val supplementSlot = LinearLayout(ctx).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                dp(38f)
            ).apply {
                topMargin = dp(11f)
            }
            setPadding(dp(13f), 0, dp(11f), 0)
            background = pillDrawable(
                ColorUtils.setAlphaComponent(palette.inkPrimary, if (palette.isDark) 20 else 13),
                ColorUtils.setAlphaComponent(palette.inkPrimary, if (palette.isDark) 36 else 24),
                dpF(19f)
            )
            setOnClickListener {
                LiquidGlassOverlayKit.performTickHaptic(this)
                openSupplementInputOnMain()
            }
        }

        val slotHint = TextView(ctx).apply {
            text = "随时补充一句要求或纠正下一步…"
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.2f)
            setTextColor(ColorUtils.setAlphaComponent(palette.inkPrimary, if (palette.isDark) 190 else 170))
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
        }
        cardSupplementHintText = slotHint
        supplementSlot.addView(slotHint)

        val slotIcon = LiquidGlassOverlayKit.SfGlyphView(
            context = ctx,
            glyph = LiquidGlassOverlayKit.Glyph.KEYBOARD,
            tintColor = ColorUtils.setAlphaComponent(palette.inkPrimary, if (palette.isDark) 205 else 185),
            strokeWidthDp = 1.65f
        ).apply {
            layoutParams = LinearLayout.LayoutParams(dp(17f), dp(17f))
        }
        cardSupplementIconView = slotIcon
        supplementSlot.addView(slotIcon)
        cardSupplementTriggerRow = supplementSlot
        section.addView(supplementSlot)

        // Operating Semantic Bottom Action Bar (balanced 3-button row: Pause/Takeover · Return · Stop)
        val operatingRow = LinearLayout(ctx).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            ).apply {
                topMargin = dp(11f)
            }
        }

        val pausePill = buildSemanticPill(
            ctx = ctx,
            glyph = LiquidGlassOverlayKit.Glyph.PAUSE,
            label = "暂停 / 接管",
            tintColor = palette.inkPrimary,
            fillColor = palette.innerPillFill,
            strokeColor = palette.innerPillStroke
        ) {
            LiquidGlassOverlayKit.performTickHaptic(it)
            requestUserTakeover(
                reason = "你已暂停自动操控，请直接操作手机，完成后点「交还 AI」",
                initiatedByAi = false,
                expandPanel = true
            )
        }.apply {
            layoutParams = LinearLayout.LayoutParams(0, dp(36f), 1.15f)
        }
        operatingRow.addView(pausePill)

        val returnPill = buildSemanticPill(
            ctx = ctx,
            glyph = null,
            label = "返回应用",
            tintColor = palette.inkPrimary,
            fillColor = palette.innerPillFill,
            strokeColor = palette.innerPillStroke
        ) {
            LiquidGlassOverlayKit.performTickHaptic(it)
            morphToForm(PhoneOverlayGeometry.HudForm.CAPSULE)
            bringGrassBagToFrontNow()
        }.apply {
            layoutParams = LinearLayout.LayoutParams(0, dp(36f), 0.92f).apply {
                marginStart = dp(8f)
            }
        }
        operatingRow.addView(returnPill)

        val stopPill = buildSemanticPill(
            ctx = ctx,
            glyph = LiquidGlassOverlayKit.Glyph.STOP,
            label = "结束任务",
            tintColor = palette.rose,
            fillColor = ColorUtils.setAlphaComponent(palette.rose, if (palette.isDark) 38 else 24),
            strokeColor = ColorUtils.setAlphaComponent(palette.rose, if (palette.isDark) 105 else 78)
        ) {
            triggerEmergencyStopFromOverlay(it)
        }.apply {
            layoutParams = LinearLayout.LayoutParams(0, dp(36f), 0.98f).apply {
                marginStart = dp(8f)
            }
        }
        operatingRow.addView(stopPill)
        cardOperatingActionsRow = operatingRow
        section.addView(operatingRow)

        // Takeover / Paused Semantic Bottom Action Column:
        // Primary: full-width high-contrast "我已完成，交还 AI 继续"
        // Secondary: "先收起去操作" + "结束任务"
        val takeoverActions = LinearLayout(ctx).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            ).apply {
                topMargin = dp(11f)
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
            handBackToAi()
        }.apply {
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                dp(42f)
            )
        }
        cardHandBackPrimaryBtn = handBackPrimary
        takeoverActions.addView(handBackPrimary)

        val takeoverSecondaryRow = LinearLayout(ctx).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            ).apply {
                topMargin = dp(8f)
            }
        }

        val collapseToOperateBtn = buildSemanticPill(
            ctx = ctx,
            glyph = null,
            label = "先收起去操作",
            tintColor = palette.inkPrimary,
            fillColor = palette.innerPillFill,
            strokeColor = palette.innerPillStroke
        ) {
            LiquidGlassOverlayKit.performTickHaptic(it)
            morphToForm(PhoneOverlayGeometry.HudForm.CAPSULE)
        }.apply {
            layoutParams = LinearLayout.LayoutParams(0, dp(36f), 1.15f)
        }
        takeoverSecondaryRow.addView(collapseToOperateBtn)

        val takeoverStopBtn = buildSemanticPill(
            ctx = ctx,
            glyph = LiquidGlassOverlayKit.Glyph.STOP,
            label = "结束任务",
            tintColor = palette.rose,
            fillColor = ColorUtils.setAlphaComponent(palette.rose, if (palette.isDark) 38 else 24),
            strokeColor = ColorUtils.setAlphaComponent(palette.rose, if (palette.isDark) 105 else 78)
        ) {
            triggerEmergencyStopFromOverlay(it)
        }.apply {
            layoutParams = LinearLayout.LayoutParams(0, dp(36f), 0.85f).apply {
                marginStart = dp(8f)
            }
        }
        takeoverSecondaryRow.addView(takeoverStopBtn)
        takeoverActions.addView(takeoverSecondaryRow)

        cardTakeoverActionsCol = takeoverActions
        section.addView(takeoverActions)

        return section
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
        setPadding(dp(12f), 0, dp(12f), 0)
        background = pillDrawable(fillColor, strokeColor, dpF(99f))
        if (glyph != null) {
            val icon = LiquidGlassOverlayKit.SfGlyphView(
                context = ctx,
                glyph = glyph,
                tintColor = tintColor,
                strokeWidthDp = 1.75f
            ).apply {
                layoutParams = LinearLayout.LayoutParams(dp(15f), dp(15f)).apply {
                    marginEnd = dp(6f)
                }
            }
            addView(icon)
        }
        val tv = TextView(ctx).apply {
            text = label
            setTextSize(TypedValue.COMPLEX_UNIT_SP, if (bold) 13.2f else 12.2f)
            typeface = Typeface.create("sans-serif-medium", if (bold) Typeface.BOLD else Typeface.NORMAL)
            setTextColor(tintColor)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
        }
        addView(tv)
        setOnClickListener(onClick)
    }

    private fun buildInputDockRow(ctx: Context): LinearLayout {
        val row = LinearLayout(ctx).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            )
            minimumHeight = dp(INPUT_DOCK_MIN_HEIGHT_DP)
            setPadding(dp(12f), dp(6f), dp(7f), dp(6f))
            visibility = View.GONE
        }

        // Left warm amber listening indicator dot
        val dot = View(ctx).apply {
            layoutParams = LinearLayout.LayoutParams(dp(8f), dp(8f)).apply {
                marginEnd = dp(9f)
            }
            background = GradientDrawable().apply {
                shape = GradientDrawable.OVAL
                setColor(palette.amber)
            }
        }
        inputDockDot = dot
        row.addView(dot)

        // Single-line compact auto-growing EditText (up to 3 lines max, never half-screen!)
        val edit = object : EditText(ctx) {
            override fun onKeyPreIme(keyCode: Int, event: KeyEvent?): Boolean {
                if (keyCode == KeyEvent.KEYCODE_BACK && event?.action == KeyEvent.ACTION_UP) {
                    dismissSupplementInputOnMain(FloatingCapsuleInputController.DismissReason.BACK_KEY)
                    return true
                }
                return super.onKeyPreIme(keyCode, event)
            }
        }.apply {
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
            background = null
            hint = "随时补充要求或纠正下一步…"
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 13.5f)
            setTextColor(palette.inkPrimary)
            setHintTextColor(palette.inkTertiary)
            minHeight = dp(36f)
            maxLines = 3
            gravity = Gravity.CENTER_VERTICAL
            isFocusable = true
            isFocusableInTouchMode = true
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_CAP_SENTENCES
            imeOptions = EditorInfo.IME_ACTION_SEND or EditorInfo.IME_FLAG_NO_EXTRACT_UI
            setPadding(0, dp(4f), dp(6f), dp(4f))
            setOnEditorActionListener { _, actionId, event ->
                val isEnterSend = actionId == EditorInfo.IME_ACTION_SEND ||
                    actionId == EditorInfo.IME_ACTION_DONE ||
                    (event != null && event.keyCode == KeyEvent.KEYCODE_ENTER && event.action == KeyEvent.ACTION_DOWN)
                if (isEnterSend) {
                    submitSupplementInputOnMain()
                    true
                } else {
                    false
                }
            }
        }
        inputEditText = edit
        row.addView(edit)

        // Compact primary Send button (32dp glowing accent disc with crisp white upward arrow)
        val sendBtn = LiquidGlassOverlayKit.ConcentricDiscButton(
            context = ctx,
            palette = palette,
            glyph = LiquidGlassOverlayKit.Glyph.SEND,
            isDestructive = false,
            discDiameterDp = 32f
        ).apply {
            isPrimarySolid = true
            highlightColorOverride = palette.accent
            layoutParams = LinearLayout.LayoutParams(dp(38f), dp(38f))
            contentDescription = "发送补充要求"
            setOnClickListener {
                LiquidGlassOverlayKit.performTickHaptic(this)
                submitSupplementInputOnMain()
            }
        }
        inputSendBtn = sendBtn
        row.addView(sendBtn)

        // Compact subtle Close button (26dp disc inside 34x36dp touch target)
        val closeBtn = LiquidGlassOverlayKit.ConcentricDiscButton(
            context = ctx,
            palette = palette,
            glyph = LiquidGlassOverlayKit.Glyph.CLOSE,
            isDestructive = false,
            discDiameterDp = 26f
        ).apply {
            layoutParams = LinearLayout.LayoutParams(dp(34f), dp(36f))
            contentDescription = "收起输入框"
            setOnClickListener {
                LiquidGlassOverlayKit.performTickHaptic(this)
                dismissSupplementInputOnMain(FloatingCapsuleInputController.DismissReason.CLOSE_BUTTON)
            }
        }
        inputCloseBtn = closeBtn
        row.addView(closeBtn)

        return row
    }

    private fun buildQuickPill(ctx: Context, text: String, onClick: (View) -> Unit): TextView =
        TextView(ctx).apply {
            this.text = text
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 11.5f)
            typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
            gravity = Gravity.CENTER
            setPadding(dp(10f), dp(6f), dp(10f), dp(6f))
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            )
            background = pillDrawable(palette.innerPillFill, palette.innerPillStroke, dpF(99f))
            setTextColor(palette.inkPrimary)
            setOnClickListener(onClick)
        }

    @SuppressLint("ClickableViewAccessibility")
    private fun buildCapsuleBarRow(ctx: Context): LinearLayout {
        val row = LinearLayout(ctx).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                dp(CAPSULE_HEIGHT_DP)
            )
            setPadding(dp(7f), 0, dp(6f), 0)
        }

        // Left: Apple Dynamic Island precision geometric vector state indicator
        // (luminous aurora ring / SF pause / SF hand.raised / SF check — zero coarse flat dot!)
        val medallion = LiquidGlassOverlayKit.StateMedallionView(ctx, palette).apply {
            minimalDotMode = true
            medallionDiameterDp = 19f
            layoutParams = LinearLayout.LayoutParams(dp(28f), dp(CAPSULE_HEIGHT_DP)).apply {
                marginStart = dp(2f)
            }
            contentDescription = "收起为侧边小标签"
        }
        attachCapsuleDragOrClickGesture(medallion) {
            LiquidGlassOverlayKit.performTickHaptic(medallion)
            foldCapsuleIntoOrb()
        }
        capsuleMedallion = medallion
        row.addView(medallion)

        // Middle: Clean single-line action label (tap anywhere on text to smoothly expand DSHGo panel;
        // NO cramped dropdown arrow icon taking up space!)
        val centerBox = LinearLayout(ctx).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.MATCH_PARENT, 1f)
            setPadding(dp(5f), 0, dp(8f), 0)
        }

        val actionTv = TextView(ctx).apply {
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 13.2f)
            typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            setTextColor(palette.inkPrimary)
        }
        capsuleActionText = actionTv
        centerBox.addView(actionTv)

        attachCapsuleDragOrClickGesture(centerBox) {
            LiquidGlassOverlayKit.performTickHaptic(centerBox)
            if (hudForm == PhoneOverlayGeometry.HudForm.CARD) {
                morphToForm(PhoneOverlayGeometry.HudForm.CAPSULE)
            } else {
                morphToForm(PhoneOverlayGeometry.HudForm.CARD)
            }
        }
        capsuleCenterBox = centerBox
        row.addView(centerBox)

        // Right Control A (Operating): Generous 31dp frosted SF Symbols Pause/Takeover disc
        val pauseBtn = LiquidGlassOverlayKit.ConcentricDiscButton(
            context = ctx,
            palette = palette,
            glyph = LiquidGlassOverlayKit.Glyph.PAUSE,
            isDestructive = false,
            discDiameterDp = 31f
        ).apply {
            layoutParams = LinearLayout.LayoutParams(dp(34f), dp(CAPSULE_HEIGHT_DP)).apply {
                marginEnd = dp(4f)
            }
            contentDescription = "暂停并人工接管"
            setOnClickListener {
                LiquidGlassOverlayKit.performTickHaptic(this)
                requestUserTakeover(
                    reason = "你已暂停自动操控，请直接操作手机，完成后点「交还 AI」",
                    initiatedByAi = false,
                    expandPanel = false
                )
            }
        }
        capsulePauseBtn = pauseBtn
        row.addView(pauseBtn)

        // Right Control A' (Takeover / Paused): Sleek Apple-grade primary pill "交还 AI"
        val handBackPill = LinearLayout(ctx).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                dp(30f)
            ).apply {
                marginEnd = dp(5f)
            }
            setPadding(dp(11f), 0, dp(11f), 0)
            background = pillDrawable(
                palette.accent,
                ColorUtils.setAlphaComponent(Color.WHITE, 96),
                dpF(15f)
            )
            visibility = View.GONE
            setOnClickListener {
                LiquidGlassOverlayKit.performTickHaptic(this)
                handBackToAi()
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
        capsuleHandBackPill = handBackPill
        row.addView(handBackPill)

        // Right Control B: Generous 31dp frosted SF Symbols `text.bubble` Supplement Input disc
        val kbBtn = LiquidGlassOverlayKit.ConcentricDiscButton(
            context = ctx,
            palette = palette,
            glyph = LiquidGlassOverlayKit.Glyph.KEYBOARD,
            isDestructive = false,
            discDiameterDp = 31f
        ).apply {
            layoutParams = LinearLayout.LayoutParams(dp(34f), dp(CAPSULE_HEIGHT_DP))
            contentDescription = "打开键盘补充要求"
            setOnClickListener {
                LiquidGlassOverlayKit.performTickHaptic(this)
                openSupplementInputOnMain()
            }
        }
        capsuleKeyboardBtn = kbBtn
        row.addView(kbBtn)

        return row
    }

    @SuppressLint("ClickableViewAccessibility")
    private fun buildOrbView(ctx: Context): LiquidGlassOverlayKit.StateMedallionView {
        val orb = LiquidGlassOverlayKit.StateMedallionView(ctx, palette).apply {
            medallionDiameterDp = 30f
            layoutParams = FrameLayout.LayoutParams(dp(ORB_SIZE_DP), dp(ORB_SIZE_DP), Gravity.CENTER)
            contentDescription = "GrassBag 操控浮球（轻点展开，长按 1 秒急停）"
            visibility = View.GONE
        }
        attachOrbTouchHandler(orb)
        orbMedallion = orb
        return orb
    }

    // -------------------------------------------------------------------------
    // Supplement Keyboard Input Dock (Zero-Obstruction Focus State Machine)
    // -------------------------------------------------------------------------

    private fun openSupplementInputOnMain() {
        if (!hudAttached || hudRootSurface == null || hudLayoutParams == null || hudWindowManager == null) return
        if (inputController.isInputOpen) return

        cancelCardAutoCollapse()
        cancelOrbTuckTimer()
        hudPositionAnimator?.cancel()

        val plan = inputController.openInput(
            currentForm = hudForm,
            currentAnchor = capsuleAnchor,
            currentYFraction = capsuleTopYFraction
        )
        if (plan.suspendPhoneAutomation) {
            SafetyGate.setSupplementInputActive(true)
        }

        hudForm = PhoneOverlayGeometry.HudForm.INPUT
        val surface = hudRootSurface ?: return
        val lp = hudLayoutParams ?: return
        val wm = hudWindowManager ?: return
        val metrics = readScreenMetrics(wm)

        applyFormVisibilityImmediate(PhoneOverlayGeometry.HudForm.INPUT)
        refreshHudControlsState()

        lp.flags = plan.windowFlags
        lp.softInputMode = plan.softInputMode
        LiquidGlassOverlayKit.ensureClearOverlayWindow(lp)
        computeAndApplyHudLayoutParams(lp, metrics, forceExactWidth = true)
        applyHudWindowLayout(lp)
        updateEdgeGlowMode()

        // Smooth tactile pop-in right above the soft keyboard
        surface.scaleX = 0.96f
        surface.scaleY = 0.96f
        surface.animate()
            .scaleX(1f)
            .scaleY(1f)
            .setDuration(180L)
            .setInterpolator(DecelerateInterpolator(1.6f))
            .start()

        val edit = inputEditText ?: return
        edit.setText("")
        edit.requestFocus()
        showSoftKeyboardReliably(edit, surface)
    }

    private fun showSoftKeyboardReliably(edit: EditText, surface: View) {
        fun triggerIme() {
            if (!hudAttached || !inputController.isInputOpen) return
            edit.requestFocus()
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                runCatching { edit.windowInsetsController?.show(WindowInsets.Type.ime()) }
            }
            runCatching {
                val imm = appContext.getSystemService(Context.INPUT_METHOD_SERVICE) as? InputMethodManager
                imm?.showSoftInput(edit, InputMethodManager.SHOW_IMPLICIT)
            }
        }

        if (surface.hasWindowFocus()) {
            edit.post { triggerIme() }
        } else {
            val vto = surface.viewTreeObserver
            val focusListener = object : android.view.ViewTreeObserver.OnWindowFocusChangeListener {
                override fun onWindowFocusChanged(hasFocus: Boolean) {
                    if (hasFocus) {
                        runCatching {
                            if (vto.isAlive) vto.removeOnWindowFocusChangeListener(this)
                        }
                        edit.post { triggerIme() }
                    }
                }
            }
            runCatching { vto.addOnWindowFocusChangeListener(focusListener) }
            // Deterministic fallback in case window focus already transitioned asynchronously.
            mainHandler.postDelayed({
                runCatching {
                    if (vto.isAlive) vto.removeOnWindowFocusChangeListener(focusListener)
                }
                triggerIme()
            }, 140L)
        }
    }

    private fun dismissSupplementInputOnMain(reason: FloatingCapsuleInputController.DismissReason) {
        val plan = inputController.dismissInput(
            reason = reason,
            injectingGesture = injectingGesture || hiddenForGesture
        ) ?: run {
            if (SafetyGate.isSupplementInputActive()) {
                SafetyGate.setSupplementInputActive(false)
            }
            return
        }
        executeCloseInputPlan(plan)
    }

    private fun submitSupplementInputOnMain() {
        val raw = inputEditText?.text?.toString()
        when (val outcome = inputController.submitInstruction(raw, SystemClock.uptimeMillis(), injectingGesture)) {
            is FloatingCapsuleInputController.SubmitOutcome.Rejected -> {
                if (outcome.reason == "blank" || outcome.reason == "empty") {
                    LiquidGlassOverlayKit.performTickHaptic(inputSendBtn ?: hudRootSurface ?: return)
                }
            }
            is FloatingCapsuleInputController.SubmitOutcome.Accepted -> {
                executeCloseInputPlan(outcome.closePlan)
            }
        }
    }

    private fun executeCloseInputPlan(plan: FloatingCapsuleInputController.ClosePlan) {
        // Step 1: IMMEDIATELY hide soft keyboard & clear EditText focus
        val edit = inputEditText
        if (plan.hideKeyboardFirst && edit != null) {
            runCatching {
                val imm = appContext.getSystemService(Context.INPUT_METHOD_SERVICE) as? InputMethodManager
                imm?.hideSoftInputFromWindow(edit.windowToken, 0)
            }
            edit.clearFocus()
            edit.setText("")
        }

        // Step 2: IMMEDIATELY restore FLAG_NOT_FOCUSABLE & collapse back to top sleek capsule
        capsuleAnchor = plan.restoreAnchor
        capsuleTopYFraction = plan.restoreYFraction
        hudForm = plan.restoreForm

        val surface = hudRootSurface
        val lp = hudLayoutParams
        val wm = hudWindowManager
        if (hudAttached && surface != null && lp != null && wm != null) {
            lp.flags = plan.restoreWindowFlags
            lp.softInputMode = plan.restoreSoftInputMode
            LiquidGlassOverlayKit.ensureClearOverlayWindow(lp)
            applyFormVisibilityImmediate(hudForm)
            refreshHudControlsState()
            computeAndApplyHudLayoutParams(lp, readScreenMetrics(wm), forceExactWidth = true)
            applyHudWindowLayout(lp)
        }

        // Step 3: Release suspension latch & emit onSupplementInputStateChanged(active = false)
        if (plan.resumePhoneAutomation) {
            SafetyGate.setSupplementInputActive(false)
        }

        // Step 4: Trigger brief Emerald Shimmer Pulse + confirmation feedback, and dispatch
        // supplement instruction AFTER IME dismissal animation completes so AI sees 0% keyboard!
        val dispatchText = plan.dispatchText
        if (dispatchText != null) {
            stepTimeline.recordUserSupplement(dispatchText, SystemClock.uptimeMillis())
            if (SafetyGate.isShowEdgeAurora()) {
                ensureOrUpdateFxLayer(forTransientFx = true)
                fxCanvasView?.setGlowMode(EdgeGlowStateEngine.GlowMode.SUPPLEMENT_SENT_PULSE)
            } else {
                updateEdgeGlowMode()
            }
            showSupplementFeedback("✓ 已补充给 AI")
            val activeSessionId = SafetyGate.activePhoneSessionIds().firstOrNull()
            val timestampMs = System.currentTimeMillis()
            val event = SupplementInstructionEvent(
                text = dispatchText,
                timestampMs = timestampMs,
                sessionId = activeSessionId
            )
            mainHandler.postDelayed({
                for (listener in supplementInstructionListeners) {
                    runCatching { listener(event) }
                }
            }, plan.dispatchDelayMs.coerceAtLeast(0L))
        } else {
            updateEdgeGlowMode()
        }
    }

    private fun triggerEmergencyStopFromOverlay(hapticAnchor: View?) {
        hapticAnchor?.let { LiquidGlassOverlayKit.performTickHaptic(it, heavy = true) }
        val resolver = activeHandoffResolver
        activeHandoffResolver = null
        handoffPromptActive = false
        takeoverState.reset()
        emitTakeoverStateEvent()
        MainHudPauseGeneration.shared.transition {
            SafetyGate.triggerEmergencyStop()
        }
        resolver?.invoke(HandoffDecision.STOP)
        showCompletionAndReturn(summary = "已触发急停", reason = "emergency_stop", autoReturn = false)
    }

    // -------------------------------------------------------------------------
    // Touch Gesture Physics: Capsule Drag / Anchor-Snap / Past-Bezel Fold
    // -------------------------------------------------------------------------

    @SuppressLint("ClickableViewAccessibility")
    private fun attachCapsuleDragOrClickGesture(target: View, onTap: () -> Unit) {
        val touchSlop = ViewConfiguration.get(target.context).scaledTouchSlop
        var downRawX = 0f
        var downRawY = 0f
        var startWinX = 0
        var startBottomOffset = 0
        var dragging = false
        var velocityTracker: VelocityTracker? = null

        target.setOnTouchListener { v, ev ->
            val flags = ev.flags
            val obscured = (flags and MotionEvent.FLAG_WINDOW_IS_OBSCURED) != 0
            if (obscured && ev.actionMasked == MotionEvent.ACTION_DOWN) {
                return@setOnTouchListener false
            }
            val lp = hudLayoutParams ?: return@setOnTouchListener false
            val wm = hudWindowManager ?: return@setOnTouchListener false
            val surface = hudRootSurface ?: return@setOnTouchListener false

            when (ev.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    hudPositionAnimator?.cancel()
                    downRawX = ev.rawX
                    downRawY = ev.rawY
                    startWinX = lp.x
                    startBottomOffset = lp.y
                    dragging = false
                    velocityTracker?.recycle()
                    velocityTracker = VelocityTracker.obtain().also { it.addMovement(ev) }
                    resetCardAutoCollapseTimer()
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
                        val metrics = readScreenMetrics(wm)
                        val boxH = max(surface.height, lp.height)
                        // Allow dragging past left/right screen edge up to 44dp so past-bezel fold feels natural!
                        val overDrag = dp(44f)
                        lp.x = (startWinX + dx.roundToInt()).coerceIn(-overDrag, metrics.width - lp.width + overDrag)
                        val minTopY = metrics.safeTop + dp(TOP_DOCK_MARGIN_DP)
                        val maxTopY = (metrics.height - metrics.safeBottom - dp(SCREEN_MARGIN_DP) - boxH)
                            .coerceAtLeast(minTopY)
                        lp.y = (startBottomOffset + dy.roundToInt()).coerceIn(minTopY, maxTopY)
                        applyHudWindowLayout(lp)
                        publishHudBoundsFromParams(lp, metrics, surface.width, surface.height)
                    }
                    true
                }
                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                    velocityTracker?.addMovement(ev)
                    velocityTracker?.computeCurrentVelocity(1000)
                    val vx = velocityTracker?.xVelocity ?: 0f
                    velocityTracker?.recycle()
                    velocityTracker = null

                    if (!dragging && ev.actionMasked == MotionEvent.ACTION_UP) {
                        v.performClick()
                        onTap()
                    } else if (dragging) {
                        val metrics = readScreenMetrics(wm)
                        val boxW = max(surface.width, lp.width)
                        val boxH = max(surface.height, lp.height)
                        val topY = lp.y
                        capsuleTopYFraction = PhoneOverlayGeometry.topYToFraction(
                            topY = topY,
                            screenHeight = metrics.height,
                            safeTop = metrics.safeTop,
                            safeBottom = metrics.safeBottom,
                            boxHeight = boxH,
                            marginPx = dp(TOP_DOCK_MARGIN_DP)
                        )

                        // Check if dragged past screen bezel or flung off edge -> fold directly into Edge Orb!
                        val foldSide = if (hudForm == PhoneOverlayGeometry.HudForm.CAPSULE) {
                            PhoneOverlayGeometry.detectPastEdgeFold(
                                rawLeftX = lp.x.toFloat(),
                                boxWidth = boxW,
                                screenWidth = metrics.width,
                                pastEdgeThresholdPx = dp(28f),
                                velocityXPerSec = vx
                            )
                        } else {
                            null
                        }

                        if (foldSide != null) {
                            orbSide = foldSide
                            orbTopYPx = topY.coerceAtLeast(metrics.safeTop + dp(ORB_MARGIN_DP))
                            savePlacement()
                            LiquidGlassOverlayKit.performTickHaptic(surface)
                            morphToForm(PhoneOverlayGeometry.HudForm.ORB)
                        } else {
                            capsuleAnchor = PhoneOverlayGeometry.snapHorizontalAnchor(
                                boxCenterX = lp.x + boxW / 2f,
                                screenWidth = metrics.width,
                                velocityXPerSec = vx
                            )
                            savePlacement()
                            relayoutHudWindow(animate = true)
                        }
                    }
                    dragging = false
                    true
                }
                else -> false
            }
        }
    }

    // -------------------------------------------------------------------------
    // Touch Gesture Physics: Orb Tap-to-Expand, Edge-Snap Drag, & 1s Hold-to-Stop
    // -------------------------------------------------------------------------

    @SuppressLint("ClickableViewAccessibility")
    private fun attachOrbTouchHandler(orbView: View) {
        val touchSlop = ViewConfiguration.get(orbView.context).scaledTouchSlop
        var downRawX = 0f
        var downRawY = 0f
        var startWinX = 0
        var startWinY = 0
        var dragging = false
        var velocityTracker: VelocityTracker? = null

        orbView.setOnTouchListener { _, ev ->
            val lp = hudLayoutParams ?: return@setOnTouchListener false
            val wm = hudWindowManager ?: return@setOnTouchListener false
            val surface = hudRootSurface ?: return@setOnTouchListener false

            when (ev.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    hudPositionAnimator?.cancel()
                    cancelOrbTuckTimer()
                    if (orbTucked) {
                        orbTucked = false
                        surface.animate().alpha(1f).setDuration(120L).start()
                    }
                    downRawX = ev.rawX
                    downRawY = ev.rawY
                    startWinX = lp.x
                    startWinY = lp.y
                    dragging = false
                    velocityTracker?.recycle()
                    velocityTracker = VelocityTracker.obtain().also { it.addMovement(ev) }

                    holdToStop.onDown(SystemClock.uptimeMillis())
                    startHoldStopProgressTicker(surface)
                    true
                }
                MotionEvent.ACTION_MOVE -> {
                    velocityTracker?.addMovement(ev)
                    val dx = ev.rawX - downRawX
                    val dy = ev.rawY - downRawY
                    if (!dragging && hypot(dx.toDouble(), dy.toDouble()) > touchSlop) {
                        dragging = true
                        holdToStop.onDragExceededSlop()
                        stopHoldStopProgressTicker(surface)
                    }
                    if (dragging && !holdToStop.triggered) {
                        val metrics = readScreenMetrics(wm)
                        val orbPx = dp(ORB_SIZE_DP)
                        lp.x = (startWinX + dx.roundToInt()).coerceIn(0, (metrics.width - orbPx).coerceAtLeast(0))
                        lp.y = (startWinY + dy.roundToInt()).coerceIn(
                            metrics.safeTop + dp(ORB_MARGIN_DP),
                            (metrics.height - metrics.safeBottom - orbPx - dp(ORB_MARGIN_DP)).coerceAtLeast(metrics.safeTop)
                        )
                        applyHudWindowLayout(lp)
                        publishHudBoundsFromParams(lp, metrics, orbPx, orbPx)
                    }
                    true
                }
                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                    velocityTracker?.addMovement(ev)
                    velocityTracker?.computeCurrentVelocity(1000)
                    val vx = velocityTracker?.xVelocity ?: 0f
                    velocityTracker?.recycle()
                    velocityTracker = null

                    val wasHoldTriggered = holdToStop.triggered
                    holdToStop.reset()
                    stopHoldStopProgressTicker(surface)

                    if (wasHoldTriggered) {
                        return@setOnTouchListener true
                    }
                    if (!dragging && ev.actionMasked == MotionEvent.ACTION_UP) {
                        LiquidGlassOverlayKit.performTickHaptic(surface)
                        morphToForm(PhoneOverlayGeometry.HudForm.CAPSULE)
                    } else {
                        val metrics = readScreenMetrics(wm)
                        val orbPx = dp(ORB_SIZE_DP)
                        orbSide = PhoneOverlayGeometry.snapEdgeSide(
                            centerX = lp.x + orbPx / 2f,
                            screenWidth = metrics.width,
                            velocityXPerSec = vx
                        )
                        val otherSlot = LiquidGlassOverlayKit.EdgeSlotRegistry.virtualMonitorDockSlot
                        orbTopYPx = PhoneOverlayGeometry.resolveNonOverlappingEdgeTopY(
                            desiredTopY = lp.y,
                            ownHeight = orbPx,
                            safeTop = metrics.safeTop,
                            safeBottom = metrics.safeBottom,
                            screenHeight = metrics.height,
                            marginPx = dp(ORB_MARGIN_DP),
                            otherSide = otherSlot?.side,
                            ownSide = orbSide,
                            otherTopY = otherSlot?.topY,
                            otherHeight = otherSlot?.heightPx ?: 0,
                            minGapPx = dp(10f)
                        )
                        savePlacement()
                        updateEdgeOrbRegistry()
                        relayoutHudWindow(animate = true)
                        scheduleOrbIdleTuck()
                    }
                    dragging = false
                    true
                }
                else -> false
            }
        }
    }

    private fun startHoldStopProgressTicker(surface: LiquidGlassOverlayKit.LiquidGlassSurfaceView) {
        stopHoldStopProgressTicker(surface)
        val task = object : Runnable {
            override fun run() {
                if (!hudAttached || hudForm != PhoneOverlayGeometry.HudForm.ORB || !holdToStop.isArmed) {
                    surface.holdStopProgress = 0f
                    return
                }
                val now = SystemClock.uptimeMillis()
                val p = holdToStop.progress(now)
                surface.holdStopProgress = p
                if (holdToStop.pollTrigger(now)) {
                    surface.holdStopProgress = 1f
                    triggerEmergencyStopFromOverlay(surface)
                    return
                }
                mainHandler.postDelayed(this, 16L)
            }
        }
        holdStopPollRunnable = task
        mainHandler.postDelayed(task, 90L)
    }

    private fun stopHoldStopProgressTicker(surface: LiquidGlassOverlayKit.LiquidGlassSurfaceView?) {
        holdStopPollRunnable?.let { mainHandler.removeCallbacks(it) }
        holdStopPollRunnable = null
        surface?.holdStopProgress = 0f
    }

    // -------------------------------------------------------------------------
    // Form Morphing (`Orb <-> Capsule <-> Upward Control Card`) & Layout
    // -------------------------------------------------------------------------

    private fun foldCapsuleIntoOrb() {
        val lp = hudLayoutParams
        val metrics = readScreenMetrics()
        if (lp != null && hudForm != PhoneOverlayGeometry.HudForm.ORB) {
            val boxW = lp.width
            val centerX = lp.x + boxW / 2f
            orbSide = when (capsuleAnchor) {
                PhoneOverlayGeometry.HorizontalAnchor.LEFT -> PhoneOverlayGeometry.EdgeSide.LEFT
                PhoneOverlayGeometry.HorizontalAnchor.RIGHT -> PhoneOverlayGeometry.EdgeSide.RIGHT
                PhoneOverlayGeometry.HorizontalAnchor.CENTER ->
                    if (centerX < metrics.width / 2f) PhoneOverlayGeometry.EdgeSide.LEFT else PhoneOverlayGeometry.EdgeSide.RIGHT
            }
            val currentTopY = if ((lp.gravity and Gravity.VERTICAL_GRAVITY_MASK) == Gravity.BOTTOM) {
                metrics.height - lp.y - dp(ORB_SIZE_DP)
            } else {
                lp.y
            }
            val otherSlot = LiquidGlassOverlayKit.EdgeSlotRegistry.virtualMonitorDockSlot
            orbTopYPx = PhoneOverlayGeometry.resolveNonOverlappingEdgeTopY(
                desiredTopY = currentTopY,
                ownHeight = dp(ORB_SIZE_DP),
                safeTop = metrics.safeTop,
                safeBottom = metrics.safeBottom,
                screenHeight = metrics.height,
                marginPx = dp(ORB_MARGIN_DP),
                otherSide = otherSlot?.side,
                ownSide = orbSide,
                otherTopY = otherSlot?.topY,
                otherHeight = otherSlot?.heightPx ?: 0,
                minGapPx = dp(10f)
            )
            savePlacement()
        }
        morphToForm(PhoneOverlayGeometry.HudForm.ORB)
    }

    private fun morphToForm(targetForm: PhoneOverlayGeometry.HudForm) {
        if (hudForm == targetForm && hudAttached) return
        val prevForm = hudForm
        hudForm = targetForm
        cancelCardAutoCollapse()
        cancelOrbTuckTimer()

        val surface = hudRootSurface ?: return
        val lp = hudLayoutParams ?: return
        val wm = hudWindowManager ?: return
        val metrics = readScreenMetrics(wm)

        if (targetForm == PhoneOverlayGeometry.HudForm.ORB) {
            orbTucked = false
            updateEdgeOrbRegistry()
            scheduleOrbIdleTuck()
        } else {
            orbTucked = false
            LiquidGlassOverlayKit.EdgeSlotRegistry.phoneControlOrbSlot = null
            surface.alpha = 1f
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                surface.systemGestureExclusionRects = emptyList()
            }
            if (targetForm == PhoneOverlayGeometry.HudForm.CARD) {
                resetCardAutoCollapseTimer()
            }
        }

        // Convert Gravity smoothly when crossing between TOP-anchored Orb and BOTTOM-anchored Capsule/Card
        lp.flags = baseHudWindowFlags()
        applyFormVisibilityImmediate(targetForm)
        refreshHudControlsState()
        computeAndApplyHudLayoutParams(lp, metrics, forceExactWidth = prevForm == PhoneOverlayGeometry.HudForm.ORB || targetForm == PhoneOverlayGeometry.HudForm.CARD)
        applyHudWindowLayout(lp)
        updateOrbSystemGestureExclusion(surface)

        // Subtle tactile scale spring on morph
        surface.scaleX = if (targetForm == PhoneOverlayGeometry.HudForm.ORB) 1.12f else 0.94f
        surface.scaleY = if (targetForm == PhoneOverlayGeometry.HudForm.ORB) 1.12f else 0.94f
        surface.animate()
            .scaleX(1f)
            .scaleY(1f)
            .alpha(if (targetForm == PhoneOverlayGeometry.HudForm.ORB && orbTucked) 0.74f else 1f)
            .setDuration(200L)
            .setInterpolator(DecelerateInterpolator(1.6f))
            .start()
    }

    private fun applyFormVisibilityImmediate(form: PhoneOverlayGeometry.HudForm) {
        when (form) {
            PhoneOverlayGeometry.HudForm.CAPSULE -> {
                hudContentColumn?.visibility = View.VISIBLE
                cardExpandedSection?.visibility = View.GONE
                capsuleRow?.visibility = View.VISIBLE
                inputDockRow?.visibility = View.GONE
                orbMedallion?.visibility = View.GONE
                applyHudCornerRadius(dpF(CAPSULE_RADIUS_DP))
            }
            PhoneOverlayGeometry.HudForm.CARD -> {
                // Hide capsuleRow in CARD form so the expanded panel renders ONE single clean
                // Apple iOS 27 Top Header Bar with ONLY ONE collapse button at top-right!
                hudContentColumn?.visibility = View.VISIBLE
                cardExpandedSection?.visibility = View.VISIBLE
                capsuleRow?.visibility = View.GONE
                inputDockRow?.visibility = View.GONE
                orbMedallion?.visibility = View.GONE
                applyHudCornerRadius(dpF(CARD_RADIUS_DP))
            }
            PhoneOverlayGeometry.HudForm.INPUT -> {
                hudContentColumn?.visibility = View.VISIBLE
                cardExpandedSection?.visibility = View.GONE
                capsuleRow?.visibility = View.GONE
                inputDockRow?.visibility = View.VISIBLE
                orbMedallion?.visibility = View.GONE
                applyHudCornerRadius(dpF(INPUT_DOCK_RADIUS_DP))
            }
            PhoneOverlayGeometry.HudForm.ORB -> {
                hudContentColumn?.visibility = View.GONE
                orbMedallion?.visibility = View.VISIBLE
                applyHudCornerRadius(dpF(ORB_SIZE_DP / 2f))
            }
        }
    }

    private fun refreshHudControlsState() {
        val snap = takeoverState.snapshot()
        val paused = SafetyGate.isPaused() || snap.isUserInControl
        val takeoverNeeded = snap.isAiTakeoverNeeded || handoffPromptActive
        val inputOpen = inputController.isInputOpen
        val feedback = supplementFeedbackText
        val tone = when {
            activeStatusTone == LiquidGlassOverlayKit.StatusTone.COMPLETED -> LiquidGlassOverlayKit.StatusTone.COMPLETED
            activeStatusTone == LiquidGlassOverlayKit.StatusTone.STOPPED -> LiquidGlassOverlayKit.StatusTone.STOPPED
            !feedback.isNullOrBlank() -> LiquidGlassOverlayKit.StatusTone.COMPLETED
            inputOpen -> LiquidGlassOverlayKit.StatusTone.PAUSED
            takeoverNeeded || confirmPromptActive -> LiquidGlassOverlayKit.StatusTone.WAITING
            paused -> LiquidGlassOverlayKit.StatusTone.PAUSED
            else -> LiquidGlassOverlayKit.StatusTone.ACTIVE
        }

        hudRootSurface?.auraTone = tone
        capsuleMedallion?.tone = tone
        cardHeaderMedallion?.tone = tone
        orbMedallion?.tone = tone

        val displayAction = when {
            !feedback.isNullOrBlank() -> feedback
            confirmPromptActive -> "等待在下方确认…"
            takeoverNeeded -> "请接管 · 完成后点交还"
            paused -> "已暂停 · 由你接管操作"
            else -> activeActionLabel
        }
        capsuleActionText?.text = displayAction
        capsuleActionText?.setTextColor(
            when {
                !feedback.isNullOrBlank() -> palette.emerald
                takeoverNeeded -> palette.amber
                paused -> palette.amber
                else -> palette.inkPrimary
            }
        )

        val terminalState = activeStatusTone == LiquidGlassOverlayKit.StatusTone.COMPLETED ||
            activeStatusTone == LiquidGlassOverlayKit.StatusTone.STOPPED
        val showHandBack = !terminalState && (paused || takeoverNeeded)
        capsulePauseBtn?.visibility = if (!terminalState && !showHandBack) View.VISIBLE else View.GONE
        capsuleHandBackPill?.visibility = if (showHandBack) View.VISIBLE else View.GONE
        capsuleKeyboardBtn?.visibility = if (terminalState) View.GONE else View.VISIBLE
        capsuleKeyboardBtn?.isHighlighted = inputOpen

        if (hudForm == PhoneOverlayGeometry.HudForm.CARD) {
            val liveStepCount = max(1, max(stepCounter, stepTimeline.activeStepNumber()))
            cardAppTitleText?.text = when {
                takeoverNeeded -> "需要你接管"
                paused -> "已暂停 · 由你接管"
                activeStatusTone == LiquidGlassOverlayKit.StatusTone.COMPLETED -> "操控已完成"
                activeStatusTone == LiquidGlassOverlayKit.StatusTone.STOPPED -> "操控已停止"
                else -> "操作手机中"
            }
            cardStepSubtitleText?.text = if (activeAppLabel.isNotBlank()) {
                "步骤 $liveStepCount · $activeAppLabel"
            } else {
                "步骤 $liveStepCount"
            }

            // Conditional warm-gold Takeover Alert Banner
            if (takeoverNeeded || paused) {
                cardTakeoverBanner?.visibility = View.VISIBLE
                cardTakeoverTitleText?.text = if (takeoverNeeded) "需要你接管操作" else "已暂停 · 由你接管"
                cardTakeoverReasonText?.text = snap.reason?.takeIf { it.isNotBlank() }
                    ?: if (takeoverNeeded) "遇到验证或授权步骤，请手动完成后交还 AI" else "自动触控已暂停，你可以自由操作手机"
                cardTakeoverHintText?.text = "已暂停自动触控与截屏，请直接在下方操作手机"
                cardSupplementHintText?.text = "可附带一句说明交还 AI…"
                cardOperatingActionsRow?.visibility = View.GONE
                cardTakeoverActionsCol?.visibility = View.VISIBLE
            } else {
                cardTakeoverBanner?.visibility = View.GONE
                cardSupplementHintText?.text = "随时补充一句要求或纠正下一步…"
                cardOperatingActionsRow?.visibility = View.VISIBLE
                cardTakeoverActionsCol?.visibility = View.GONE
            }
            rebuildTimelineRows()
        }
    }

    private fun rebuildTimelineRows() {
        val container = cardTimelineContainer ?: return
        val ctx = container.context
        container.removeAllViews()
        val entries = stepTimeline.entries().ifEmpty {
            listOf(
                PhoneControlStepTimeline.StepEntry(
                    id = 1,
                    stepNumber = max(1, stepCounter),
                    kind = PhoneControlStepTimeline.StepKind.RUNNING,
                    title = activeActionLabel,
                    detail = activeAppLabel.takeIf { it.isNotBlank() }?.let { "当前页面 · $it" },
                    startedAtMs = SystemClock.uptimeMillis(),
                    durationMs = null
                )
            )
        }

        entries.forEachIndexed { idx, entry ->
            val isRunning = entry.kind == PhoneControlStepTimeline.StepKind.RUNNING
            val isSupplement = entry.kind == PhoneControlStepTimeline.StepKind.USER_SUPPLEMENT
            val isTakeover = entry.kind == PhoneControlStepTimeline.StepKind.TAKEOVER_NEEDED
            val isError = entry.kind == PhoneControlStepTimeline.StepKind.ERROR
            val isLast = idx == entries.lastIndex

            val rowWrapper = LinearLayout(ctx).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.TOP
                layoutParams = LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT,
                    LinearLayout.LayoutParams.WRAP_CONTENT
                ).apply {
                    bottomMargin = if (isLast) 0 else dp(6f)
                }
                if (isRunning) {
                    setPadding(dp(10f), dp(8f), dp(10f), dp(8f))
                    background = pillDrawable(
                        ColorUtils.setAlphaComponent(palette.accent, if (palette.isDark) 34 else 24),
                        ColorUtils.setAlphaComponent(palette.accent, if (palette.isDark) 105 else 82),
                        dpF(14f)
                    )
                } else if (isSupplement || isTakeover) {
                    setPadding(dp(10f), dp(7f), dp(10f), dp(7f))
                    background = pillDrawable(
                        ColorUtils.setAlphaComponent(palette.amber, if (palette.isDark) 32 else 22),
                        ColorUtils.setAlphaComponent(palette.amber, if (palette.isDark) 96 else 72),
                        dpF(14f)
                    )
                } else {
                    setPadding(dp(6f), dp(4.5f), dp(6f), dp(4.5f))
                }
            }

            // Left timeline indicator badge using precision SF Symbols glyphs
            val badgeSize = dp(20f)
            val badgeContainer = FrameLayout(ctx).apply {
                layoutParams = LinearLayout.LayoutParams(badgeSize, badgeSize).apply {
                    topMargin = dp(1f)
                    marginEnd = dp(9f)
                }
            }
            val (badgeGlyph, badgeTint) = when (entry.kind) {
                PhoneControlStepTimeline.StepKind.COMPLETED ->
                    LiquidGlassOverlayKit.Glyph.CHECK to palette.emerald
                PhoneControlStepTimeline.StepKind.RUNNING ->
                    LiquidGlassOverlayKit.Glyph.HAND_BACK_AI to palette.accent
                PhoneControlStepTimeline.StepKind.USER_SUPPLEMENT ->
                    LiquidGlassOverlayKit.Glyph.KEYBOARD to palette.amber
                PhoneControlStepTimeline.StepKind.TAKEOVER_NEEDED ->
                    LiquidGlassOverlayKit.Glyph.TAKEOVER_HAND to palette.amber
                PhoneControlStepTimeline.StepKind.ERROR ->
                    LiquidGlassOverlayKit.Glyph.STOP to palette.rose
            }
            badgeContainer.background = GradientDrawable().apply {
                shape = GradientDrawable.OVAL
                setColor(ColorUtils.setAlphaComponent(badgeTint, if (palette.isDark) 44 else 28))
                setStroke(max(1, dp(0.75f)), ColorUtils.setAlphaComponent(badgeTint, 125))
            }
            val sfIcon = LiquidGlassOverlayKit.SfGlyphView(
                context = ctx,
                glyph = badgeGlyph,
                tintColor = badgeTint,
                strokeWidthDp = 1.6f
            ).apply {
                layoutParams = FrameLayout.LayoutParams(dp(12f), dp(12f), Gravity.CENTER)
            }
            badgeContainer.addView(sfIcon)
            rowWrapper.addView(badgeContainer)

            // Center text column (Title + optional reasoning/target detail)
            val textCol = LinearLayout(ctx).apply {
                orientation = LinearLayout.VERTICAL
                layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
            }

            val titleRow = LinearLayout(ctx).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
            }

            val titleTv = TextView(ctx).apply {
                layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
                text = when (entry.kind) {
                    PhoneControlStepTimeline.StepKind.USER_SUPPLEMENT -> "你的补充"
                    PhoneControlStepTimeline.StepKind.TAKEOVER_NEEDED -> "等待人工接管"
                    else -> "${entry.stepNumber}. ${entry.title}"
                }
                setTextSize(TypedValue.COMPLEX_UNIT_SP, if (isRunning || isTakeover) 12.8f else 12.0f)
                typeface = Typeface.create(
                    "sans-serif-medium",
                    if (isRunning || isSupplement || isTakeover) Typeface.BOLD else Typeface.NORMAL
                )
                maxLines = 1
                ellipsize = TextUtils.TruncateAt.END
                setTextColor(
                    when {
                        isRunning -> palette.inkPrimary
                        isSupplement || isTakeover -> palette.amber
                        isError -> palette.rose
                        else -> palette.inkPrimary
                    }
                )
            }
            titleRow.addView(titleTv)

            val metaLabel = when (entry.kind) {
                PhoneControlStepTimeline.StepKind.USER_SUPPLEMENT -> "已插话"
                PhoneControlStepTimeline.StepKind.TAKEOVER_NEEDED -> "待接管"
                PhoneControlStepTimeline.StepKind.ERROR -> "已停止"
                else -> PhoneControlStepTimeline.formatDuration(entry.durationMs)
            }
            val metaTv = TextView(ctx).apply {
                text = metaLabel
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 10.5f)
                typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
                setTextColor(
                    when {
                        isRunning -> palette.accent
                        isSupplement || isTakeover -> palette.amber
                        isError -> palette.rose
                        else -> ColorUtils.setAlphaComponent(palette.inkPrimary, if (palette.isDark) 195 else 180)
                    }
                )
                setPadding(dp(6f), 0, 0, 0)
            }
            titleRow.addView(metaTv)
            textCol.addView(titleRow)

            val detailStr = entry.detail
            if (!detailStr.isNullOrBlank()) {
                val detailTv = TextView(ctx).apply {
                    text = detailStr
                    setTextSize(TypedValue.COMPLEX_UNIT_SP, 11.2f)
                    maxLines = 2
                    ellipsize = TextUtils.TruncateAt.END
                    setTextColor(
                        ColorUtils.setAlphaComponent(
                            palette.inkPrimary,
                            when {
                                isRunning || isSupplement || isTakeover -> if (palette.isDark) 218 else 205
                                else -> if (palette.isDark) 192 else 178
                            }
                        )
                    )
                    layoutParams = LinearLayout.LayoutParams(
                        LinearLayout.LayoutParams.MATCH_PARENT,
                        LinearLayout.LayoutParams.WRAP_CONTENT
                    ).apply {
                        topMargin = dp(2f)
                    }
                }
                textCol.addView(detailTv)
            }

            rowWrapper.addView(textCol)
            container.addView(rowWrapper)
        }
    }

    private fun updateCardQuickControls() {
        val paused = SafetyGate.isPaused()
        cardPauseBtn?.let { btn ->
            btn.text = if (paused) "继续" else "暂停"
            val tint = if (paused) palette.amber else palette.inkPrimary
            btn.setTextColor(tint)
            btn.background = pillDrawable(
                if (paused) ColorUtils.setAlphaComponent(palette.amber, if (palette.isDark) 44 else 24) else palette.innerPillFill,
                if (paused) ColorUtils.setAlphaComponent(palette.amber, if (palette.isDark) 110 else 80) else palette.innerPillStroke,
                dpF(99f)
            )
        }
        val autoOn = SafetyGate.isAutoReturnEnabled()
        cardAutoReturnBtn?.let { btn ->
            btn.text = if (autoOn) "自动返回: 开" else "自动返回: 关"
            val tint = if (autoOn) palette.accent else palette.inkSecondary
            btn.setTextColor(if (autoOn) palette.accent else palette.inkSecondary)
            btn.background = pillDrawable(
                if (autoOn) ColorUtils.setAlphaComponent(tint, if (palette.isDark) 40 else 22) else palette.innerPillFill,
                if (autoOn) ColorUtils.setAlphaComponent(tint, if (palette.isDark) 105 else 76) else palette.innerPillStroke,
                dpF(99f)
            )
        }
        cardVirtualScreenBtn?.visibility =
            if (VirtualDisplayController.isActive()) View.VISIBLE else View.GONE
    }

    private fun applyPaletteToHud() {
        hudRootSurface?.palette = palette
        capsuleMedallion?.palette = palette
        cardHeaderMedallion?.palette = palette
        orbMedallion?.palette = palette
        capsulePauseBtn?.palette = palette
        capsuleKeyboardBtn?.palette = palette
        capsuleStopBtn?.palette = palette
        cardCollapseBtn?.palette = palette
        capsuleHandBackPill?.background = pillDrawable(
            palette.accent,
            ColorUtils.setAlphaComponent(Color.WHITE, 96),
            dpF(15f)
        )
        cardHandBackPrimaryBtn?.background = pillDrawable(
            palette.accent,
            ColorUtils.setAlphaComponent(Color.WHITE, 96),
            dpF(99f)
        )
        inputSendBtn?.palette = palette
        inputSendBtn?.highlightColorOverride = palette.accent
        inputCloseBtn?.palette = palette
        inputEditText?.setTextColor(palette.inkPrimary)
        inputEditText?.setHintTextColor(palette.inkTertiary)
        inputDockDot?.background = GradientDrawable().apply {
            shape = GradientDrawable.OVAL
            setColor(palette.amber)
        }
        cardAppTitleText?.setTextColor(palette.inkPrimary)
        cardStepSubtitleText?.setTextColor(
            ColorUtils.setAlphaComponent(palette.inkPrimary, if (palette.isDark) 155 else 145)
        )
        cardTakeoverBanner?.background = pillDrawable(
            ColorUtils.setAlphaComponent(palette.amber, if (palette.isDark) 42 else 30),
            ColorUtils.setAlphaComponent(palette.amber, if (palette.isDark) 128 else 96),
            dpF(16f)
        )
        cardTakeoverTitleText?.setTextColor(palette.amber)
        cardTakeoverReasonText?.setTextColor(palette.inkPrimary)
        cardTakeoverHintText?.setTextColor(
            ColorUtils.setAlphaComponent(palette.inkPrimary, if (palette.isDark) 185 else 168)
        )
        cardSupplementHintText?.setTextColor(
            ColorUtils.setAlphaComponent(palette.inkPrimary, if (palette.isDark) 190 else 170)
        )
        cardSupplementIconView?.tintColor = ColorUtils.setAlphaComponent(
            palette.inkPrimary,
            if (palette.isDark) 205 else 185
        )
        cardSupplementTriggerRow?.background = pillDrawable(
            ColorUtils.setAlphaComponent(palette.inkPrimary, if (palette.isDark) 20 else 13),
            ColorUtils.setAlphaComponent(palette.inkPrimary, if (palette.isDark) 36 else 24),
            dpF(19f)
        )
        hudLayoutParams?.let { lp ->
            LiquidGlassOverlayKit.ensureClearOverlayWindow(lp)
        }
        refreshHudControlsState()
    }

    private fun measureDesiredCapsuleWidthPx(metrics: ScreenMetrics): Int {
        val paint = capsuleActionText?.paint
        val textStr = capsuleActionText?.text?.toString().orEmpty().ifBlank { activeActionLabel }
        val textW = paint?.measureText(textStr)?.roundToInt() ?: dp(96f)
        val terminal = activeStatusTone == LiquidGlassOverlayKit.StatusTone.COMPLETED ||
            activeStatusTone == LiquidGlassOverlayKit.StatusTone.STOPPED
        val inTakeoverOrPaused = !terminal &&
            (takeoverState.snapshot().isUserInControl || SafetyGate.isPaused() || handoffPromptActive)
        val controlsW = when {
            terminal -> dp(64f)
            inTakeoverOrPaused -> dp(182f) // Left icon + "交还 AI" primary pill + Supplement disc
            else -> dp(142f) // Left icon + Pause disc + Supplement disc
        }
        val maxW = min(dp(374f), (metrics.width - dp(18f)).coerceAtLeast(dp(208f)))
        return (textW + controlsW).coerceIn(dp(208f), maxW)
    }

    private fun computeAndApplyHudLayoutParams(
        lp: WindowManager.LayoutParams,
        metrics: ScreenMetrics,
        forceExactWidth: Boolean = false
    ) {
        when (hudForm) {
            PhoneOverlayGeometry.HudForm.ORB -> {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    lp.fitInsetsTypes = 0
                }
                val orbPx = dp(ORB_SIZE_DP)
                lp.gravity = Gravity.TOP or Gravity.START
                lp.width = orbPx
                lp.height = orbPx
                val defaultTopY = (metrics.safeTop + dp(24f)).coerceAtLeast(metrics.safeTop + dp(ORB_MARGIN_DP))
                val baseTop = if (orbTopYPx > 0) orbTopYPx else defaultTopY
                val otherSlot = LiquidGlassOverlayKit.EdgeSlotRegistry.virtualMonitorDockSlot
                val resolvedTop = PhoneOverlayGeometry.resolveNonOverlappingEdgeTopY(
                    desiredTopY = baseTop,
                    ownHeight = orbPx,
                    safeTop = metrics.safeTop,
                    safeBottom = metrics.safeBottom,
                    screenHeight = metrics.height,
                    marginPx = dp(ORB_MARGIN_DP),
                    otherSide = otherSlot?.side,
                    ownSide = orbSide,
                    otherTopY = otherSlot?.topY,
                    otherHeight = otherSlot?.heightPx ?: 0,
                    minGapPx = dp(10f)
                )
                orbTopYPx = resolvedTop
                lp.x = PhoneOverlayGeometry.resolveOrbX(
                    side = orbSide,
                    screenWidth = metrics.width,
                    orbSizePx = orbPx,
                    edgeMarginPx = dp(ORB_MARGIN_DP),
                    tucked = orbTucked
                )
                lp.y = resolvedTop
                updateEdgeOrbRegistry()
                publishHudBoundsFromParams(lp, metrics, orbPx, orbPx)
            }
            PhoneOverlayGeometry.HudForm.INPUT -> {
                // Single-line compact liquid glass bar pinned flush above the soft keyboard.
                // On Android 11+ (API 30+), explicitly include WindowInsets.Type.ime() in fitInsetsTypes
                // so WindowManager lifts this Gravity.BOTTOM dock cleanly 10dp above the IME with ZERO scrim!
                val dockW = min(dp(376f), (metrics.width - dp(22f)).coerceAtLeast(dp(260f)))
                lp.gravity = Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL
                lp.width = dockW
                lp.height = WindowManager.LayoutParams.WRAP_CONTENT
                lp.x = 0
                lp.y = dp(10f)
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    lp.fitInsetsTypes = WindowInsets.Type.statusBars() or
                        WindowInsets.Type.navigationBars() or
                        WindowInsets.Type.ime()
                    lp.isFitInsetsIgnoringVisibility = false
                }
                val approxH = dp(INPUT_DOCK_MIN_HEIGHT_DP)
                val left = ((metrics.width - dockW) / 2).coerceAtLeast(0)
                val top = (metrics.height - lp.y - approxH).coerceAtLeast(metrics.safeTop)
                hudScreenBoundsRef.set(Rect(left, top, left + dockW, top + approxH))
            }
            PhoneOverlayGeometry.HudForm.CAPSULE, PhoneOverlayGeometry.HudForm.CARD -> {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    lp.fitInsetsTypes = 0
                }
                lp.gravity = Gravity.TOP or Gravity.START
                val cardW = min(dp(372f), (metrics.width - dp(28f)).coerceAtLeast(dp(260f)))
                val targetW = if (hudForm == PhoneOverlayGeometry.HudForm.CARD) {
                    cardW
                } else {
                    val rawDesired = measureDesiredCapsuleWidthPx(metrics)
                    widthStabilizer?.update(rawDesired, SystemClock.uptimeMillis(), forceExact = forceExactWidth)
                        ?: rawDesired
                }
                val approxCardH = if (hudForm == PhoneOverlayGeometry.HudForm.CARD) {
                    measureCardHeightPx(targetW)
                } else {
                    dp(CAPSULE_HEIGHT_DP)
                }
                lp.width = targetW
                lp.height = if (hudForm == PhoneOverlayGeometry.HudForm.CARD) {
                    WindowManager.LayoutParams.WRAP_CONTENT
                } else {
                    dp(CAPSULE_HEIGHT_DP)
                }

                val imeTop = detectActiveImeTopY(metrics.height).also { lastKnownImeTopY = it }
                val box = PhoneOverlayGeometry.resolveTopAnchoredBox(
                    screenWidth = metrics.width,
                    screenHeight = metrics.height,
                    safeTop = metrics.safeTop,
                    safeBottom = metrics.safeBottom,
                    boxWidth = targetW,
                    boxHeight = approxCardH,
                    marginPx = dp(TOP_DOCK_MARGIN_DP),
                    anchor = capsuleAnchor,
                    preferredYFraction = capsuleTopYFraction,
                    imeTopY = imeTop,
                    confirmCardTopY = confirmTopYOnScreen,
                    obstacleGapPx = dp(10f)
                )
                lp.x = box.x
                lp.y = box.topY
                publishHudBoundsFromParams(lp, metrics, targetW, approxCardH)
            }
        }
    }

    private fun measureCardHeightPx(cardWidthPx: Int): Int {
        val surface = hudRootSurface ?: return dp(216f)
        return runCatching {
            val wSpec = View.MeasureSpec.makeMeasureSpec(cardWidthPx, View.MeasureSpec.EXACTLY)
            val hSpec = View.MeasureSpec.makeMeasureSpec(0, View.MeasureSpec.UNSPECIFIED)
            surface.measure(wSpec, hSpec)
            surface.measuredHeight.coerceAtLeast(dp(168f))
        }.getOrDefault(dp(216f))
    }

    private fun relayoutHudWindow(animate: Boolean) {
        val wm = hudWindowManager ?: return
        val surface = hudRootSurface ?: return
        val lp = hudLayoutParams ?: return
        val metrics = readScreenMetrics(wm)

        val startX = lp.x
        val startY = lp.y
        val startW = lp.width
        val startGravity = lp.gravity

        computeAndApplyHudLayoutParams(lp, metrics, forceExactWidth = false)
        val endX = lp.x
        val endY = lp.y
        val endW = lp.width

        if (!animate || startGravity != lp.gravity || (startX == endX && startY == endY && startW == endW)) {
            hudPositionAnimator?.cancel()
            applyHudWindowLayout(lp)
            updateOrbSystemGestureExclusion(surface)
            return
        }

        hudPositionAnimator?.cancel()
        val anim = ValueAnimator.ofFloat(0f, 1f).apply {
            duration = 210L
            interpolator = DecelerateInterpolator(1.75f)
            addUpdateListener { va ->
                if (!hudAttached || hudRootSurface !== surface) return@addUpdateListener
                val f = va.animatedFraction
                lp.x = (startX + (endX - startX) * f).roundToInt()
                lp.y = (startY + (endY - startY) * f).roundToInt()
                if (startW > 0 && endW > 0 && startW != endW) {
                    lp.width = (startW + (endW - startW) * f).roundToInt()
                }
                applyHudWindowLayout(lp)
            }
            addListener(object : AnimatorListenerAdapter() {
                override fun onAnimationEnd(animation: Animator) {
                    if (!hudAttached || hudRootSurface !== surface) return
                    lp.x = endX
                    lp.y = endY
                    lp.width = endW
                    applyHudWindowLayout(lp)
                    updateOrbSystemGestureExclusion(surface)
                }
            })
        }
        hudPositionAnimator = anim
        anim.start()
    }

    private fun publishHudBoundsFromParams(
        lp: WindowManager.LayoutParams,
        metrics: ScreenMetrics,
        boxW: Int,
        boxH: Int
    ) {
        val w = max(boxW, dp(ORB_SIZE_DP))
        val h = max(boxH, dp(ORB_SIZE_DP))
        val left = lp.x
        val top = if ((lp.gravity and Gravity.VERTICAL_GRAVITY_MASK) == Gravity.BOTTOM) {
            metrics.height - lp.y - h
        } else {
            lp.y
        }
        hudScreenBoundsRef.set(Rect(left, top, left + w, top + h))
    }

    private fun updateEdgeOrbRegistry() {
        if (hudAttached && hudForm == PhoneOverlayGeometry.HudForm.ORB && orbTopYPx > 0) {
            LiquidGlassOverlayKit.EdgeSlotRegistry.phoneControlOrbSlot =
                LiquidGlassOverlayKit.EdgeSlotRegistry.Slot(orbSide, orbTopYPx, dp(ORB_SIZE_DP))
        } else {
            LiquidGlassOverlayKit.EdgeSlotRegistry.phoneControlOrbSlot = null
        }
    }

    private fun updateOrbSystemGestureExclusion(surface: View) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            runCatching {
                if (hudForm == PhoneOverlayGeometry.HudForm.ORB) {
                    val s = dp(ORB_SIZE_DP + 12f)
                    surface.systemGestureExclusionRects = listOf(Rect(0, 0, s, s))
                } else {
                    surface.systemGestureExclusionRects = emptyList()
                }
            }
        }
    }

    // -------------------------------------------------------------------------
    // Timers: Card Auto-Collapse, Orb Idle Half-Tuck, & Live IME Dodging
    // -------------------------------------------------------------------------

    private fun resetCardAutoCollapseTimer() {
        cancelCardAutoCollapse()
        if (hudForm != PhoneOverlayGeometry.HudForm.CARD) return
        val task = Runnable {
            if (hudAttached && hudForm == PhoneOverlayGeometry.HudForm.CARD) {
                morphToForm(PhoneOverlayGeometry.HudForm.CAPSULE)
            }
        }
        cardAutoCollapseRunnable = task
        mainHandler.postDelayed(task, CARD_AUTO_COLLAPSE_MS)
    }

    private fun cancelCardAutoCollapse() {
        cardAutoCollapseRunnable?.let { mainHandler.removeCallbacks(it) }
        cardAutoCollapseRunnable = null
    }

    private fun scheduleOrbIdleTuck() {
        cancelOrbTuckTimer()
        if (hudForm != PhoneOverlayGeometry.HudForm.ORB) return
        val task = Runnable {
            if (hudAttached && hudForm == PhoneOverlayGeometry.HudForm.ORB && !orbTucked && !holdToStop.isArmed) {
                orbTucked = true
                hudRootSurface?.animate()?.alpha(0.74f)?.setDuration(240L)?.start()
                relayoutHudWindow(animate = true)
            }
        }
        orbTuckRunnable = task
        mainHandler.postDelayed(task, ORB_IDLE_TUCK_DELAY_MS)
    }

    private fun wakeOrbIfTucked() {
        if (hudForm != PhoneOverlayGeometry.HudForm.ORB) return
        cancelOrbTuckTimer()
        if (orbTucked) {
            orbTucked = false
            hudRootSurface?.animate()?.alpha(1f)?.setDuration(180L)?.start()
            relayoutHudWindow(animate = true)
        }
        scheduleOrbIdleTuck()
    }

    private fun cancelOrbTuckTimer() {
        orbTuckRunnable?.let { mainHandler.removeCallbacks(it) }
        orbTuckRunnable = null
    }

    private fun cancelCompletionTimer() {
        completionHideRunnable?.let { mainHandler.removeCallbacks(it) }
        completionHideRunnable = null
    }

    private fun startImeWatcher() {
        if (imeWatchRunnable != null) return
        val task = object : Runnable {
            override fun run() {
                if (!hudAttached || !hudSessionActive) {
                    imeWatchRunnable = null
                    return
                }
                if (hudForm != PhoneOverlayGeometry.HudForm.ORB && hudForm != PhoneOverlayGeometry.HudForm.INPUT) {
                    val metrics = readScreenMetrics()
                    val currentImeTop = detectActiveImeTopY(metrics.height)
                    if (currentImeTop != lastKnownImeTopY) {
                        lastKnownImeTopY = currentImeTop
                        relayoutHudWindow(animate = true)
                    }
                }
                mainHandler.postDelayed(this, 380L)
            }
        }
        imeWatchRunnable = task
        mainHandler.postDelayed(task, 380L)
    }

    private fun stopImeWatcher() {
        imeWatchRunnable?.let { mainHandler.removeCallbacks(it) }
        imeWatchRunnable = null
        lastKnownImeTopY = null
    }

    private fun ensurePulseLoopRunning() {
        pulseLoopGate.start(hudAttached && !hiddenForScreenshot)
        pulseChoreographerActive = pulseLoopGate.isRunning
    }

    private fun stopPulseLoopRunning() {
        pulseLoopGate.stop()
        pulseChoreographerActive = false
    }

    private fun animateAndRemoveHudWindow() {
        val surface = hudRootSurface ?: run {
            removeHudWindowImmediate()
            return
        }
        surface.animate()
            .alpha(0f)
            .scaleX(0.88f)
            .scaleY(0.88f)
            .setDuration(180L)
            .withEndAction {
                if (!hudSessionActive) {
                    removeHudWindowImmediate()
                }
            }
            .start()
    }

    private fun removeHudWindowImmediate() {
        stopPulseLoopRunning()
        dismissSupplementInputOnMain(FloatingCapsuleInputController.DismissReason.HIDE_OR_DESTROY)
        supplementFeedbackClearRunnable?.let { mainHandler.removeCallbacks(it) }
        supplementFeedbackClearRunnable = null
        supplementFeedbackText = null
        hudPositionAnimator?.cancel()
        hudPositionAnimator = null
        stopHoldStopProgressTicker(hudRootSurface)
        val wm = hudWindowManager
        val dlg = hudDialog
        val v = hudRootSurface
        hudAttached = false
        hiddenForGesture = false
        hudWindowManager = null
        hudDialog = null
        hudWindowBgDrawable = null
        hudHardwareBlurActive = false
        hudLayoutParams = null
        hudRootSurface = null
        hudContentColumn = null
        cardExpandedSection = null
        cardPauseBtn = null
        capsuleRow = null
        capsuleMedallion = null
        capsuleCenterBox = null
        capsuleActionText = null
        capsuleChevronView = null
        capsuleKeyboardBtn = null
        capsuleStopBtn = null
        inputDockRow = null
        inputDockDot = null
        inputEditText = null
        inputSendBtn = null
        inputCloseBtn = null
        orbMedallion = null
        hudScreenBoundsRef.set(null)
        LiquidGlassOverlayKit.EdgeSlotRegistry.phoneControlOrbSlot = null
        if (dlg != null) {
            v?.animate()?.cancel()
            runCatching { dlg.dismiss() }
        } else if (wm != null && v != null) {
            v.animate().cancel()
            runCatching { wm.removeViewImmediate(v) }.recoverCatching { wm.removeView(v) }
        }
    }

    // -------------------------------------------------------------------------
    // Harmonized Liquid Glass Bottom Confirmation Card (`confirm`)
    // -------------------------------------------------------------------------

    fun confirm(
        title: String,
        actionSummary: String,
        appLabel: String?,
        riskBadge: String?,
        allowTurnOption: Boolean,
        timeoutMs: Long = 35_000L
    ): ConfirmDecision {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            return ConfirmDecision.UNAVAILABLE
        }
        val decisionRef = AtomicReference(ConfirmDecision.TIMEOUT)
        val latch = CountDownLatch(1)
        val mounted = AtomicBoolean(false)
        val mountLatch = CountDownLatch(1)

        mainHandler.post {
            val host = resolveOverlayHost()
            if (host == null) {
                decisionRef.set(ConfirmDecision.UNAVAILABLE)
                mountLatch.countDown()
                latch.countDown()
                return@post
            }
            removeConfirmWindowImmediate()
            palette = LiquidGlassOverlayKit.readPalette(appContext)
            confirmPromptActive = true

            // Collapse expanded Control Card so it doesn't crowd the Confirmation Card, and glide Capsule above it!
            if (hudAttached && hudForm == PhoneOverlayGeometry.HudForm.CARD) {
                morphToForm(PhoneOverlayGeometry.HudForm.CAPSULE)
            }

            val armedAtMs = SystemClock.uptimeMillis() + PROMPT_ARM_DELAY_MS
            fun complete(decision: ConfirmDecision) {
                if (decision == ConfirmDecision.ALLOW_ONCE || decision == ConfirmDecision.ALLOW_TURN) {
                    if (SystemClock.uptimeMillis() < armedAtMs) return
                }
                if (decision == ConfirmDecision.STOP) {
                    MainHudPauseGeneration.shared.transition {
                        SafetyGate.triggerEmergencyStop()
                    }
                }
                removeConfirmWindowImmediate()
                if (hudAttached) {
                    refreshHudControlsState()
                    relayoutHudWindow(animate = true)
                }
                if (decisionRef.compareAndSet(ConfirmDecision.TIMEOUT, decision) || latch.count > 0) {
                    decisionRef.set(decision)
                    latch.countDown()
                }
            }

            val metrics = readScreenMetrics(host.wm)
            val cardWidth = min(dp(364f), (metrics.width - dp(24f)).coerceAtLeast(dp(260f)))
            val card = LiquidGlassOverlayKit.LiquidGlassSurfaceView(
                context = host.context,
                palette = palette,
                cornerRadiusPx = dpF(26f)
            ).apply {
                auraTone = LiquidGlassOverlayKit.StatusTone.WAITING
                auraStrength = 1.0f
                elevation = dpF(14f)
            }

            val body = LinearLayout(host.context).apply {
                orientation = LinearLayout.VERTICAL
                setPadding(dp(18f), dp(16f), dp(18f), dp(16f))
            }

            // Badge Row: Risk Pill + Target App + Countdown
            val badgeRow = LinearLayout(host.context).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
            }
            val cleanRisk = riskBadge.orEmpty()
            val isHighRisk = cleanRisk.contains("高") || cleanRisk.contains("敏感") || cleanRisk.contains("特权")
            val badgeColor = if (isHighRisk) palette.amber else palette.violet
            val badgeTv = TextView(host.context).apply {
                text = cleanRisk.ifBlank { "安全确认" }
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 11f)
                typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
                setTextColor(badgeColor)
                setPadding(dp(9f), dp(3.5f), dp(9f), dp(3.5f))
                background = pillDrawable(
                    ColorUtils.setAlphaComponent(badgeColor, if (palette.isDark) 48 else 28),
                    ColorUtils.setAlphaComponent(badgeColor, if (palette.isDark) 122 else 88),
                    dpF(99f)
                )
            }
            badgeRow.addView(badgeTv)

            if (!appLabel.isNullOrBlank()) {
                val appTv = TextView(host.context).apply {
                    text = " · ${appLabel.trim()}"
                    setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
                    typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
                    setTextColor(palette.inkSecondary)
                    maxLines = 1
                    ellipsize = TextUtils.TruncateAt.END
                    layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
                }
                badgeRow.addView(appTv)
            } else {
                badgeRow.addView(View(host.context).apply {
                    layoutParams = LinearLayout.LayoutParams(0, 1, 1f)
                })
            }

            val countdownTv = TextView(host.context).apply {
                text = "${(timeoutMs / 1000L).coerceAtLeast(1L)}s"
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 11.5f)
                typeface = Typeface.MONOSPACE
                setTextColor(palette.inkTertiary)
            }
            badgeRow.addView(countdownTv)
            body.addView(badgeRow)

            // Title
            val titleTv = TextView(host.context).apply {
                text = title
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 15.5f)
                typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
                setTextColor(palette.inkPrimary)
                layoutParams = LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT,
                    LinearLayout.LayoutParams.WRAP_CONTENT
                ).apply { topMargin = dp(10f) }
            }
            body.addView(titleTv)

            // Action Summary Box
            val summaryTv = TextView(host.context).apply {
                text = actionSummary
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 13.5f)
                setLineSpacing(dpF(2f), 1.08f)
                setTextColor(palette.inkSecondary)
                maxLines = 4
                ellipsize = TextUtils.TruncateAt.END
                setPadding(dp(12f), dp(10f), dp(12f), dp(10f))
                background = pillDrawable(palette.innerPillFill, palette.innerPillStroke, dpF(14f))
                layoutParams = LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT,
                    LinearLayout.LayoutParams.WRAP_CONTENT
                ).apply { topMargin = dp(10f) }
            }
            body.addView(summaryTv)

            // Concentric Primary Action Row (`允许本次` + optional `本轮免确认`)
            val primaryRow = LinearLayout(host.context).apply {
                orientation = LinearLayout.HORIZONTAL
                layoutParams = LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT,
                    LinearLayout.LayoutParams.WRAP_CONTENT
                ).apply { topMargin = dp(14f) }
            }

            val allowOnceBtn = buildSecuredActionButton(
                ctx = host.context,
                label = "允许本次",
                fillColor = palette.accent,
                strokeColor = ColorUtils.setAlphaComponent(Color.WHITE, 90),
                textColor = Color.WHITE
            ) {
                LiquidGlassOverlayKit.performTickHaptic(it)
                complete(ConfirmDecision.ALLOW_ONCE)
            }.apply {
                layoutParams = LinearLayout.LayoutParams(0, dp(42f), 1f)
            }
            primaryRow.addView(allowOnceBtn)

            if (allowTurnOption) {
                val allowTurnBtn = buildSecuredActionButton(
                    ctx = host.context,
                    label = "本轮自动允许",
                    fillColor = ColorUtils.setAlphaComponent(palette.accent, if (palette.isDark) 48 else 28),
                    strokeColor = ColorUtils.setAlphaComponent(palette.accent, if (palette.isDark) 135 else 95),
                    textColor = palette.accent
                ) {
                    LiquidGlassOverlayKit.performTickHaptic(it)
                    complete(ConfirmDecision.ALLOW_TURN)
                }.apply {
                    layoutParams = LinearLayout.LayoutParams(0, dp(42f), 1f).apply {
                        marginStart = dp(8f)
                    }
                }
                primaryRow.addView(allowTurnBtn)
            }
            body.addView(primaryRow)

            // Secondary Action Row (`拒绝此步` + `急停任务`)
            val secondaryRow = LinearLayout(host.context).apply {
                orientation = LinearLayout.HORIZONTAL
                layoutParams = LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT,
                    LinearLayout.LayoutParams.WRAP_CONTENT
                ).apply { topMargin = dp(8f) }
            }

            val denyBtn = buildSecuredActionButton(
                ctx = host.context,
                label = "拒绝此步",
                fillColor = palette.innerPillFill,
                strokeColor = palette.innerPillStroke,
                textColor = palette.inkSecondary
            ) {
                LiquidGlassOverlayKit.performTickHaptic(it)
                complete(ConfirmDecision.DENY)
            }.apply {
                layoutParams = LinearLayout.LayoutParams(0, dp(38f), 1f)
            }
            secondaryRow.addView(denyBtn)

            val stopBtn = buildSecuredActionButton(
                ctx = host.context,
                label = "急停任务",
                fillColor = ColorUtils.setAlphaComponent(palette.rose, if (palette.isDark) 44 else 26),
                strokeColor = ColorUtils.setAlphaComponent(palette.rose, if (palette.isDark) 120 else 86),
                textColor = palette.rose
            ) {
                LiquidGlassOverlayKit.performTickHaptic(it, heavy = true)
                complete(ConfirmDecision.STOP)
            }.apply {
                layoutParams = LinearLayout.LayoutParams(0, dp(38f), 1f).apply {
                    marginStart = dp(8f)
                }
            }
            secondaryRow.addView(stopBtn)
            body.addView(secondaryRow)

            card.addView(body)

            // Measure exact height so Capsule glides cleanly 12dp above the Confirmation Card!
            card.measure(
                View.MeasureSpec.makeMeasureSpec(cardWidth, View.MeasureSpec.EXACTLY),
                View.MeasureSpec.makeMeasureSpec(0, View.MeasureSpec.UNSPECIFIED)
            )
            val cardH = card.measuredHeight.coerceAtLeast(dp(196f))
            val bottomOffset = metrics.safeBottom + dp(14f)
            val leftX = ((metrics.width - cardWidth) / 2).coerceAtLeast(dp(12f))
            val topY = (metrics.height - bottomOffset - cardH).coerceAtLeast(metrics.safeTop)

            val lp = WindowManager.LayoutParams(
                cardWidth,
                WindowManager.LayoutParams.WRAP_CONTENT,
                host.windowType,
                WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                    WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL or
                    WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
                PixelFormat.TRANSLUCENT
            ).apply {
                gravity = Gravity.BOTTOM or Gravity.START
                x = leftX
                y = bottomOffset
                LiquidGlassOverlayKit.ensureClearOverlayWindow(this)
            }

            runCatching {
                host.wm.addView(card, lp)
                confirmWindowManager = host.wm
                confirmRootView = card
                confirmLayoutParams = lp
                confirmTopYOnScreen = topY
                confirmScreenBoundsRef.set(Rect(leftX, topY, leftX + cardWidth, topY + cardH))
                mounted.set(true)

                card.alpha = 0f
                card.translationY = dpF(24f)
                card.animate().alpha(1f).translationY(0f).setDuration(210L)
                    .setInterpolator(DecelerateInterpolator(1.7f)).start()

                if (hudAttached) {
                    refreshHudControlsState()
                    relayoutHudWindow(animate = true)
                }

                // Live 1s countdown ticker
                val deadlineMs = SystemClock.elapsedRealtime() + timeoutMs
                val ticker = object : Runnable {
                    override fun run() {
                        if (!confirmPromptActive || confirmRootView !== card) return
                        val remSec = ((deadlineMs - SystemClock.elapsedRealtime() + 999L) / 1000L).coerceAtLeast(0L)
                        countdownTv.text = "${remSec}s"
                        if (remSec > 0L) {
                            mainHandler.postDelayed(this, 500L)
                        }
                    }
                }
                mainHandler.postDelayed(ticker, 500L)
            }.onFailure {
                confirmPromptActive = false
                confirmTopYOnScreen = null
                decisionRef.set(ConfirmDecision.UNAVAILABLE)
                latch.countDown()
            }
            mountLatch.countDown()
        }

        runCatching { mountLatch.await(1_500L, TimeUnit.MILLISECONDS) }
        if (!mounted.get()) {
            return decisionRef.get()
        }
        val completed = runCatching { latch.await(timeoutMs, TimeUnit.MILLISECONDS) }.getOrDefault(false)
        if (!completed) {
            mainHandler.post {
                removeConfirmWindowImmediate()
                if (hudAttached) {
                    refreshHudControlsState()
                    relayoutHudWindow(animate = true)
                }
            }
            return ConfirmDecision.TIMEOUT
        }
        return decisionRef.get()
    }

    private fun removeConfirmWindowImmediate() {
        confirmPromptActive = false
        confirmTopYOnScreen = null
        confirmScreenBoundsRef.set(null)
        val wm = confirmWindowManager
        val v = confirmRootView
        confirmWindowManager = null
        confirmRootView = null
        confirmLayoutParams = null
        if (wm != null && v != null) {
            v.animate().cancel()
            runCatching { wm.removeViewImmediate(v) }.recoverCatching { wm.removeView(v) }
        }
    }

    // -------------------------------------------------------------------------
    // Harmonized Draggable Liquid Glass Handoff Card (`handoff`)
    // -------------------------------------------------------------------------

    @SuppressLint("ClickableViewAccessibility")
    fun handoff(
        message: String,
        appLabel: String? = null,
        timeoutMs: Long = 180_000L
    ): HandoffDecision {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            return HandoffDecision.UNAVAILABLE
        }
        val decisionRef = AtomicReference(HandoffDecision.TIMEOUT)
        val latch = CountDownLatch(1)
        val mounted = AtomicBoolean(false)
        val mountLatch = CountDownLatch(1)

        mainHandler.post {
            val host = resolveOverlayHost()
            if (host == null) {
                decisionRef.set(HandoffDecision.UNAVAILABLE)
                mountLatch.countDown()
                latch.countDown()
                return@post
            }
            removeHandoffWindowImmediate()
            if (!appLabel.isNullOrBlank()) {
                activeAppLabel = appLabel.trim()
            }
            handoffPromptActive = true
            val armedAtMs = SystemClock.uptimeMillis() + PROMPT_ARM_DELAY_MS
            val completed = AtomicBoolean(false)
            activeHandoffResolver = { decision ->
                if (decision == HandoffDecision.CONTINUE && SystemClock.uptimeMillis() < armedAtMs) {
                    // Protect against accidental tap within first 360ms of card appearance
                    mainHandler.postDelayed({
                        if (completed.compareAndSet(false, true)) {
                            decisionRef.set(decision)
                            latch.countDown()
                        }
                    }, (armedAtMs - SystemClock.uptimeMillis()).coerceAtLeast(10L))
                } else if (completed.compareAndSet(false, true)) {
                    decisionRef.set(decision)
                    latch.countDown()
                }
            }

            // Route directly into our unified Apple Liquid Glass Takeover HUD (zero duplicate legacy popup!)
            requestUserTakeover(
                reason = message,
                initiatedByAi = true,
                expandPanel = true
            )
            mounted.set(hudAttached)
            if (!hudAttached) {
                handoffPromptActive = false
                activeHandoffResolver = null
                decisionRef.set(HandoffDecision.UNAVAILABLE)
                latch.countDown()
            }
            mountLatch.countDown()
        }

        runCatching { mountLatch.await(1_500L, TimeUnit.MILLISECONDS) }
        if (!mounted.get()) return decisionRef.get()
        val ok = runCatching { latch.await(timeoutMs, TimeUnit.MILLISECONDS) }.getOrDefault(false)
        if (!ok) {
            mainHandler.post {
                handoffPromptActive = false
                activeHandoffResolver = null
                takeoverState.handBackToAi()
                emitTakeoverStateEvent()
                if (hudAttached) {
                    refreshHudControlsState()
                    updateEdgeGlowMode()
                }
            }
            return HandoffDecision.TIMEOUT
        }
        return decisionRef.get()
    }

    private fun removeHandoffWindowImmediate() {
        handoffPromptActive = false
        handoffScreenBoundsRef.set(null)
        val wm = handoffWindowManager
        val v = handoffRootView
        handoffWindowManager = null
        handoffRootView = null
        handoffLayoutParams = null
        if (wm != null && v != null) {
            v.animate().cancel()
            runCatching { wm.removeViewImmediate(v) }.recoverCatching { wm.removeView(v) }
        }
    }

    private fun buildSecuredActionButton(
        ctx: Context,
        label: String,
        fillColor: Int,
        strokeColor: Int,
        textColor: Int,
        onClick: (View) -> Unit
    ): TextView = object : TextView(ctx) {
        override fun onFilterTouchEventForSecurity(event: MotionEvent): Boolean {
            val flags = event.flags
            val obscured = (flags and MotionEvent.FLAG_WINDOW_IS_OBSCURED) != 0 ||
                (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q &&
                    (flags and MotionEvent.FLAG_WINDOW_IS_PARTIALLY_OBSCURED) != 0)
            if (obscured) return false
            return super.onFilterTouchEventForSecurity(event)
        }
    }.apply {
        text = label
        gravity = Gravity.CENTER
        setTextSize(TypedValue.COMPLEX_UNIT_SP, 13.5f)
        typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
        setTextColor(textColor)
        background = pillDrawable(fillColor, strokeColor, dpF(14f))
        setOnClickListener(onClick)
    }

    private fun pillDrawable(fillColor: Int, strokeColor: Int, radiusPx: Float): GradientDrawable =
        GradientDrawable().apply {
            shape = GradientDrawable.RECTANGLE
            cornerRadius = radiusPx
            setColor(fillColor)
            if (Color.alpha(strokeColor) > 0) {
                setStroke(max(1, dp(1f)), strokeColor)
            }
        }

    // -------------------------------------------------------------------------
    // Passive Gesture FX & Edge Aurora Layer (`showTapFx`, `showSwipeFx`, etc.)
    // -------------------------------------------------------------------------

    fun showTapFx(
        x: Float,
        y: Float,
        label: String? = null,
        isLongPress: Boolean = false,
        durationMs: Long = 35L
    ) {
        if (!SafetyGate.isShowGestureFx()) return
        mainHandler.post {
            ensureOrUpdateFxLayer(forTransientFx = true)
            fxCanvasView?.emitTap(x, y, label, isLongPress, durationMs)
        }
    }

    fun showSwipeFx(
        x1: Float,
        y1: Float,
        x2: Float,
        y2: Float,
        durationMs: Long = 240L
    ) {
        if (!SafetyGate.isShowGestureFx()) return
        mainHandler.post {
            ensureOrUpdateFxLayer(forTransientFx = true)
            fxCanvasView?.emitSwipe(x1, y1, x2, y2, durationMs)
        }
    }

    fun showTypeFx(preview: String) {
        if (!SafetyGate.isShowGestureFx()) return
        mainHandler.post {
            ensureOrUpdateFxLayer(forTransientFx = true)
            fxCanvasView?.emitTypeToast(preview)
        }
    }

    fun showScreenshotPulse() {
        if (!SafetyGate.isShowGestureFx()) return
        mainHandler.post {
            ensureOrUpdateFxLayer(forTransientFx = true)
            fxCanvasView?.emitScreenshotFlash()
        }
    }

    /**
     * Debug-only interactive overlay showcase helper used during real-device QA verification
     * (never reachable in release builds).
     */
    internal fun showDebugShowcase(
        mode: String,
        actionLabel: String? = null,
        prefillText: String? = null
    ) {
        mainHandler.post {
            when (mode.lowercase()) {
                "dismiss" -> dismissAll()
                "capsule" -> {
                    takeoverState.reset()
                    SafetyGate.setPaused(false)
                    showOrUpdateHud(
                        actionLabel = actionLabel?.takeIf { it.isNotBlank() } ?: "步骤 3/5 · 点击「加入购物车」",
                        appLabel = "京东",
                        incrementStep = true,
                        appPackage = null,
                        toolName = "debug_showcase"
                    )
                }
                "expanded" -> {
                    takeoverState.reset()
                    SafetyGate.setPaused(false)
                    val now = SystemClock.uptimeMillis()
                    stepTimeline.seedShowcase(now)
                    stepCounter = 3
                    activeAppLabel = "京东"
                    activeActionLabel = actionLabel?.takeIf { it.isNotBlank() } ?: "步骤 3/5 · 点击「加入购物车」"
                    activeStatusTone = LiquidGlassOverlayKit.StatusTone.ACTIVE
                    hudSessionActive = true
                    ensureHudMounted()
                    ensureOrUpdateFxLayer()
                    morphToForm(PhoneOverlayGeometry.HudForm.CARD)
                    refreshHudControlsState()
                }
                "takeover_compact" -> {
                    val reason = prefillText?.takeIf { it.isNotBlank() }
                        ?: "遇到图形/滑块验证码，请手动完成后交还 AI"
                    val now = SystemClock.uptimeMillis()
                    stepTimeline.seedTakeoverShowcase(reason, now)
                    stepCounter = 3
                    activeAppLabel = "京东"
                    requestUserTakeover(reason = reason, initiatedByAi = true, expandPanel = false)
                }
                "takeover_expanded" -> {
                    val reason = prefillText?.takeIf { it.isNotBlank() }
                        ?: "遇到图形/滑块验证码，请手动完成后交还 AI"
                    val now = SystemClock.uptimeMillis()
                    stepTimeline.seedTakeoverShowcase(reason, now)
                    stepCounter = 3
                    activeAppLabel = "京东"
                    requestUserTakeover(reason = reason, initiatedByAi = true, expandPanel = true)
                }
                "keyboard" -> {
                    if (!hudAttached) {
                        showOrUpdateHud(
                            actionLabel = actionLabel?.takeIf { it.isNotBlank() } ?: "正在操作 · 等待补充要求",
                            appLabel = "商品详情",
                            incrementStep = true,
                            appPackage = null,
                            toolName = "debug_showcase"
                        )
                    }
                    mainHandler.postDelayed({
                        openSupplementInputOnMain()
                        if (!prefillText.isNullOrBlank()) {
                            inputEditText?.postDelayed({
                                inputEditText?.setText(prefillText)
                                inputEditText?.setSelection(prefillText.length)
                            }, 180L)
                        }
                    }, 120L)
                }
                "sent" -> {
                    if (inputController.isInputOpen) {
                        dismissSupplementInputOnMain(FloatingCapsuleInputController.DismissReason.CLOSE_BUTTON)
                    } else if (!hudAttached) {
                        showOrUpdateHud(
                            actionLabel = actionLabel?.takeIf { it.isNotBlank() } ?: "正在继续操作",
                            appLabel = "商品详情",
                            incrementStep = true,
                            appPackage = null,
                            toolName = "debug_showcase"
                        )
                    }
                    if (SafetyGate.isShowEdgeAurora()) {
                        ensureOrUpdateFxLayer(forTransientFx = true)
                        fxCanvasView?.setGlowMode(EdgeGlowStateEngine.GlowMode.SUPPLEMENT_SENT_PULSE)
                    }
                    showSupplementFeedback("✓ 已补充给 AI", durationMs = 3_500L)
                }
            }
        }
    }

    /**
     * Interactive Settings showcase ("预览胶囊浮窗" / "演示触控轨迹与胶囊动效") allowing users
     * to test Capsule dragging, upward Card expansion, folding into the Edge Orb, and live gesture FX.
     */
    fun showPreviewDemo(mode: String = "interactive") {
        mainHandler.post {
            showOrUpdateHud(
                actionLabel = if (mode == "gestures") "演示触控波纹与滑动轨迹" else "轻点展开控制卡 · 左标收成浮球",
                appLabel = "GrassBag 胶囊预览",
                incrementStep = true,
                appPackage = null,
                toolName = "preview"
            )
            val metrics = readScreenMetrics()
            if (mode == "gestures") {
                val cx = metrics.width * 0.5f
                val cy = metrics.height * 0.42f
                ensureOrUpdateFxLayer(forTransientFx = true)
                fxCanvasView?.emitTap(cx, cy, "示例点击", false, 45L)
                mainHandler.postDelayed({
                    if (!hudSessionActive) return@postDelayed
                    showOrUpdateHud(
                        actionLabel = "向上滑动浏览列表…",
                        appLabel = "GrassBag 胶囊预览",
                        incrementStep = true
                    )
                    fxCanvasView?.emitSwipe(cx, cy + dp(96f), cx, cy - dp(96f), 280L)
                }, 850L)
                mainHandler.postDelayed({
                    if (!hudSessionActive) return@postDelayed
                    showCompletionAndReturn(summary = "动效预览完成", reason = "completed", autoReturn = false)
                }, 2_500L)
            } else {
                // Keep interactive capsule live for 10s so user can tap center to morph Card or tap left to fold Orb!
                cancelCompletionTimer()
                val autoDone = Runnable {
                    if (hudSessionActive && activeAppLabel == "GrassBag 胶囊预览") {
                        showCompletionAndReturn(summary = "胶囊预览已结束", reason = "completed", autoReturn = false)
                    }
                }
                completionHideRunnable = autoDone
                mainHandler.postDelayed(autoDone, 10_500L)
            }
        }
    }

    private fun resolveActiveEdgeGlowMode(): EdgeGlowStateEngine.GlowMode {
        if (!SafetyGate.isShowEdgeAurora()) return EdgeGlowStateEngine.GlowMode.IDLE
        return when {
            inputController.isInputOpen -> EdgeGlowStateEngine.GlowMode.LISTENING_INPUT
            takeoverState.snapshot().isUserInControl || SafetyGate.isPaused() || handoffPromptActive ->
                EdgeGlowStateEngine.GlowMode.PAUSED_TAKEOVER
            confirmPromptActive -> EdgeGlowStateEngine.GlowMode.LISTENING_INPUT
            hudSessionActive -> EdgeGlowStateEngine.GlowMode.RUNNING
            activeStatusTone == LiquidGlassOverlayKit.StatusTone.COMPLETED -> EdgeGlowStateEngine.GlowMode.COMPLETED
            activeStatusTone == LiquidGlassOverlayKit.StatusTone.STOPPED -> EdgeGlowStateEngine.GlowMode.ERROR_STOPPED
            else -> EdgeGlowStateEngine.GlowMode.IDLE
        }
    }

    private fun updateEdgeGlowMode() {
        val mode = resolveActiveEdgeGlowMode()
        if (mode != EdgeGlowStateEngine.GlowMode.IDLE) {
            ensureOrUpdateFxLayer(forTransientFx = true)
            fxCanvasView?.setGlowMode(mode)
        } else {
            fxCanvasView?.setGlowMode(EdgeGlowStateEngine.GlowMode.IDLE)
            if (fxCanvasView?.hasActiveAnimations() != true) {
                removeFxLayerImmediate()
            }
        }
    }

    private fun ensureOrUpdateFxLayer(forTransientFx: Boolean = false) {
        val glowMode = resolveActiveEdgeGlowMode()
        val wantAurora = glowMode != EdgeGlowStateEngine.GlowMode.IDLE
        val wantFx = SafetyGate.isShowGestureFx() &&
            (hudSessionActive || forTransientFx || fxCanvasView?.hasActiveAnimations() == true)
        if (!wantAurora && !wantFx) {
            removeFxLayerImmediate()
            return
        }
        fxCanvasView?.let { existing ->
            existing.updatePalette(palette)
            existing.setGlowMode(glowMode)
            return
        }
        val host = resolveOverlayHost() ?: return
        val fxView = GestureAuroraFxView(host.context, palette) {
            if (!hudSessionActive && fxCanvasView?.hasActiveAnimations() != true) {
                removeFxLayerImmediate()
            }
        }.apply {
            visibility = if (hiddenForScreenshot) View.INVISIBLE else View.VISIBLE
            setGlowMode(glowMode)
        }
        val lp = WindowManager.LayoutParams(
            WindowManager.LayoutParams.MATCH_PARENT,
            WindowManager.LayoutParams.MATCH_PARENT,
            host.windowType,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE or
                WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN or
                WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS,
            PixelFormat.TRANSLUCENT
        ).apply {
            // Keep non-accessibility TYPE_APPLICATION_OVERLAY below Android 12+'s 0.8f
            // MaximumObscuringOpacityForTouch threshold so pass-through touches are never blocked.
            if (host.windowType != WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY) {
                alpha = 0.78f
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                layoutInDisplayCutoutMode = WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS
            } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                layoutInDisplayCutoutMode = WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
            }
            LiquidGlassOverlayKit.ensureClearOverlayWindow(this)
        }
        runCatching {
            host.wm.addView(fxView, lp)
            fxWindowManager = host.wm
            fxCanvasView = fxView
        }
    }

    private fun removeFxLayerImmediate() {
        val wm = fxWindowManager
        val v = fxCanvasView
        fxWindowManager = null
        fxCanvasView = null
        if (wm != null && v != null) {
            v.animate().cancel()
            runCatching { wm.removeViewImmediate(v) }.recoverCatching { wm.removeView(v) }
        }
    }

    // -------------------------------------------------------------------------
    // Helper Subviews: Micro Chevron & Non-Touchable Edge Aurora / Gesture Canvas
    // -------------------------------------------------------------------------

    private class ChevronIndicatorView(
        context: Context,
        private var palette: LiquidGlassOverlayKit.GlassPalette
    ) : View(context) {
        var expanded: Boolean = false
            set(value) {
                if (field != value) {
                    field = value
                    invalidate()
                }
            }

        private val paint = Paint(Paint.ANTI_ALIAS_FLAG)

        fun updatePalette(p: LiquidGlassOverlayKit.GlassPalette) {
            palette = p
            invalidate()
        }

        override fun onDraw(canvas: Canvas) {
            val glyph = if (expanded) {
                LiquidGlassOverlayKit.Glyph.CHEVRON_UP
            } else {
                LiquidGlassOverlayKit.Glyph.CHEVRON_DOWN
            }
            LiquidGlassOverlayKit.drawGlyph(
                canvas = canvas,
                glyph = glyph,
                cx = width / 2f,
                cy = height / 2f,
                scaleRadius = min(width, height) * 0.72f,
                color = palette.inkTertiary,
                paint = paint,
                strokeWidthPx = LiquidGlassOverlayKit.dpF(context, 1.5f)
            )
        }
    }

    private class GestureAuroraFxView(
        context: Context,
        private var palette: LiquidGlassOverlayKit.GlassPalette,
        private val onAnimationsIdle: (() -> Unit)? = null
    ) : View(context) {

        private data class TapRipple(
            val x: Float,
            val y: Float,
            val label: String?,
            val isLong: Boolean,
            val startMs: Long,
            val ttlMs: Long
        )

        private data class SwipeTrail(
            val x1: Float,
            val y1: Float,
            val x2: Float,
            val y2: Float,
            val startMs: Long,
            val ttlMs: Long
        )

        private val glowController = EdgeGlowStateEngine.Controller()
        private var physicalRadii: EdgeGlowStateEngine.CornerRadii = EdgeGlowStateEngine.CornerRadii(
            LiquidGlassOverlayKit.dpF(context, EdgeGlowStateEngine.FALLBACK_CORNER_RADIUS_DP),
            LiquidGlassOverlayKit.dpF(context, EdgeGlowStateEngine.FALLBACK_CORNER_RADIUS_DP),
            LiquidGlassOverlayKit.dpF(context, EdgeGlowStateEngine.FALLBACK_CORNER_RADIUS_DP),
            LiquidGlassOverlayKit.dpF(context, EdgeGlowStateEngine.FALLBACK_CORNER_RADIUS_DP)
        )
        private val taps = ArrayList<TapRipple>(4)
        private val swipes = ArrayList<SwipeTrail>(4)
        private var typePreview: String? = null
        private var typeUntilMs: Long = 0L
        private var flashUntilMs: Long = 0L

        // Triple-layer Apple Intelligence organic silk paints:
        // 1) Restrained 10-14dp tight inner feather bloom (never muddies center app content)
        // 2) Delicate 2.4-3.0dp crystalline silk filament hugging physical rounded corners
        // 3) Razor-fine 1.3dp moving pearl-white specular glint riding along the chamfer
        private val innerGlowPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
        }
        private val outerRimPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
        }
        private val glintPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
        }
        private val fxPaint = Paint(Paint.ANTI_ALIAS_FLAG)
        private val trailPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            strokeCap = Paint.Cap.ROUND
            pathEffect = DashPathEffect(floatArrayOf(18f, 0f), 0f)
        }
        private val labelPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
            textSize = LiquidGlassOverlayKit.dpF(context, 11.5f)
        }

        private val clipPath = Path()
        private val outerRimPath = Path()
        private val innerGlowPath = Path()
        private val screenRect = RectF()
        private val pillRect = RectF()
        private val swipePath = Path()
        private val sweepMatrix = Matrix()
        private val glintMatrix = Matrix()
        private val trailMatrix = Matrix()
        private val trailMatrixValues = FloatArray(9).apply { this[8] = 1f }
        private var trailShader: LinearGradient = buildTrailShader(palette.accent)
        private var cachedSweepShader: SweepGradient? = null
        private var cachedSweepColorsHash: Int = 0
        private var cachedGlintShader: SweepGradient? = null
        private var cachedGlintColorsHash: Int = 0
        private var cachedInnerBlurPx: Float = -1f
        private var cachedOuterBlurPx: Float = -1f
        private var animatorScaleZero: Boolean = readReduceMotion()
        private val siriAgslPaint = Paint(Paint.ANTI_ALIAS_FLAG)
        private val siriAgslShader: Any? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            runCatching { RuntimeShader(AGSL_SIRI_EDGE_MARQUEE) }.getOrNull()
        } else {
            null
        }

        private fun setSiriColorUniform(shader: RuntimeShader, name: String, argb: Int) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                shader.setFloatUniform(
                    name,
                    Color.red(argb) / 255f,
                    Color.green(argb) / 255f,
                    Color.blue(argb) / 255f
                )
            }
        }

        private fun readReduceMotion(): Boolean = runCatching {
            Settings.Global.getFloat(context.contentResolver, Settings.Global.ANIMATOR_DURATION_SCALE, 1f) == 0f
        }.getOrDefault(false)

        private fun buildTrailShader(accent: Int): LinearGradient = LinearGradient(
            0f,
            0f,
            1f,
            0f,
            ColorUtils.setAlphaComponent(accent, 30),
            ColorUtils.setAlphaComponent(accent, 210),
            Shader.TileMode.CLAMP
        )

        private fun refreshPhysicalCornerRadii(insets: WindowInsets? = rootWindowInsets) {
            val w = width.toFloat()
            val h = height.toFloat()
            if (w <= 1f || h <= 1f) return
            val fallbackPx = LiquidGlassOverlayKit.dpF(context, EdgeGlowStateEngine.FALLBACK_CORNER_RADIUS_DP)
            var tl: Float? = null
            var tr: Float? = null
            var br: Float? = null
            var bl: Float? = null
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && insets != null) {
                runCatching {
                    tl = insets.getRoundedCorner(RoundedCorner.POSITION_TOP_LEFT)?.radius?.toFloat()
                    tr = insets.getRoundedCorner(RoundedCorner.POSITION_TOP_RIGHT)?.radius?.toFloat()
                    br = insets.getRoundedCorner(RoundedCorner.POSITION_BOTTOM_RIGHT)?.radius?.toFloat()
                    bl = insets.getRoundedCorner(RoundedCorner.POSITION_BOTTOM_LEFT)?.radius?.toFloat()
                }
            }
            physicalRadii = EdgeGlowStateEngine.resolveCornerRadii(
                widthPx = w,
                heightPx = h,
                fallbackRadiusPx = fallbackPx,
                topLeftPx = tl,
                topRightPx = tr,
                bottomRightPx = br,
                bottomLeftPx = bl
            )
            rebuildRoundedPaths(w, h)
        }

        private fun rebuildRoundedPaths(w: Float, h: Float) {
            if (w <= 1f || h <= 1f) return
            screenRect.set(0f, 0f, w, h)
            clipPath.reset()
            clipPath.addRoundRect(screenRect, physicalRadii.toPathRadii(), Path.Direction.CW)

            val outerInset = LiquidGlassOverlayKit.dpF(context, 1.4f)
            outerRimPath.reset()
            outerRimPath.addRoundRect(
                RectF(outerInset, outerInset, w - outerInset, h - outerInset),
                physicalRadii.insetBy(outerInset).toPathRadii(),
                Path.Direction.CW
            )

            // Draw inner glow stroke hugging the inside of the physical screen edge so BlurMaskFilter
            // feathers softly inward 18-26dp while clipPath cleanly bounds the outer edge!
            val innerInset = LiquidGlassOverlayKit.dpF(context, 3.0f)
            innerGlowPath.reset()
            innerGlowPath.addRoundRect(
                RectF(innerInset, innerInset, w - innerInset, h - innerInset),
                physicalRadii.insetBy(innerInset).toPathRadii(),
                Path.Direction.CW
            )
        }

        override fun onAttachedToWindow() {
            super.onAttachedToWindow()
            animatorScaleZero = readReduceMotion()
            refreshPhysicalCornerRadii(rootWindowInsets)
        }

        override fun onApplyWindowInsets(insets: WindowInsets): WindowInsets {
            refreshPhysicalCornerRadii(insets)
            return super.onApplyWindowInsets(insets)
        }

        override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) {
            super.onSizeChanged(w, h, oldw, oldh)
            cachedSweepShader = null
            cachedGlintShader = null
            refreshPhysicalCornerRadii(rootWindowInsets)
        }

        override fun onDetachedFromWindow() {
            glowController.setMode(EdgeGlowStateEngine.GlowMode.IDLE, SystemClock.uptimeMillis())
            cachedSweepShader = null
            cachedGlintShader = null
            innerGlowPaint.shader = null
            innerGlowPaint.maskFilter = null
            outerRimPaint.shader = null
            outerRimPaint.maskFilter = null
            glintPaint.shader = null
            taps.clear()
            swipes.clear()
            super.onDetachedFromWindow()
        }

        fun updatePalette(next: LiquidGlassOverlayKit.GlassPalette) {
            palette = next
            animatorScaleZero = readReduceMotion()
            trailShader = buildTrailShader(next.accent)
            invalidate()
        }

        fun hasActiveAnimations(now: Long = SystemClock.uptimeMillis()): Boolean =
            glowController.currentMode != EdgeGlowStateEngine.GlowMode.IDLE ||
                taps.isNotEmpty() || swipes.isNotEmpty() || now < typeUntilMs || now < flashUntilMs

        fun setGlowMode(mode: EdgeGlowStateEngine.GlowMode) {
            animatorScaleZero = readReduceMotion()
            if (glowController.currentMode != mode) {
                glowController.setMode(mode, SystemClock.uptimeMillis())
                invalidate()
            }
        }

        fun emitTap(x: Float, y: Float, label: String?, isLong: Boolean, durationMs: Long) {
            val now = SystemClock.uptimeMillis()
            if (taps.size >= 6) taps.removeAt(0)
            taps.add(TapRipple(x, y, label?.take(18), isLong, now, max(520L, durationMs + 360L)))
            invalidate()
        }

        fun emitSwipe(x1: Float, y1: Float, x2: Float, y2: Float, durationMs: Long) {
            val now = SystemClock.uptimeMillis()
            if (swipes.size >= 4) swipes.removeAt(0)
            swipes.add(SwipeTrail(x1, y1, x2, y2, now, max(560L, durationMs + 320L)))
            invalidate()
        }

        fun emitTypeToast(preview: String) {
            typePreview = "⌨ ${preview.take(24)}"
            typeUntilMs = SystemClock.uptimeMillis() + 1_050L
            invalidate()
        }

        fun emitScreenshotFlash() {
            flashUntilMs = SystemClock.uptimeMillis() + 260L
            invalidate()
        }

        private fun ensureSweepShader(w: Float, h: Float, spec: EdgeGlowStateEngine.FrameSpec): SweepGradient {
            val hash = spec.sweepColors.contentHashCode()
            val existing = cachedSweepShader
            if (existing != null && hash == cachedSweepColorsHash) {
                return existing
            }
            val created = SweepGradient(w * 0.5f, h * 0.5f, spec.sweepColors, spec.sweepPositions)
            cachedSweepShader = created
            cachedSweepColorsHash = hash
            return created
        }

        private fun ensureGlintShader(w: Float, h: Float, spec: EdgeGlowStateEngine.FrameSpec): SweepGradient {
            val hash = spec.glintColors.contentHashCode()
            val existing = cachedGlintShader
            if (existing != null && hash == cachedGlintColorsHash) {
                return existing
            }
            val created = SweepGradient(w * 0.5f, h * 0.5f, spec.glintColors, spec.glintPositions)
            cachedGlintShader = created
            cachedGlintColorsHash = hash
            return created
        }

        override fun onDraw(canvas: Canvas) {
            val w = width.toFloat()
            val h = height.toFloat()
            if (w <= 1f || h <= 1f) return
            val now = SystemClock.uptimeMillis()
            var needsNextFrame = false

            // 1. Apple Intelligence v3 Siri Full-Screen Marquee Edge Glow
            //    - API 33+ (Android 13-16): Native AGSL GPU RuntimeShader with physical rounded-corner
            //      SDF, traveling 5-color Siri spectrum, organic multi-harmonic breathing wave crests,
            //      bright bezel core filament, lush inward aurora plume & gliding specular comets.
            //    - API 31-32: Graceful rotating SweepGradient + BlurMaskFilter fallback.
            val spec = glowController.evaluate(now, reduceMotion = animatorScaleZero)
            if (spec.visible) {
                val featherPx = LiquidGlassOverlayKit.dpF(context, spec.innerFeatherDp)
                val rimStrokePx = LiquidGlassOverlayKit.dpF(context, spec.outerRimDp)

                var drewAgslSiri = false
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    val shader = siriAgslShader as? RuntimeShader
                    if (shader != null && spec.siriColors5.size >= 5) {
                        drewAgslSiri = runCatching {
                            shader.setFloatUniform("uSize", w, h)
                            shader.setFloatUniform(
                                "uCornerRadii",
                                physicalRadii.topLeft,
                                physicalRadii.topRight,
                                physicalRadii.bottomRight,
                                physicalRadii.bottomLeft
                            )
                            shader.setFloatUniform("uTime", spec.timeSec)
                            shader.setFloatUniform("uCoreWidth", rimStrokePx)
                            shader.setFloatUniform("uFeatherWidth", featherPx)
                            shader.setFloatUniform("uOuterAlpha", spec.outerAlpha)
                            shader.setFloatUniform("uInnerAlpha", spec.innerAlpha)
                            shader.setFloatUniform("uGlintAlpha", spec.glintAlpha)
                            shader.setFloatUniform("uWaveAmp", spec.waveAmplitude)
                            setSiriColorUniform(shader, "uCol0", spec.siriColors5[0])
                            setSiriColorUniform(shader, "uCol1", spec.siriColors5[1])
                            setSiriColorUniform(shader, "uCol2", spec.siriColors5[2])
                            setSiriColorUniform(shader, "uCol3", spec.siriColors5[3])
                            setSiriColorUniform(shader, "uCol4", spec.siriColors5[4])
                            siriAgslPaint.shader = shader
                            canvas.drawRect(0f, 0f, w, h, siriAgslPaint)
                            true
                        }.getOrDefault(false)
                    }
                }

                if (!drewAgslSiri) {
                    val shader = ensureSweepShader(w, h, spec)
                    sweepMatrix.setRotate(spec.rotationDegrees, w * 0.5f, h * 0.5f)
                    shader.setLocalMatrix(sweepMatrix)

                    val glintShader = ensureGlintShader(w, h, spec)
                    glintMatrix.setRotate(spec.glintRotationDegrees, w * 0.5f, h * 0.5f)
                    glintShader.setLocalMatrix(glintMatrix)

                    val innerBlur = (featherPx * 0.65f).coerceAtLeast(2f)
                    if (cachedInnerBlurPx != innerBlur) {
                        cachedInnerBlurPx = innerBlur
                        innerGlowPaint.maskFilter = BlurMaskFilter(innerBlur, BlurMaskFilter.Blur.NORMAL)
                    }
                    val outerBlur = LiquidGlassOverlayKit.dpF(context, 1.25f).coerceAtLeast(1f)
                    if (cachedOuterBlurPx != outerBlur) {
                        cachedOuterBlurPx = outerBlur
                        outerRimPaint.maskFilter = BlurMaskFilter(outerBlur, BlurMaskFilter.Blur.NORMAL)
                    }

                    canvas.save()
                    canvas.clipPath(clipPath)

                    innerGlowPaint.shader = shader
                    innerGlowPaint.strokeWidth = featherPx * 0.86f
                    innerGlowPaint.alpha = (spec.innerAlpha * 255f).roundToInt().coerceIn(0, 255)
                    canvas.drawPath(innerGlowPath, innerGlowPaint)

                    outerRimPaint.shader = shader
                    outerRimPaint.strokeWidth = rimStrokePx
                    outerRimPaint.alpha = (spec.outerAlpha * 255f).roundToInt().coerceIn(0, 255)
                    canvas.drawPath(outerRimPath, outerRimPaint)

                    if (spec.glintAlpha > 0.02f) {
                        glintPaint.shader = glintShader
                        glintPaint.strokeWidth = LiquidGlassOverlayKit.dpF(context, 1.6f)
                        glintPaint.alpha = (spec.glintAlpha * 255f).roundToInt().coerceIn(0, 255)
                        canvas.drawPath(outerRimPath, glintPaint)
                    }

                    canvas.restore()
                }

                if (spec.shouldContinueAnimating) {
                    needsNextFrame = true
                }
            }

            // 2. Screenshot subtle corner rim flash
            if (now < flashUntilMs) {
                val p = ((flashUntilMs - now) / 260f).coerceIn(0f, 1f)
                fxPaint.style = Paint.Style.STROKE
                fxPaint.strokeWidth = LiquidGlassOverlayKit.dpF(context, 4f)
                fxPaint.color = ColorUtils.setAlphaComponent(Color.WHITE, (130 * p).roundToInt())
                canvas.drawRect(0f, 0f, w, h, fxPaint)
                needsNextFrame = true
            }

            // 3. Concentric Liquid Glass tap ripples
            val tapIter = taps.iterator()
            while (tapIter.hasNext()) {
                val t = tapIter.next()
                val elapsed = now - t.startMs
                if (elapsed >= t.ttlMs) {
                    tapIter.remove()
                    continue
                }
                needsNextFrame = true
                val frac = (elapsed.toFloat() / t.ttlMs.toFloat()).coerceIn(0f, 1f)
                val fade = (1f - frac) * (1f - frac)
                val maxR = LiquidGlassOverlayKit.dpF(context, if (t.isLong) 36f else 28f)
                val curR = LiquidGlassOverlayKit.dpF(context, 8f) + (maxR - LiquidGlassOverlayKit.dpF(context, 8f)) * frac

                fxPaint.style = Paint.Style.FILL
                fxPaint.color = ColorUtils.setAlphaComponent(palette.accent, (68 * fade).roundToInt())
                canvas.drawCircle(t.x, t.y, curR * 0.52f, fxPaint)

                fxPaint.style = Paint.Style.STROKE
                fxPaint.strokeWidth = LiquidGlassOverlayKit.dpF(context, 2f)
                fxPaint.color = ColorUtils.setAlphaComponent(palette.accent, (220 * fade).roundToInt())
                canvas.drawCircle(t.x, t.y, curR, fxPaint)
            }

            // 4. Smooth luminous swipe trails
            val swipeIter = swipes.iterator()
            while (swipeIter.hasNext()) {
                val s = swipeIter.next()
                val elapsed = now - s.startMs
                if (elapsed >= s.ttlMs) {
                    swipeIter.remove()
                    continue
                }
                needsNextFrame = true
                val frac = (elapsed.toFloat() / s.ttlMs.toFloat()).coerceIn(0f, 1f)
                val head = (frac * 1.45f).coerceIn(0f, 1f)
                val fade = (1f - frac).coerceIn(0f, 1f)
                val hx = s.x1 + (s.x2 - s.x1) * head
                val hy = s.y1 + (s.y2 - s.y1) * head

                val dx = hx - s.x1
                val dy = hy - s.y1
                if (dx != 0f || dy != 0f) {
                    trailPaint.strokeWidth = LiquidGlassOverlayKit.dpF(context, 4.5f)
                    trailPaint.alpha = (255 * fade).roundToInt().coerceIn(0, 255)
                    trailMatrixValues[0] = dx
                    trailMatrixValues[1] = -dy
                    trailMatrixValues[2] = s.x1
                    trailMatrixValues[3] = dy
                    trailMatrixValues[4] = dx
                    trailMatrixValues[5] = s.y1
                    trailMatrix.setValues(trailMatrixValues)
                    trailShader.setLocalMatrix(trailMatrix)
                    trailPaint.shader = trailShader
                    swipePath.reset()
                    swipePath.moveTo(s.x1, s.y1)
                    swipePath.lineTo(hx, hy)
                    canvas.drawPath(swipePath, trailPaint)
                }

                fxPaint.style = Paint.Style.FILL
                fxPaint.shader = null
                fxPaint.color = ColorUtils.setAlphaComponent(palette.accent, (225 * fade).roundToInt())
                canvas.drawCircle(hx, hy, LiquidGlassOverlayKit.dpF(context, 5.5f), fxPaint)
            }

            // 5. Compact typing micro-pill
            val tp = typePreview
            if (tp != null && now < typeUntilMs) {
                needsNextFrame = true
                val fade = ((typeUntilMs - now) / 260f).coerceIn(0f, 1f)
                val tw = labelPaint.measureText(tp)
                val padH = LiquidGlassOverlayKit.dpF(context, 12f)
                val boxW = tw + padH * 2f
                val boxH = LiquidGlassOverlayKit.dpF(context, 28f)
                val left = (w - boxW) / 2f
                val top = h * 0.16f
                pillRect.set(left, top, left + boxW, top + boxH)
                fxPaint.style = Paint.Style.FILL
                fxPaint.color = ColorUtils.setAlphaComponent(palette.surfaceFillTop, (225 * fade).roundToInt())
                canvas.drawRoundRect(pillRect, boxH / 2f, boxH / 2f, fxPaint)
                labelPaint.color = ColorUtils.setAlphaComponent(palette.inkPrimary, (255 * fade).roundToInt())
                val baseline = top + boxH / 2f - (labelPaint.descent() + labelPaint.ascent()) / 2f
                canvas.drawText(tp, left + padH, baseline, labelPaint)
            }

            if (needsNextFrame) {
                postInvalidateOnAnimation()
            } else {
                onAnimationsIdle?.let { post(it) }
            }
        }
    }
}
