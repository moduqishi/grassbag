package dev.grassbag.grassbag

import android.content.Context
import android.content.res.Configuration
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.LinearGradient
import android.graphics.Outline
import android.graphics.Paint
import android.graphics.Path
import android.graphics.RadialGradient
import android.graphics.RectF
import android.graphics.RuntimeShader
import android.graphics.Shader
import android.graphics.drawable.Drawable
import android.os.Build
import android.util.AttributeSet
import android.util.TypedValue
import android.view.Gravity
import android.view.HapticFeedbackConstants
import android.view.MotionEvent
import android.view.View
import android.view.ViewOutlineProvider
import android.view.WindowManager
import android.widget.FrameLayout
import androidx.core.graphics.ColorUtils
import androidx.core.graphics.toColorInt
import androidx.core.graphics.withSave
import kotlin.math.cos
import kotlin.math.min
import kotlin.math.roundToInt
import kotlin.math.sin

/**
 * Shared GrassBag Liquid Glass visual design system for native Android floating overlays
 * ([PhoneOverlayController] Capsule/Orb/Card and [VirtualDisplayMonitorOverlay] Mini-Phone PiP).
 *
 * Syncs live theme tokens from Flutter's `gb_native_ui_v1` SharedPreferences (`GrassBagTokens`
 * Ocean-Slate / Deep-Slate palette & `GrassBagGlassConfig` 135° directional paraxial optics)
 * and renders physical SDF glass plates with razor-sharp, unwarped WCAG AAA typography.
 */
internal object LiquidGlassOverlayKit {

    private const val NATIVE_UI_PREFS = "gb_native_ui_v1"

    /**
     * Coordinates edge-docked slots between the Phone-Control Orb and the Virtual-Screen Docked
     * Capsule so both can coexist harmoniously on the same screen edge without ever overlapping.
     */
    object EdgeSlotRegistry {
        data class Slot(val side: PhoneOverlayGeometry.EdgeSide, val topY: Int, val heightPx: Int)

        @Volatile
        var phoneControlOrbSlot: Slot? = null

        @Volatile
        var virtualMonitorDockSlot: Slot? = null
    }

    data class GlassPalette(
        val isDark: Boolean,
        val glassIntensity: Int, // 0 = Lite, 1 = Standard, 2 = Strong
        val accent: Int,
        val emerald: Int,
        val amber: Int,
        val violet: Int,
        val rose: Int,
        val inkPrimary: Int,
        val inkSecondary: Int,
        val inkTertiary: Int,
        val surfaceFillTop: Int,
        val surfaceFillBottom: Int,
        val innerPillFill: Int,
        val innerPillStroke: Int,
        val rimHighlight: Int,
        val rimMid: Int,
        val rimShade: Int,
        val hairlineDivider: Int
    ) {
        fun statusColor(tone: StatusTone): Int = when (tone) {
            StatusTone.ACTIVE -> accent
            StatusTone.TAKEOVER -> emerald
            StatusTone.PAUSED -> amber
            StatusTone.WAITING -> violet
            StatusTone.COMPLETED -> emerald
            StatusTone.STOPPED -> rose
            StatusTone.NEUTRAL -> inkSecondary
        }
    }

    enum class StatusTone {
        ACTIVE,
        TAKEOVER,
        PAUSED,
        WAITING,
        COMPLETED,
        STOPPED,
        NEUTRAL
    }

    enum class Glyph {
        PAUSE,
        PLAY,
        STOP,
        COLLAPSE_ORB,
        EXPAND_FULL,
        CHEVRON_UP,
        CHEVRON_DOWN,
        BACK,
        HOME,
        HANDOFF_MAIN,
        TAKEOVER_TOUCH,
        KEYBOARD,
        SEND,
        CLOSE,
        CHECK,
        RESIZE,
        MORE
    }

    fun readPalette(context: Context): GlassPalette {
        val sp = runCatching {
            context.applicationContext.getSharedPreferences(NATIVE_UI_PREFS, Context.MODE_PRIVATE)
        }.getOrNull()
        val sysNight = (context.resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK) ==
            Configuration.UI_MODE_NIGHT_YES
        val followSystem = sp?.getBoolean("followSystemTheme", !sp.contains("isDark")) ?: true
        val isDark = if (followSystem) sysNight else (sp?.getBoolean("isDark", sysNight) ?: sysNight)
        val intensity = (sp?.getInt("glassIntensity", 1) ?: 1).coerceIn(0, 2)

        val defaultAccent = (if (isDark) "#27C2BA" else "#0D8A86").toColorInt()
        val rawAccent = sp?.let {
            when {
                it.contains("accentPrimary") -> it.getInt("accentPrimary", defaultAccent)
                it.contains("accentColor") -> it.getInt("accentColor", defaultAccent)
                else -> defaultAccent
            }
        } ?: defaultAccent
        val accent = ColorUtils.setAlphaComponent(rawAccent, 0xFF)

        val emerald = (if (isDark) "#34C792" else "#14865E").toColorInt()
        val amber = (if (isDark) "#F2AE49" else "#C87A14").toColorInt()
        val violet = (if (isDark) "#9B94FA" else "#5C54D4").toColorInt()
        val rose = (if (isDark) "#F26B7A" else "#C93B4B").toColorInt()

        val inkPrimary = (if (isDark) "#F5F9FC" else "#0F1D26").toColorInt()
        val inkSecondary = (if (isDark) "#B2C2CF" else "#495E6D").toColorInt()
        val inkTertiary = (if (isDark) "#7C90A0" else "#748999").toColorInt()

        // Calibrated translucent iOS 27 Liquid Glass fallback alpha (when hardware blur is unavailable);
        // when Android 12+ real clipped window background blur is active, LiquidGlassSurfaceView
        // automatically opens up translucency further so live blurred content glows right through!
        val alphaTop = when {
            isDark && intensity == 0 -> 196
            isDark && intensity == 1 -> 182
            isDark -> 168
            intensity == 0 -> 216
            intensity == 1 -> 200
            else -> 184
        }
        val alphaBottom = (alphaTop + 8).coerceAtMost(224)

        val baseTop = (if (isDark) "#0E131D" else "#FBFDFF").toColorInt()
        val baseBottom = (if (isDark) "#090D15" else "#EDF4FB").toColorInt()

        val surfaceFillTop = ColorUtils.setAlphaComponent(baseTop, alphaTop)
        val surfaceFillBottom = ColorUtils.setAlphaComponent(baseBottom, alphaBottom)

        val innerPillFill = if (isDark) {
            Color.argb(34, 255, 255, 255)
        } else {
            Color.argb(18, 12, 32, 52)
        }
        val innerPillStroke = if (isDark) {
            Color.argb(42, 255, 255, 255)
        } else {
            Color.argb(24, 15, 29, 38)
        }

        // Apple iOS 27 specular glass rim tokens: delicate top skylight catch tapering cleanly
        // into whisper-thin translucent side/bottom edge (zero harsh white box, zero 45° slash)
        val rimHighlight = if (isDark) {
            Color.argb(88, 245, 250, 255)
        } else {
            Color.argb(235, 255, 255, 255)
        }
        val rimMid = if (isDark) {
            Color.argb(36, 224, 238, 255)
        } else {
            Color.argb(36, 14, 30, 50)
        }
        val rimShade = if (isDark) {
            Color.argb(26, 210, 228, 248)
        } else {
            Color.argb(46, 14, 30, 50)
        }
        val hairlineDivider = if (isDark) {
            Color.argb(30, 230, 244, 255)
        } else {
            Color.argb(22, 15, 32, 46)
        }

        return GlassPalette(
            isDark = isDark,
            glassIntensity = intensity,
            accent = accent,
            emerald = emerald,
            amber = amber,
            violet = violet,
            rose = rose,
            inkPrimary = inkPrimary,
            inkSecondary = inkSecondary,
            inkTertiary = inkTertiary,
            surfaceFillTop = surfaceFillTop,
            surfaceFillBottom = surfaceFillBottom,
            innerPillFill = innerPillFill,
            innerPillStroke = innerPillStroke,
            rimHighlight = rimHighlight,
            rimMid = rimMid,
            rimShade = rimShade,
            hairlineDivider = hairlineDivider
        )
    }

    fun dp(context: Context, value: Float): Int =
        TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, value, context.resources.displayMetrics)
            .roundToInt()

    fun dpF(context: Context, value: Float): Float =
        TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, value, context.resources.displayMetrics)

    /**
     * Explicitly guarantees an overlay window never enables full-screen backdrop blur or dim
     * (`FLAG_BLUR_BEHIND` / `blurBehindRadius` / `FLAG_DIM_BEHIND` / `dimAmount`).
     *
     * On Android 12+ (`API 31+`) and OEM compositors (OriginOS / HyperOS / ColorOS / OneUI),
     * `FLAG_BLUR_BEHIND` with `blurBehindRadius > 0` blurs the entire screen behind the window
     * rather than clipping to the floating overlay bounds. Glass aesthetics are instead rendered
     * strictly inside [LiquidGlassSurfaceView]'s clipped outline so the underlying phone screen
     * stays 100% razor-sharp.
     */
    fun ensureClearOverlayWindow(lp: WindowManager.LayoutParams) {
        lp.flags = lp.flags and WindowManager.LayoutParams.FLAG_DIM_BEHIND.inv()
        lp.dimAmount = 0f
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            runCatching {
                lp.flags = lp.flags and WindowManager.LayoutParams.FLAG_BLUR_BEHIND.inv()
                lp.blurBehindRadius = 0
            }
        }
    }

    fun performTickHaptic(view: View, heavy: Boolean = false) {
        runCatching {
            val code = if (heavy) {
                HapticFeedbackConstants.LONG_PRESS
            } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
                HapticFeedbackConstants.KEYBOARD_TAP
            } else {
                HapticFeedbackConstants.VIRTUAL_KEY
            }
            view.performHapticFeedback(code)
        }
    }

    // Android 13+ (API 33+) physical rounded-box SDF Liquid Glass plate shader.
    // Renders solely on the background plate so child typography & icons stay 100% razor-sharp!
    private const val AGSL_LIQUID_GLASS_PLATE = """
        uniform float2 uSize;
        uniform float uRadius;
        uniform half4 uTopColor;
        uniform half4 uBottomColor;
        uniform half4 uAuraColor;
        uniform float uAuraStrength;
        uniform float uIsDark;

        float sdRoundBox(float2 p, float2 b, float r) {
            float2 q = abs(p) - b + r;
            return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
        }

        half4 main(float2 fragCoord) {
            float2 halfSize = uSize * 0.5;
            float r = min(uRadius, min(halfSize.x, halfSize.y));
            float2 p = fragCoord - halfSize;
            float d = sdRoundBox(p, halfSize, r);
            if (d > 0.6) {
                return half4(0.0);
            }
            float edgeCoverage = smoothstep(0.6, -0.6, d);

            float v = clamp(fragCoord.y / max(uSize.y, 1.0), 0.0, 1.0);
            half4 body = mix(uTopColor, uBottomColor, half(v));

            // Restrained ambient status mist near left indicator (zero diagonal reflection slash)
            float2 auraOrigin = float2(min(uSize.x * 0.14, 26.0), uSize.y * 0.5);
            float auraDist = length(fragCoord - auraOrigin) / max(min(uSize.x, 140.0), 42.0);
            float auraFalloff = exp(-auraDist * 2.6) * uAuraStrength;
            body.rgb = mix(body.rgb, uAuraColor.rgb, half(clamp(auraFalloff, 0.0, 0.12)));

            // Curved upper optical meniscus skylight (pure vertical, zero 45° diagonal glare)
            float topMeniscus = (1.0 - smoothstep(0.0, 0.28, v)) * (uIsDark > 0.5 ? 0.055 : 0.11);
            // Delicate refractive inner glass rim catching ambient light near the outer 3px edge
            float innerEdgeRefract = smoothstep(-3.8, -0.6, d) * (1.0 - smoothstep(0.35, 1.0, v)) * (uIsDark > 0.5 ? 0.075 : 0.14);
            body.rgb += half(topMeniscus + innerEdgeRefract);

            return half4(body.rgb * half(edgeCoverage), body.a * half(edgeCoverage));
        }
    """

    /**
     * Sculpted Liquid Glass surface container supporting dynamic corner radius morphing,
     * 135° directional paraxial specular rim bevel, status aura tint, and optional progressive
     * hold-to-stop luminous ring (used on docked orbs).
     */
    class LiquidGlassSurfaceView private constructor(
        context: Context,
        attrs: AttributeSet?,
        defStyleAttr: Int,
        palette: GlassPalette,
        cornerRadiusPx: Float
    ) : FrameLayout(context, attrs, defStyleAttr) {

        @JvmOverloads
        constructor(
            context: Context,
            attrs: AttributeSet? = null,
            defStyleAttr: Int = 0
        ) : this(context, attrs, defStyleAttr, readPalette(context), dpF(context, 24f))

        constructor(
            context: Context,
            palette: GlassPalette,
            cornerRadiusPx: Float
        ) : this(context, null, 0, palette, cornerRadiusPx)

        var palette: GlassPalette = palette
            set(value) {
                field = value
                rebuildShaders(width.toFloat(), height.toFloat())
                invalidate()
            }

        var cornerRadiusPx: Float = cornerRadiusPx
            set(value) {
                if (field != value) {
                    field = value
                    invalidateOutline()
                    invalidate()
                }
            }

        var auraTone: StatusTone = StatusTone.ACTIVE
            set(value) {
                if (field != value) {
                    field = value
                    rebuildShaders(width.toFloat(), height.toFloat())
                    invalidate()
                }
            }

        var auraStrength: Float = 0.85f
            set(value) {
                val c = value.coerceIn(0f, 1.5f)
                if (field != c) {
                    field = c
                    rebuildShaders(width.toFloat(), height.toFloat())
                    invalidate()
                }
            }

        /**
         * True when Android 12+ (`API 31+`) clipped hardware background blur
         * (`Window.setBackgroundBlurRadius`) is actively blurring the live screen behind this
         * rounded surface. Opens glass fill translucency so blurred content refracts naturally.
         */
        var hardwareBlurActive: Boolean = false
            set(value) {
                if (field != value) {
                    field = value
                    rebuildShaders(width.toFloat(), height.toFloat())
                    invalidate()
                }
            }

        private fun resolvedSurfaceTopColor(): Int {
            if (!hardwareBlurActive) return palette.surfaceFillTop
            val targetAlpha = if (palette.isDark) 142 else 166
            return ColorUtils.setAlphaComponent(palette.surfaceFillTop, targetAlpha)
        }

        private fun resolvedSurfaceBottomColor(): Int {
            if (!hardwareBlurActive) return palette.surfaceFillBottom
            val targetAlpha = if (palette.isDark) 158 else 182
            return ColorUtils.setAlphaComponent(palette.surfaceFillBottom, targetAlpha)
        }

        /** `0f..1f` progressive Brick-Rose hold-to-stop ring drawn concentrically inside the rim. */
        var holdStopProgress: Float = 0f
            set(value) {
                val c = value.coerceIn(0f, 1f)
                if (field != c) {
                    field = c
                    invalidate()
                }
            }

        private val plateRect = RectF()
        private val rimRect = RectF()
        private val holdRect = RectF()
        private val fillPaint = Paint(Paint.ANTI_ALIAS_FLAG)
        private val auraPaint = Paint(Paint.ANTI_ALIAS_FLAG)
        private val rimPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
        }
        private val innerSheenPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
        }
        private val holdRingPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            strokeCap = Paint.Cap.ROUND
        }
        private var fallbackFillShader: LinearGradient? = null
        private var fallbackAuraShader: RadialGradient? = null
        private var rimShader: LinearGradient? = null
        private var innerSheenShader: LinearGradient? = null

        private val agslShader: Any? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            runCatching { RuntimeShader(AGSL_LIQUID_GLASS_PLATE) }.getOrNull()
        } else {
            null
        }

        init {
            setWillNotDraw(false)
            clipChildren = true
            clipToPadding = false
            clipToOutline = true
            outlineProvider = object : ViewOutlineProvider() {
                override fun getOutline(view: View, outline: Outline) {
                    val r = min(this@LiquidGlassSurfaceView.cornerRadiusPx, min(view.width, view.height) / 2f)
                    outline.setRoundRect(0, 0, view.width, view.height, r.coerceAtLeast(0f))
                }
            }
        }

        private fun rebuildShaders(w: Float, h: Float) {
            if (w <= 1f || h <= 1f) {
                fallbackFillShader = null
                fallbackAuraShader = null
                rimShader = null
                innerSheenShader = null
                return
            }
            val auraColor = palette.statusColor(auraTone)
            fallbackFillShader = LinearGradient(
                0f, 0f, 0f, h,
                resolvedSurfaceTopColor(),
                resolvedSurfaceBottomColor(),
                Shader.TileMode.CLAMP
            )
            fallbackAuraShader = if (auraStrength > 0.02f) {
                val auraAlpha = ((if (palette.isDark) 44 else 28) * auraStrength).roundToInt().coerceIn(0, 90)
                RadialGradient(
                    min(w * 0.2f, dpF(context, 36f)),
                    h * 0.5f,
                    min(w, dpF(context, 150f)).coerceAtLeast(24f),
                    ColorUtils.setAlphaComponent(auraColor, auraAlpha),
                    Color.TRANSPARENT,
                    Shader.TileMode.CLAMP
                )
            } else {
                null
            }
            val auraTint = ColorUtils.blendARGB(
                palette.rimHighlight,
                auraColor,
                if (palette.isDark) 0.14f else 0.08f
            )
            // Uniform vertical soft hairline rim (no diagonal plastic reflection slash)
            rimShader = LinearGradient(
                0f, 0f, 0f, h,
                intArrayOf(auraTint, palette.rimMid, palette.rimShade),
                floatArrayOf(0f, 0.48f, 1f),
                Shader.TileMode.CLAMP
            )
            innerSheenShader = null
        }

        override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) {
            super.onSizeChanged(w, h, oldw, oldh)
            rebuildShaders(w.toFloat(), h.toFloat())
            invalidateOutline()
        }

        override fun onDraw(canvas: Canvas) {
            val w = width.toFloat()
            val h = height.toFloat()
            if (w <= 1f || h <= 1f) return
            val r = min(cornerRadiusPx, min(w, h) / 2f)
            plateRect.set(0f, 0f, w, h)
            val auraColor = palette.statusColor(auraTone)

            var drewShader = false
            val shader = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                agslShader as? RuntimeShader
            } else {
                null
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU && shader != null) {
                drewShader = runCatching {
                    shader.setFloatUniform("uSize", w, h)
                    shader.setFloatUniform("uRadius", r)
                    setHalf4Color(shader, "uTopColor", resolvedSurfaceTopColor())
                    setHalf4Color(shader, "uBottomColor", resolvedSurfaceBottomColor())
                    setHalf4Color(shader, "uAuraColor", auraColor)
                    shader.setFloatUniform("uAuraStrength", auraStrength)
                    shader.setFloatUniform("uIsDark", if (palette.isDark) 1f else 0f)
                    fillPaint.shader = shader
                    canvas.drawRoundRect(plateRect, r, r, fillPaint)
                    true
                }.getOrDefault(false)
            }

            if (!drewShader) {
                fillPaint.shader = fallbackFillShader
                canvas.drawRoundRect(plateRect, r, r, fillPaint)

                val cachedAura = fallbackAuraShader
                if (cachedAura != null) {
                    auraPaint.shader = cachedAura
                    canvas.drawRoundRect(plateRect, r, r, auraPaint)
                }
            }
        }

        override fun dispatchDraw(canvas: Canvas) {
            super.dispatchDraw(canvas)
            val w = width.toFloat()
            val h = height.toFloat()
            if (w <= 2f || h <= 2f) return
            val strokeW = dpF(context, 0.75f)
            val inset = strokeW * 0.5f
            val r = (min(cornerRadiusPx, min(w, h) / 2f) - inset).coerceAtLeast(0f)
            rimRect.set(inset, inset, w - inset, h - inset)

            // Restrained 0.75dp uniform soft frosted hairline border (zero diagonal specular glare)
            rimPaint.strokeWidth = strokeW
            rimPaint.shader = rimShader
            canvas.drawRoundRect(rimRect, r, r, rimPaint)

            // Progressive 1-second hold-to-stop Brick-Rose ring
            if (holdStopProgress > 0.01f) {
                val ringW = dpF(context, 2.8f)
                val ringInset = ringW * 0.75f
                holdRect.set(ringInset, ringInset, w - ringInset, h - ringInset)
                holdRingPaint.strokeWidth = ringW
                holdRingPaint.color = palette.rose
                canvas.drawArc(holdRect, -90f, 360f * holdStopProgress, false, holdRingPaint)
            }
        }

        private fun setHalf4Color(shader: RuntimeShader, name: String, color: Int) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                val a = Color.alpha(color) / 255f
                val r = Color.red(color) / 255f
                val g = Color.green(color) / 255f
                val b = Color.blue(color) / 255f
                shader.setFloatUniform(name, r, g, b, a)
            }
        }
    }

    /**
     * Concentric circular Liquid Glass action disc (`36dp` visual disc centered inside a generous
     * `44-48dp` touch target) with crisp custom vector glyph rendering and spring press feedback.
     */
    class ConcentricDiscButton private constructor(
        context: Context,
        attrs: AttributeSet?,
        defStyleAttr: Int,
        palette: GlassPalette,
        glyph: Glyph,
        isDestructive: Boolean,
        discDiameterDp: Float
    ) : View(context, attrs, defStyleAttr) {

        @JvmOverloads
        constructor(
            context: Context,
            attrs: AttributeSet? = null,
            defStyleAttr: Int = 0
        ) : this(context, attrs, defStyleAttr, readPalette(context), Glyph.MORE, false, 36f)

        constructor(
            context: Context,
            palette: GlassPalette,
            glyph: Glyph,
            isDestructive: Boolean = false,
            discDiameterDp: Float = 36f
        ) : this(context, null, 0, palette, glyph, isDestructive, discDiameterDp)

        var palette: GlassPalette = palette
            set(value) {
                field = value
                invalidate()
            }

        var glyph: Glyph = glyph
            set(value) {
                if (field != value) {
                    field = value
                    invalidate()
                }
            }

        var isDestructive: Boolean = isDestructive
            set(value) {
                if (field != value) {
                    field = value
                    invalidate()
                }
            }

        var isHighlighted: Boolean = false
            set(value) {
                if (field != value) {
                    field = value
                    invalidate()
                }
            }

        var isPrimarySolid: Boolean = false
            set(value) {
                if (field != value) {
                    field = value
                    invalidate()
                }
            }

        var highlightColorOverride: Int? = null
            set(value) {
                if (field != value) {
                    field = value
                    invalidate()
                }
            }

        var discDiameterDp: Float = discDiameterDp
            set(value) {
                field = value
                invalidate()
            }

        var rejectObscuredTouches: Boolean = true

        private var pressedVisual = false
        private val discPaint = Paint(Paint.ANTI_ALIAS_FLAG)
        private val strokePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
        }
        private val glyphPaint = Paint(Paint.ANTI_ALIAS_FLAG)

        override fun onFilterTouchEventForSecurity(event: MotionEvent): Boolean {
            if (rejectObscuredTouches) {
                val flags = event.flags
                val obscured = (flags and MotionEvent.FLAG_WINDOW_IS_OBSCURED) != 0 ||
                    (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q &&
                        (flags and MotionEvent.FLAG_WINDOW_IS_PARTIALLY_OBSCURED) != 0)
                if (obscured) return false
            }
            return super.onFilterTouchEventForSecurity(event)
        }

        override fun setPressed(pressed: Boolean) {
            super.setPressed(pressed)
            if (pressedVisual != pressed) {
                pressedVisual = pressed
                animate()
                    .scaleX(if (pressed) 0.91f else 1f)
                    .scaleY(if (pressed) 0.91f else 1f)
                    .setDuration(if (pressed) 90L else 150L)
                    .start()
                invalidate()
            }
        }

        override fun onDraw(canvas: Canvas) {
            val cx = width / 2f
            val cy = height / 2f
            val radius = min(dpF(context, discDiameterDp) / 2f, min(width, height) / 2f - dpF(context, 1f))
            if (radius <= 2f) return

            val tintBase = when {
                isDestructive -> palette.rose
                highlightColorOverride != null -> highlightColorOverride!!
                isHighlighted -> palette.amber
                else -> palette.inkPrimary
            }

            val fillColor = when {
                isPrimarySolid -> ColorUtils.setAlphaComponent(
                    highlightColorOverride ?: palette.accent,
                    if (pressedVisual) 215 else 245
                )
                isDestructive -> ColorUtils.setAlphaComponent(
                    palette.rose,
                    if (pressedVisual) 68 else if (palette.isDark) 48 else 34
                )
                isHighlighted || highlightColorOverride != null -> ColorUtils.setAlphaComponent(
                    tintBase,
                    if (pressedVisual) 66 else if (palette.isDark) 48 else 34
                )
                else -> if (pressedVisual) {
                    ColorUtils.setAlphaComponent(palette.inkPrimary, if (palette.isDark) 48 else 28)
                } else {
                    palette.innerPillFill
                }
            }

            val strokeColor = when {
                isPrimarySolid -> ColorUtils.setAlphaComponent(Color.WHITE, 96)
                isDestructive -> ColorUtils.setAlphaComponent(palette.rose, if (palette.isDark) 130 else 96)
                isHighlighted || highlightColorOverride != null ->
                    ColorUtils.setAlphaComponent(tintBase, if (palette.isDark) 132 else 98)
                else -> palette.innerPillStroke
            }

            discPaint.color = fillColor
            canvas.drawCircle(cx, cy, radius, discPaint)

            strokePaint.strokeWidth = dpF(context, 0.75f)
            strokePaint.color = strokeColor
            canvas.drawCircle(cx, cy, radius - strokePaint.strokeWidth * 0.5f, strokePaint)

            val iconColor = when {
                isPrimarySolid -> Color.WHITE
                isDestructive -> palette.rose
                highlightColorOverride != null -> highlightColorOverride!!
                isHighlighted -> palette.amber
                else -> palette.inkPrimary
            }
            drawGlyph(canvas, glyph, cx, cy, radius * 0.88f, iconColor, glyphPaint, dpF(context, 1.85f))
        }
    }

    /**
     * Live breathing Brand & State Medallion rendered at the left end of the Capsule AND inside
     * the Edge-Docked Liquid Glass Orb. Supports real target App Icons (`Drawable` / `Bitmap`)
     * framed in a jewel-like squircle with an animated status ring.
     */
    class StateMedallionView private constructor(
        context: Context,
        attrs: AttributeSet?,
        defStyleAttr: Int,
        palette: GlassPalette
    ) : View(context, attrs, defStyleAttr) {

        @JvmOverloads
        constructor(
            context: Context,
            attrs: AttributeSet? = null,
            defStyleAttr: Int = 0
        ) : this(context, attrs, defStyleAttr, readPalette(context))

        constructor(
            context: Context,
            palette: GlassPalette
        ) : this(context, null, 0, palette)

        var palette: GlassPalette = palette
            set(value) {
                field = value
                invalidate()
            }

        var tone: StatusTone = StatusTone.ACTIVE
            set(value) {
                if (field != value) {
                    field = value
                    invalidate()
                }
            }

        var appIcon: Drawable? = null
            set(value) {
                field = value
                invalidate()
            }

        var pulsePhase: Float = 0f
            set(value) {
                field = value
                invalidate()
            }

        var medallionDiameterDp: Float = 34f

        /**
         * When true, renders a minimal Apple Intelligence luminous breathing dot (pure soft radial
         * glow + crisp pearl-tinted core, zero heavy outer circle or orbiting dot) for the ultra-sleek
         * 38dp floating capsule. Defaults to `false` so docked orbs and existing callers keep full emblem.
         */
        var minimalDotMode: Boolean = false
            set(value) {
                if (field != value) {
                    field = value
                    invalidate()
                }
            }

        private val bgPaint = Paint(Paint.ANTI_ALIAS_FLAG)
        private val ringPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            strokeCap = Paint.Cap.ROUND
        }
        private val glyphPaint = Paint(Paint.ANTI_ALIAS_FLAG)
        private val iconClipPath = Path()
        private val iconRect = RectF()

        override fun onDraw(canvas: Canvas) {
            val cx = width / 2f
            val cy = height / 2f
            val r = min(dpF(context, medallionDiameterDp) / 2f, min(width, height) / 2f - dpF(context, 2f))
            if (r <= 2f) return

            val statusCol = palette.statusColor(tone)
            val breath = 0.5f + 0.5f * sin(pulsePhase * Math.PI.toFloat() * 2f)

            if (minimalDotMode) {
                // Ultra-clean Apple Intelligence breathing beacon (no clunky ring or double-dot)
                val coreR = dpF(context, 4.1f + 0.55f * breath)
                val haloR = dpF(context, 8.2f + 2.0f * breath)
                bgPaint.shader = RadialGradient(
                    cx,
                    cy,
                    haloR,
                    intArrayOf(
                        ColorUtils.setAlphaComponent(statusCol, (115 + 55 * breath).roundToInt()),
                        ColorUtils.setAlphaComponent(statusCol, (34 + 24 * breath).roundToInt()),
                        Color.TRANSPARENT
                    ),
                    floatArrayOf(0f, 0.52f, 1f),
                    Shader.TileMode.CLAMP
                )
                canvas.drawCircle(cx, cy, haloR, bgPaint)
                bgPaint.shader = null
                bgPaint.color = statusCol
                canvas.drawCircle(cx, cy, coreR, bgPaint)
                // Tiny pearlescent specular pinpoint at top-center of core dot
                bgPaint.color = Color.argb(170, 255, 255, 255)
                canvas.drawCircle(cx - coreR * 0.18f, cy - coreR * 0.24f, coreR * 0.34f, bgPaint)
                return
            }

            // Outer breathing halo when actively executing or waiting
            if (tone == StatusTone.ACTIVE || tone == StatusTone.TAKEOVER || tone == StatusTone.WAITING) {
                val haloR = r + dpF(context, 1.4f + 1.8f * breath)
                bgPaint.color = ColorUtils.setAlphaComponent(statusCol, (26 + 32 * breath).roundToInt())
                canvas.drawCircle(cx, cy, haloR, bgPaint)
            }

            // Inner frosted medallion core
            bgPaint.color = ColorUtils.setAlphaComponent(
                statusCol,
                if (palette.isDark) 42 else 28
            )
            canvas.drawCircle(cx, cy, r, bgPaint)

            val icon = appIcon
            if (icon != null && (tone == StatusTone.ACTIVE || tone == StatusTone.TAKEOVER)) {
                // Draw real target app icon clipped cleanly inside concentric circle + live status ring
                val inset = dpF(context, 3.2f)
                val ir = (r - inset).coerceAtLeast(4f)
                iconRect.set(cx - ir, cy - ir, cx + ir, cy + ir)
                canvas.withSave {
                    iconClipPath.reset()
                    iconClipPath.addCircle(cx, cy, ir, Path.Direction.CW)
                    clipPath(iconClipPath)
                    icon.setBounds(
                        iconRect.left.roundToInt(),
                        iconRect.top.roundToInt(),
                        iconRect.right.roundToInt(),
                        iconRect.bottom.roundToInt()
                    )
                    icon.draw(this)
                }

                // Rotating / breathing luminous arc around the app icon
                ringPaint.strokeWidth = dpF(context, 1.8f)
                ringPaint.color = ColorUtils.setAlphaComponent(statusCol, 225)
                val startAngle = pulsePhase * 360f - 90f
                canvas.drawArc(
                    cx - r,
                    cy - r,
                    cx + r,
                    cy + r,
                    startAngle,
                    230f,
                    false,
                    ringPaint
                )
            } else {
                // Crisp semantic vector state badge
                ringPaint.strokeWidth = dpF(context, 1.45f)
                ringPaint.color = ColorUtils.setAlphaComponent(statusCol, if (palette.isDark) 175 else 145)
                canvas.drawCircle(cx, cy, r - ringPaint.strokeWidth * 0.5f, ringPaint)

                when (tone) {
                    StatusTone.PAUSED -> {
                        drawGlyph(canvas, Glyph.PAUSE, cx, cy, r * 0.84f, statusCol, glyphPaint, dpF(context, 2f))
                    }
                    StatusTone.COMPLETED -> {
                        drawGlyph(canvas, Glyph.CHECK, cx, cy, r * 0.86f, statusCol, glyphPaint, dpF(context, 2.1f))
                    }
                    StatusTone.STOPPED -> {
                        drawGlyph(canvas, Glyph.STOP, cx, cy, r * 0.80f, statusCol, glyphPaint, dpF(context, 2f))
                    }
                    StatusTone.WAITING -> {
                        // Animated 3-dot wave
                        val dotR = dpF(context, 1.9f)
                        val gap = dpF(context, 4.8f)
                        glyphPaint.style = Paint.Style.FILL
                        for (i in -1..1) {
                            val phaseOffset = ((pulsePhase + (i + 1) * 0.22f) % 1f)
                            val lift = sin(phaseOffset * Math.PI.toFloat() * 2f) * dpF(context, 1.8f)
                            val alpha = (145 + 110 * (0.5f + 0.5f * cos(phaseOffset * Math.PI.toFloat() * 2f))).roundToInt()
                            glyphPaint.color = ColorUtils.setAlphaComponent(statusCol, alpha.coerceIn(90, 255))
                            canvas.drawCircle(cx + i * gap, cy - lift, dotR, glyphPaint)
                        }
                    }
                    else -> {
                        // Signature GrassBag Liquid Spark / Orbit emblem
                        glyphPaint.style = Paint.Style.FILL
                        glyphPaint.color = statusCol
                        val coreR = dpF(context, 3.6f + 0.8f * breath)
                        canvas.drawCircle(cx, cy, coreR, glyphPaint)

                        val orbitAngle = (pulsePhase * Math.PI * 2.0).toFloat()
                        val orbitR = r * 0.54f
                        val ox = cx + cos(orbitAngle) * orbitR
                        val oy = cy + sin(orbitAngle) * orbitR
                        glyphPaint.color = ColorUtils.setAlphaComponent(statusCol, 210)
                        canvas.drawCircle(ox, oy, dpF(context, 2.0f), glyphPaint)
                    }
                }
            }
        }
    }

    /**
     * Precision vector glyph renderer — zero emoji dependencies, crisp sub-pixel geometry across
     * all Android OEM fonts and DPIs.
     */
    fun drawGlyph(
        canvas: Canvas,
        glyph: Glyph,
        cx: Float,
        cy: Float,
        scaleRadius: Float,
        color: Int,
        paint: Paint,
        strokeWidthPx: Float
    ) {
        paint.shader = null
        paint.color = color
        paint.strokeWidth = strokeWidthPx
        paint.strokeCap = Paint.Cap.ROUND
        paint.strokeJoin = Paint.Join.ROUND

        val s = scaleRadius * 0.52f
        when (glyph) {
            Glyph.PAUSE -> {
                paint.style = Paint.Style.FILL
                val barW = (strokeWidthPx * 1.35f).coerceAtLeast(2.4f)
                val barH = s * 1.48f
                val gap = s * 0.44f
                val rr = barW * 0.5f
                canvas.drawRoundRect(cx - gap - barW, cy - barH / 2f, cx - gap, cy + barH / 2f, rr, rr, paint)
                canvas.drawRoundRect(cx + gap, cy - barH / 2f, cx + gap + barW, cy + barH / 2f, rr, rr, paint)
            }
            Glyph.PLAY -> {
                paint.style = Paint.Style.FILL
                val path = Path().apply {
                    val shift = s * 0.14f
                    moveTo(cx - s * 0.58f + shift, cy - s * 0.78f)
                    lineTo(cx + s * 0.78f + shift, cy)
                    lineTo(cx - s * 0.58f + shift, cy + s * 0.78f)
                    close()
                }
                canvas.drawPath(path, paint)
            }
            Glyph.STOP -> {
                paint.style = Paint.Style.FILL
                val half = s * 0.66f
                val rr = half * 0.34f
                canvas.drawRoundRect(cx - half, cy - half, cx + half, cy + half, rr, rr, paint)
            }
            Glyph.CHEVRON_UP -> {
                paint.style = Paint.Style.STROKE
                val path = Path().apply {
                    moveTo(cx - s * 0.68f, cy + s * 0.28f)
                    lineTo(cx, cy - s * 0.38f)
                    lineTo(cx + s * 0.68f, cy + s * 0.28f)
                }
                canvas.drawPath(path, paint)
            }
            Glyph.CHEVRON_DOWN -> {
                paint.style = Paint.Style.STROKE
                val path = Path().apply {
                    moveTo(cx - s * 0.68f, cy - s * 0.28f)
                    lineTo(cx, cy + s * 0.38f)
                    lineTo(cx + s * 0.68f, cy - s * 0.28f)
                }
                canvas.drawPath(path, paint)
            }
            Glyph.BACK -> {
                paint.style = Paint.Style.STROKE
                val path = Path().apply {
                    moveTo(cx + s * 0.34f, cy - s * 0.72f)
                    lineTo(cx - s * 0.38f, cy)
                    lineTo(cx + s * 0.34f, cy + s * 0.72f)
                }
                canvas.drawPath(path, paint)
            }
            Glyph.HOME -> {
                paint.style = Paint.Style.STROKE
                val path = Path().apply {
                    moveTo(cx - s * 0.78f, cy - s * 0.04f)
                    lineTo(cx, cy - s * 0.78f)
                    lineTo(cx + s * 0.78f, cy - s * 0.04f)
                    moveTo(cx - s * 0.54f, cy - s * 0.14f)
                    lineTo(cx - s * 0.54f, cy + s * 0.68f)
                    lineTo(cx + s * 0.54f, cy + s * 0.68f)
                    lineTo(cx + s * 0.54f, cy - s * 0.14f)
                }
                canvas.drawPath(path, paint)
            }
            Glyph.COLLAPSE_ORB -> {
                // Inward arrow + docked circle dot
                paint.style = Paint.Style.STROKE
                canvas.drawCircle(cx - s * 0.42f, cy, s * 0.36f, paint)
                val path = Path().apply {
                    moveTo(cx + s * 0.76f, cy)
                    lineTo(cx + s * 0.14f, cy)
                    moveTo(cx + s * 0.42f, cy - s * 0.32f)
                    lineTo(cx + s * 0.12f, cy)
                    lineTo(cx + s * 0.42f, cy + s * 0.32f)
                }
                canvas.drawPath(path, paint)
            }
            Glyph.EXPAND_FULL, Glyph.RESIZE -> {
                paint.style = Paint.Style.STROKE
                val path = Path().apply {
                    // Top-right expand corner
                    moveTo(cx + s * 0.16f, cy - s * 0.68f)
                    lineTo(cx + s * 0.68f, cy - s * 0.68f)
                    lineTo(cx + s * 0.68f, cy - s * 0.16f)
                    moveTo(cx + s * 0.65f, cy - s * 0.65f)
                    lineTo(cx + s * 0.12f, cy - s * 0.12f)
                    // Bottom-left expand corner
                    moveTo(cx - s * 0.16f, cy + s * 0.68f)
                    lineTo(cx - s * 0.68f, cy + s * 0.68f)
                    lineTo(cx - s * 0.68f, cy + s * 0.16f)
                    moveTo(cx - s * 0.65f, cy + s * 0.65f)
                    lineTo(cx - s * 0.12f, cy + s * 0.12f)
                }
                canvas.drawPath(path, paint)
            }
            Glyph.HANDOFF_MAIN -> {
                // External screen arrow (pop out to main screen)
                paint.style = Paint.Style.STROKE
                val box = RectF(cx - s * 0.68f, cy - s * 0.42f, cx + s * 0.36f, cy + s * 0.68f)
                canvas.drawRoundRect(box, s * 0.22f, s * 0.22f, paint)
                val arrow = Path().apply {
                    moveTo(cx + s * 0.08f, cy - s * 0.68f)
                    lineTo(cx + s * 0.72f, cy - s * 0.68f)
                    lineTo(cx + s * 0.72f, cy - s * 0.04f)
                    moveTo(cx + s * 0.70f, cy - s * 0.66f)
                    lineTo(cx - s * 0.08f, cy + s * 0.12f)
                }
                canvas.drawPath(arrow, paint)
            }
            Glyph.TAKEOVER_TOUCH -> {
                // Concentric touch ripple + finger pointer dot
                paint.style = Paint.Style.STROKE
                canvas.drawArc(
                    cx - s * 0.66f,
                    cy - s * 0.72f,
                    cx + s * 0.66f,
                    cy + s * 0.60f,
                    -155f,
                    130f,
                    false,
                    paint
                )
                val stem = Path().apply {
                    moveTo(cx, cy - s * 0.24f)
                    lineTo(cx, cy + s * 0.72f)
                }
                canvas.drawPath(stem, paint)
                paint.style = Paint.Style.FILL
                canvas.drawCircle(cx, cy - s * 0.24f, strokeWidthPx * 1.15f, paint)
            }
            Glyph.KEYBOARD -> {
                paint.style = Paint.Style.STROKE
                val r = RectF(cx - s * 0.78f, cy - s * 0.50f, cx + s * 0.78f, cy + s * 0.54f)
                canvas.drawRoundRect(r, s * 0.2f, s * 0.2f, paint)
                canvas.drawLine(cx - s * 0.36f, cy + s * 0.22f, cx + s * 0.36f, cy + s * 0.22f, paint)
                paint.style = Paint.Style.FILL
                val dot = strokeWidthPx * 0.62f
                canvas.drawCircle(cx - s * 0.38f, cy - s * 0.12f, dot, paint)
                canvas.drawCircle(cx, cy - s * 0.12f, dot, paint)
                canvas.drawCircle(cx + s * 0.38f, cy - s * 0.12f, dot, paint)
            }
            Glyph.SEND -> {
                // Crisp upward send arrow (iOS Messages / Apple Intelligence style)
                paint.style = Paint.Style.STROKE
                val path = Path().apply {
                    moveTo(cx, cy + s * 0.68f)
                    lineTo(cx, cy - s * 0.62f)
                    moveTo(cx - s * 0.52f, cy - s * 0.10f)
                    lineTo(cx, cy - s * 0.64f)
                    lineTo(cx + s * 0.52f, cy - s * 0.10f)
                }
                canvas.drawPath(path, paint)
            }
            Glyph.CLOSE -> {
                paint.style = Paint.Style.STROKE
                canvas.drawLine(cx - s * 0.56f, cy - s * 0.56f, cx + s * 0.56f, cy + s * 0.56f, paint)
                canvas.drawLine(cx + s * 0.56f, cy - s * 0.56f, cx - s * 0.56f, cy + s * 0.56f, paint)
            }
            Glyph.CHECK -> {
                paint.style = Paint.Style.STROKE
                val path = Path().apply {
                    moveTo(cx - s * 0.64f, cy + s * 0.04f)
                    lineTo(cx - s * 0.14f, cy + s * 0.54f)
                    lineTo(cx + s * 0.68f, cy - s * 0.46f)
                }
                canvas.drawPath(path, paint)
            }
            Glyph.MORE -> {
                paint.style = Paint.Style.FILL
                val dot = strokeWidthPx * 0.85f
                canvas.drawCircle(cx - s * 0.58f, cy, dot, paint)
                canvas.drawCircle(cx, cy, dot, paint)
                canvas.drawCircle(cx + s * 0.58f, cy, dot, paint)
            }
        }
    }
}
