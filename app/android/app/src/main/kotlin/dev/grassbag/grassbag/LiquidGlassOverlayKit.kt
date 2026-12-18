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

    enum class RimGlowMode {
        NONE,
        SIRI_RUNNING,
        TAKEOVER_AMBER
    }

    enum class Glyph {
        PAUSE,
        PLAY,
        STOP,
        COLLAPSE_ORB,
        MINIMIZE_PILL,
        PIP_RESTORE,
        EXPAND_FULL,
        CHEVRON_UP,
        CHEVRON_DOWN,
        BACK,
        HOME,
        HANDOFF_MAIN,
        TAKEOVER_TOUCH,
        TAKEOVER_HAND,
        HAND_BACK_AI,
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
            Color.argb(30, 255, 255, 255)
        } else {
            Color.argb(20, 12, 28, 48)
        }
        val innerPillStroke = if (isDark) {
            Color.argb(46, 255, 255, 255)
        } else {
            Color.argb(26, 15, 29, 44)
        }

        // Apple iOS 27 optical specular rim tokens (delicate glass catchlight, zero harsh white box)
        val rimHighlight = if (isDark) {
            Color.argb(122, 248, 252, 255)
        } else {
            Color.argb(242, 255, 255, 255)
        }
        val rimMid = if (isDark) {
            Color.argb(42, 224, 238, 255)
        } else {
            Color.argb(46, 255, 255, 255)
        }
        val rimShade = if (isDark) {
            Color.argb(34, 210, 228, 248)
        } else {
            Color.argb(38, 16, 32, 52)
        }
        val hairlineDivider = if (isDark) {
            Color.argb(34, 230, 244, 255)
        } else {
            Color.argb(26, 15, 32, 48)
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

    // Android 13+ (API 33+) App-parity Apple WWDC25 Continuous Superellipse Liquid Glass shader
    // (1:1 optical port of GrassBag's `grassbag_liquid_glass_web.frag` PATH B over live hardware blur):
    // - Exact Continuous Superellipse SDF + analytical surface normal gradient
    // - Schlick Fresnel grazing-angle bevel luminosity
    // - Dual-lobe opposite-corner optical specular rim catchlight
    // - Subtle prismatic RGB chromatic edge dispersion along curved glass bevel
    // - Curved upper meniscus skylight + subtle lower glass-thickness depth
    // Renders solely on the background plate so child typography & icons stay 100% razor-sharp!
    private const val AGSL_LIQUID_GLASS_PLATE = """
        uniform float2 uSize;
        uniform float uRadius;
        uniform half4 uTopColor;
        uniform half4 uBottomColor;
        uniform half4 uAuraColor;
        uniform float uAuraStrength;
        uniform float uIsDark;

        float sdSuperellipse(float2 coord, float2 halfSize, float radius) {
            float minHalf = min(halfSize.x, halfSize.y);
            float r = clamp(radius, 0.0, minHalf);
            float zone = min(r * 1.528665, minHalf);
            float2 q = abs(coord) - (halfSize - float2(zone));
            if (q.x <= 0.0 || q.y <= 0.0) {
                return max(q.x, q.y) - zone;
            }
            if (r >= minHalf - 0.5) {
                return length(q) - r;
            }
            float ratio = clamp(0.29289322 * r / max(zone, 0.001), 0.02, 0.29289322);
            float n = clamp(-0.69314718 / log(1.0 - ratio), 2.0, 4.0);
            float2 m = max(q / max(zone, 0.001), float2(0.0001));
            float pNorm = pow(pow(m.x, n) + pow(m.y, n), 1.0 / n);
            return (pNorm - 1.0) * zone;
        }

        float2 gradSuperellipse(float2 coord, float2 halfSize, float radius) {
            float minHalf = min(halfSize.x, halfSize.y);
            float r = clamp(radius, 0.0, minHalf);
            float zone = min(r * 1.528665, minHalf);
            float2 sgn = float2(coord.x < 0.0 ? -1.0 : 1.0, coord.y < 0.0 ? -1.0 : 1.0);
            float2 q = abs(coord) - (halfSize - float2(zone));
            if (q.x > 0.0 && q.y > 0.0) {
                if (r >= minHalf - 0.5) {
                    return sgn * normalize(q);
                }
                float ratio = clamp(0.29289322 * r / max(zone, 0.001), 0.02, 0.29289322);
                float n = clamp(-0.69314718 / log(1.0 - ratio), 2.0, 4.0);
                float2 m = max(q, float2(0.0)) / max(zone, 0.001);
                float2 g = float2(
                    m.x > 0.0001 ? pow(m.x, n - 1.0) : 0.0,
                    m.y > 0.0001 ? pow(m.y, n - 1.0) : 0.0
                );
                float gLen = length(g);
                return sgn * (gLen > 0.0001 ? g / gLen : float2(0.70710678));
            }
            float gx = step(q.y, q.x);
            return sgn * float2(gx, 1.0 - gx);
        }

        half4 main(float2 fragCoord) {
            float2 halfSize = uSize * 0.5;
            float minHalf = min(halfSize.x, halfSize.y);
            float r = min(uRadius, minHalf);
            float2 p = fragCoord - halfSize;
            float sd = sdSuperellipse(p, halfSize, r);
            if (sd > 0.8) {
                return half4(0.0);
            }
            float shapeAlpha = smoothstep(0.8, -0.8, sd);
            float insetPx = max(0.0, -sd);
            float2 nrm = gradSuperellipse(p, halfSize, r);

            // Base crystal-translucent substrate (premultiplied SrcOver composition over live blur)
            float v = clamp(fragCoord.y / max(uSize.y, 1.0), 0.0, 1.0);
            half4 body = mix(uTopColor, uBottomColor, half(v));

            // Whisper ambient status mist near left beacon
            float2 auraOrigin = float2(min(uSize.x * 0.14, 34.0), min(uSize.y * 0.5, 42.0));
            float auraDist = length(fragCoord - auraOrigin) / max(min(uSize.x, 160.0), 48.0);
            float auraFalloff = exp(-auraDist * 2.4) * uAuraStrength;
            body.rgb = mix(body.rgb, uAuraColor.rgb, half(clamp(auraFalloff, 0.0, 0.16)));

            float3 pmRgb = float3(body.rgb) * float(body.a);
            float pmA = float(body.a);

            // 1. Schlick Fresnel curved-bevel luminosity (opposite-corner optical light axis)
            float2 hlDir = normalize(float2(-0.58, -0.81));
            float bevelSpan = clamp(minHalf * 0.44, 14.0, 44.0);
            float bevelT = clamp(1.0 - (insetPx / max(bevelSpan, 1.0)), 0.0, 1.0);
            float hlDot = dot(nrm, hlDir);
            float dirMatch = pow(max(abs(hlDot), 0.0001), 1.55);
            float fresnel = pow(max(bevelT, 0.0001), 2.5) * (0.26 + 0.74 * dirMatch);
            float fAlpha = clamp(fresnel * (uIsDark > 0.5 ? 0.22 : 0.28), 0.0, 0.48);
            pmRgb = pmRgb * (1.0 - fAlpha) + float3(fAlpha);
            pmA = pmA + fAlpha * (1.0 - pmA);

            // 2. Curved upper meniscus skylight catchlight
            float xFade = 1.0 - smoothstep(0.70, 1.0, abs(p.x) / max(halfSize.x, 1.0)) * 0.42;
            float topArc = (1.0 - smoothstep(0.0, 0.28, v)) * xFade;
            float tAlpha = clamp(topArc * (uIsDark > 0.5 ? 0.095 : 0.17), 0.0, 0.36);
            pmRgb = pmRgb * (1.0 - tAlpha) + float3(tAlpha);
            pmA = pmA + tAlpha * (1.0 - pmA);

            // 3. Subtle optical RGB prismatic dispersion along curved grazing bevel
            float prismBand = (1.0 - smoothstep(0.8, 5.5, insetPx)) * smoothstep(0.0, 1.2, insetPx);
            float3 prismTint = hlDot >= 0.0
                ? float3(0.76, 0.92, 1.0)
                : float3(1.0, 0.86, 0.96);
            float pAlpha = clamp(prismBand * dirMatch * (uIsDark > 0.5 ? 0.14 : 0.11), 0.0, 0.22);
            pmRgb = pmRgb * (1.0 - pAlpha) + prismTint * pAlpha;
            pmA = pmA + pAlpha * (1.0 - pmA);

            // 4. Crisp dual-lobe directional specular hairline rim
            float rimMask = 1.0 - smoothstep(0.55, 2.35, insetPx);
            float hlPow = pow(max(abs(hlDot), 0.0001), 1.85);
            float baseHair = uIsDark > 0.5 ? 0.20 : 0.34;
            float rAlpha = clamp((baseHair + (1.0 - baseHair) * hlPow) * (uIsDark > 0.5 ? 0.62 : 0.84) * rimMask, 0.0, 0.92);
            float3 rimCol = uIsDark > 0.5 ? float3(0.96, 0.985, 1.0) : float3(1.0, 1.0, 1.0);
            pmRgb = pmRgb * (1.0 - rAlpha) + rimCol * rAlpha;
            pmA = pmA + rAlpha * (1.0 - pmA);

            // 5. Gentle lower glass-thickness depth tint in Light Mode for tactile elevation
            if (uIsDark < 0.5) {
                float botDepth = smoothstep(0.65, 1.0, v) * (1.0 - smoothstep(0.0, 3.0, insetPx));
                float bAlpha = botDepth * 0.09;
                pmRgb = pmRgb * (1.0 - bAlpha) + float3(0.08, 0.15, 0.26) * bAlpha;
                pmA = pmA + bAlpha * (1.0 - pmA);
            }

            return half4(half3(clamp(pmRgb, 0.0, 1.0)) * half(shapeAlpha), half(clamp(pmA, 0.0, 1.0) * shapeAlpha));
        }
    """

    // Android 13+ (API 33+) Refined Mini Apple Siri 5-Color Silk Edge Rim AGSL Shader.
    // Hugs the exact continuous superellipse perimeter of the floating PiP / Expanded glass frame
    // with a restrained 1.8–2.4dp luminous silk filament (or gentle warm-gold breathing aura during
    // pause / human takeover), returning half4(0.0) across the entire interior viewport.
    private const val AGSL_MINI_SIRI_RIM_GLOW = """
        uniform float2 uSize;
        uniform float uRadius;
        uniform float uPhase;
        uniform float uRimWidth;
        uniform float uMode;
        uniform float uIsDark;

        float sdSuperellipseRim(float2 coord, float2 halfSize, float radius) {
            float minHalf = min(halfSize.x, halfSize.y);
            float r = clamp(radius, 0.0, minHalf);
            float zone = min(r * 1.528665, minHalf);
            float2 q = abs(coord) - (halfSize - float2(zone));
            if (q.x <= 0.0 || q.y <= 0.0) {
                return max(q.x, q.y) - zone;
            }
            if (r >= minHalf - 0.5) {
                return length(q) - r;
            }
            float ratio = clamp(0.29289322 * r / max(zone, 0.001), 0.02, 0.29289322);
            float n = clamp(-0.69314718 / log(1.0 - ratio), 2.0, 4.0);
            float2 m = max(q / max(zone, 0.001), float2(0.0001));
            float pNorm = pow(pow(m.x, n) + pow(m.y, n), 1.0 / n);
            return (pNorm - 1.0) * zone;
        }

        float3 sampleSiri5(float phase) {
            float t = fract(phase) * 5.0;
            float f = fract(t);
            float s = f * f * (3.0 - 2.0 * f);
            float3 c0 = float3(0.302, 0.651, 1.000); // Electric Blue (#4DA6FF)
            float3 c1 = float3(0.220, 0.851, 0.961); // Ice Cyan (#38D9F5)
            float3 c2 = float3(0.659, 0.333, 0.969); // Vivid Violet (#A855F7)
            float3 c3 = float3(1.000, 0.369, 0.612); // Rose Magenta (#FF5E9C)
            float3 c4 = float3(1.000, 0.690, 0.404); // Warm Peach (#FFB067)
            if (t < 1.0) return mix(c0, c1, s);
            if (t < 2.0) return mix(c1, c2, s);
            if (t < 3.0) return mix(c2, c3, s);
            if (t < 4.0) return mix(c3, c4, s);
            return mix(c4, c0, s);
        }

        float3 sampleWarmGold(float phase) {
            float t = fract(phase) * 3.0;
            float f = fract(t);
            float s = f * f * (3.0 - 2.0 * f);
            float3 g0 = float3(0.961, 0.620, 0.043); // Warm Amber (#F59E0B)
            float3 g1 = float3(0.992, 0.827, 0.302); // Soft Champagne Gold (#FCD34D)
            float3 g2 = float3(0.984, 0.573, 0.235); // Warm Apricot (#FB923C)
            if (t < 1.0) return mix(g0, g1, s);
            if (t < 2.0) return mix(g1, g2, s);
            return mix(g2, g0, s);
        }

        half4 main(float2 fragCoord) {
            float2 halfSize = uSize * 0.5;
            float minHalf = min(halfSize.x, halfSize.y);
            float r = min(uRadius, minHalf);
            float2 p = fragCoord - halfSize;
            float sd = sdSuperellipseRim(p, halfSize, r);
            if (sd > 0.9) {
                return half4(0.0);
            }
            float inset = max(0.0, -sd);
            float feather = uRimWidth * 3.1;
            if (inset > feather) {
                return half4(0.0);
            }

            float edgeClip = smoothstep(0.9, -0.5, sd);
            float theta = atan(p.y, p.x);
            float angleNorm = (theta / 6.2831853) + 0.5;
            float breath = 0.5 + 0.5 * sin(uPhase * 6.2831853);

            float3 col;
            float coreAlpha;
            float haloAlpha;
            if (uMode > 0.5) {
                // Warm-Gold gentle breathing takeover rim
                float phase = angleNorm - uPhase * 0.45;
                col = sampleWarmGold(phase);
                float breathScale = 0.72 + 0.28 * breath;
                float coreMask = exp(-pow(inset / max(uRimWidth * 0.82, 0.8), 1.85) * 1.45);
                float haloMask = exp(-inset / max(uRimWidth * 1.65, 1.2))
                    * (1.0 - smoothstep(uRimWidth * 1.8, feather, inset));
                coreAlpha = coreMask * (uIsDark > 0.5 ? 0.84 : 0.78) * breathScale;
                haloAlpha = haloMask * (uIsDark > 0.5 ? 0.26 : 0.20) * breathScale;
                col = mix(col, float3(1.0, 0.97, 0.88), coreMask * 0.28);
            } else {
                // Restrained Apple Siri 5-color silk marquee rim
                float swirl = 0.03 * sin(theta * 2.0 + uPhase * 6.2831853);
                float phase = angleNorm - uPhase + swirl;
                float3 siriMain = sampleSiri5(phase);
                float3 siriAlt = sampleSiri5(phase + 0.16);
                float wave = 0.82 + 0.18 * sin(theta * 3.0 - uPhase * 6.2831853 * 2.0);
                float localCore = uRimWidth * (0.76 + 0.24 * wave);
                float coreMask = exp(-pow(inset / max(localCore * 0.82, 0.8), 1.85) * 1.55);
                float haloMask = exp(-inset / max(uRimWidth * 1.55, 1.2))
                    * (1.0 - smoothstep(uRimWidth * 1.7, feather, inset));
                float comet1 = pow(max(0.0, cos((angleNorm - uPhase * 1.35) * 6.2831853)), 16.0);
                float comet2 = pow(max(0.0, cos((angleNorm + uPhase * 0.85 + 0.5) * 6.2831853)), 18.0) * 0.70;
                float glint = (comet1 + comet2) * coreMask * 0.42;
                col = mix(siriAlt, siriMain, clamp(coreMask * 0.85 + 0.15, 0.0, 1.0));
                col = mix(col, float3(1.0, 0.99, 1.0), clamp(coreMask * 0.26 + glint, 0.0, 0.72));
                coreAlpha = coreMask * (uIsDark > 0.5 ? 0.86 : 0.80);
                haloAlpha = haloMask * (uIsDark > 0.5 ? 0.24 : 0.18);
                coreAlpha = clamp(coreAlpha + glint * 0.35, 0.0, 0.94);
            }

            float outA = clamp(haloAlpha + coreAlpha * (1.0 - haloAlpha * 0.35), 0.0, 0.95) * edgeClip;
            return half4(half3(clamp(col, 0.0, 1.0)) * half(outA), half(outA));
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
            // Ultra-clear low-opacity substrate matching GrassBag App's optical Liquid Glass
            // so Android 12+ hardware Gaussian blur refracts live colors vibrantly right through!
            val targetAlpha = if (palette.isDark) 96 else 118
            return ColorUtils.setAlphaComponent(palette.surfaceFillTop, targetAlpha)
        }

        private fun resolvedSurfaceBottomColor(): Int {
            if (!hardwareBlurActive) return palette.surfaceFillBottom
            val targetAlpha = if (palette.isDark) 116 else 136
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

        /** Opt-in delicate luminous edge rim mode (default [RimGlowMode.NONE] keeps PR #153 unchanged). */
        var rimGlowMode: RimGlowMode = RimGlowMode.NONE
            set(value) {
                if (field != value) {
                    field = value
                    invalidate()
                }
            }

        /** Continuous `0f..1f` animation phase driving [rimGlowMode] silk flow & gentle breathing. */
        var rimGlowPhase: Float = 0f
            set(value) {
                if (field != value) {
                    field = value
                    if (rimGlowMode != RimGlowMode.NONE) invalidate()
                }
            }

        /** Restrained silk edge rim filament width in dp (`1.8–2.4dp` recommended). */
        var rimGlowWidthDp: Float = 2.1f
            set(value) {
                val c = value.coerceIn(1.2f, 3.2f)
                if (field != c) {
                    field = c
                    if (rimGlowMode != RimGlowMode.NONE) invalidate()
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
        private val rimGlowFillPaint = Paint(Paint.ANTI_ALIAS_FLAG)
        private val rimGlowFallbackPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
        }
        private val rimGlowMatrix = android.graphics.Matrix()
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
        private val agslRimGlowShader: Any? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            runCatching { RuntimeShader(AGSL_MINI_SIRI_RIM_GLOW) }.getOrNull()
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
            // On API 33+ when AGSL optical shader is active, keep only a whisper-fine outer bevel
            // so the GPU directional specular rim & prismatic dispersion shine cleanly without clutter.
            val hasAgslRim = Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU && agslShader != null
            val strokeW = dpF(context, if (hasAgslRim) 0.5f else 0.75f)
            val inset = strokeW * 0.5f
            val r = (min(cornerRadiusPx, min(w, h) / 2f) - inset).coerceAtLeast(0f)
            rimRect.set(inset, inset, w - inset, h - inset)

            rimPaint.strokeWidth = strokeW
            rimPaint.shader = rimShader
            rimPaint.alpha = when {
                rimGlowMode != RimGlowMode.NONE -> if (hasAgslRim) 90 else 140
                hasAgslRim -> 145
                else -> 255
            }
            canvas.drawRoundRect(rimRect, r, r, rimPaint)
            rimPaint.alpha = 255

            // Opt-in delicate Apple Siri / Warm-Gold luminous edge rim (zero interior washout)
            if (rimGlowMode != RimGlowMode.NONE) {
                val outerR = min(cornerRadiusPx, min(w, h) / 2f)
                val glowW = dpF(context, rimGlowWidthDp)
                var drewAgslGlow = false
                val gShader = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    agslRimGlowShader as? RuntimeShader
                } else {
                    null
                }
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU && gShader != null) {
                    drewAgslGlow = runCatching {
                        gShader.setFloatUniform("uSize", w, h)
                        gShader.setFloatUniform("uRadius", outerR)
                        gShader.setFloatUniform("uPhase", rimGlowPhase)
                        gShader.setFloatUniform("uRimWidth", glowW)
                        gShader.setFloatUniform("uMode", if (rimGlowMode == RimGlowMode.TAKEOVER_AMBER) 1f else 0f)
                        gShader.setFloatUniform("uIsDark", if (palette.isDark) 1f else 0f)
                        rimGlowFillPaint.shader = gShader
                        plateRect.set(0f, 0f, w, h)
                        canvas.drawRoundRect(plateRect, outerR, outerR, rimGlowFillPaint)
                        true
                    }.getOrDefault(false)
                }
                if (!drewAgslGlow) {
                    val colors = if (rimGlowMode == RimGlowMode.TAKEOVER_AMBER) {
                        intArrayOf(
                            Color.parseColor("#F59E0B"),
                            Color.parseColor("#FCD34D"),
                            Color.parseColor("#FB923C"),
                            Color.parseColor("#F59E0B")
                        )
                    } else {
                        intArrayOf(
                            Color.parseColor("#4DA6FF"),
                            Color.parseColor("#38D9F5"),
                            Color.parseColor("#A855F7"),
                            Color.parseColor("#FF5E9C"),
                            Color.parseColor("#FFB067"),
                            Color.parseColor("#4DA6FF")
                        )
                    }
                    val sweep = android.graphics.SweepGradient(w * 0.5f, h * 0.5f, colors, null)
                    rimGlowMatrix.setRotate(rimGlowPhase * 360f, w * 0.5f, h * 0.5f)
                    sweep.setLocalMatrix(rimGlowMatrix)
                    val gInset = glowW * 0.55f
                    val gr = (outerR - gInset).coerceAtLeast(0f)
                    rimRect.set(gInset, gInset, w - gInset, h - gInset)
                    rimGlowFallbackPaint.shader = sweep
                    rimGlowFallbackPaint.strokeWidth = glowW
                    val breath = 0.78f + 0.22f * (0.5f + 0.5f * sin(rimGlowPhase * Math.PI.toFloat() * 2f))
                    rimGlowFallbackPaint.alpha = if (rimGlowMode == RimGlowMode.TAKEOVER_AMBER) {
                        (200 * breath).roundToInt().coerceIn(110, 230)
                    } else {
                        if (palette.isDark) 210 else 190
                    }
                    canvas.drawRoundRect(rimRect, gr, gr, rimGlowFallbackPaint)
                    rimGlowFallbackPaint.shader = null
                }
            }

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
                isPrimarySolid -> ColorUtils.setAlphaComponent(Color.WHITE, 110)
                isDestructive -> ColorUtils.setAlphaComponent(palette.rose, if (palette.isDark) 115 else 88)
                isHighlighted || highlightColorOverride != null ->
                    ColorUtils.setAlphaComponent(tintBase, if (palette.isDark) 124 else 92)
                else -> ColorUtils.setAlphaComponent(palette.innerPillStroke, if (palette.isDark) 34 else 22)
            }

            discPaint.color = fillColor
            canvas.drawCircle(cx, cy, radius, discPaint)

            strokePaint.strokeWidth = dpF(context, 0.6f)
            strokePaint.color = strokeColor
            canvas.drawCircle(cx, cy, radius - strokePaint.strokeWidth * 0.5f, strokePaint)

            val iconColor = when {
                isPrimarySolid -> Color.WHITE
                isDestructive -> palette.rose
                highlightColorOverride != null -> highlightColorOverride!!
                isHighlighted -> palette.amber
                else -> palette.inkPrimary
            }
            drawGlyph(canvas, glyph, cx, cy, radius * 0.90f, iconColor, glyphPaint, dpF(context, 1.75f))
        }
    }

    /**
     * Standalone Apple SF Symbols precision vector glyph view (1.75dp rounded caps/joins)
     * for inline pills, takeover cards, and semantic action bars (zero emoji dependencies).
     */
    class SfGlyphView(
        context: Context,
        var glyph: Glyph,
        tintColor: Int,
        private val strokeWidthDp: Float = 1.75f
    ) : View(context) {
        var tintColor: Int = tintColor
            set(value) {
                if (field != value) {
                    field = value
                    invalidate()
                }
            }

        private val paint = Paint(Paint.ANTI_ALIAS_FLAG)

        override fun onDraw(canvas: Canvas) {
            val r = min(width, height) * 0.5f
            if (r <= 1f) return
            drawGlyph(
                canvas = canvas,
                glyph = glyph,
                cx = width * 0.5f,
                cy = height * 0.5f,
                scaleRadius = r * 1.46f,
                color = tintColor,
                paint = paint,
                strokeWidthPx = dpF(context, strokeWidthDp)
            )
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
                // Apple Dynamic Island precision geometric vector state indicator
                // (replaces coarse solid dots with luminous aurora ring / crisp SF Symbols glyphs).
                when (tone) {
                    StatusTone.WAITING -> {
                        // AI Takeover Needed: gentle warm-gold halo + crisp SF hand.raised icon
                        val haloR = dpF(context, 9.0f + 1.4f * breath)
                        bgPaint.shader = RadialGradient(
                            cx, cy, haloR,
                            intArrayOf(
                                ColorUtils.setAlphaComponent(palette.amber, (82 + 44 * breath).roundToInt()),
                                Color.TRANSPARENT
                            ),
                            floatArrayOf(0f, 1f),
                            Shader.TileMode.CLAMP
                        )
                        canvas.drawCircle(cx, cy, haloR, bgPaint)
                        bgPaint.shader = null
                        drawGlyph(
                            canvas, Glyph.TAKEOVER_HAND, cx, cy,
                            dpF(context, 9.2f), palette.amber, glyphPaint, dpF(context, 1.65f)
                        )
                    }
                    StatusTone.PAUSED -> {
                        // User Paused / Taking Over: soft amber mist + crisp SF pause bars
                        val haloR = dpF(context, 8.6f)
                        bgPaint.shader = null
                        bgPaint.color = ColorUtils.setAlphaComponent(palette.amber, if (palette.isDark) 42 else 28)
                        canvas.drawCircle(cx, cy, haloR, bgPaint)
                        drawGlyph(
                            canvas, Glyph.PAUSE, cx, cy,
                            dpF(context, 8.2f), palette.amber, glyphPaint, dpF(context, 1.65f)
                        )
                    }
                    StatusTone.COMPLETED -> {
                        // Supplement Sent / Completed: soft emerald disc + crisp SF checkmark
                        val haloR = dpF(context, 8.6f)
                        bgPaint.shader = null
                        bgPaint.color = ColorUtils.setAlphaComponent(palette.emerald, if (palette.isDark) 44 else 30)
                        canvas.drawCircle(cx, cy, haloR, bgPaint)
                        drawGlyph(
                            canvas, Glyph.CHECK, cx, cy,
                            dpF(context, 8.6f), palette.emerald, glyphPaint, dpF(context, 1.85f)
                        )
                    }
                    StatusTone.STOPPED -> {
                        val haloR = dpF(context, 8.6f)
                        bgPaint.shader = null
                        bgPaint.color = ColorUtils.setAlphaComponent(palette.rose, if (palette.isDark) 42 else 28)
                        canvas.drawCircle(cx, cy, haloR, bgPaint)
                        drawGlyph(
                            canvas, Glyph.STOP, cx, cy,
                            dpF(context, 7.6f), palette.rose, glyphPaint, dpF(context, 1.7f)
                        )
                    }
                    else -> {
                        // Operating: delicate luminous Siri-palette rotating optical halo ring
                        // + whisper-soft pearlescent center micro-droplet (zero chunky flat dot!)
                        val ringR = dpF(context, 6.8f + 0.35f * breath)
                        val haloR = dpF(context, 10.0f + 1.4f * breath)
                        bgPaint.shader = RadialGradient(
                            cx, cy, haloR,
                            intArrayOf(
                                ColorUtils.setAlphaComponent(palette.accent, (64 + 34 * breath).roundToInt()),
                                Color.TRANSPARENT
                            ),
                            floatArrayOf(0f, 1f),
                            Shader.TileMode.CLAMP
                        )
                        canvas.drawCircle(cx, cy, haloR, bgPaint)
                        bgPaint.shader = null

                        val ringColors = intArrayOf(
                            Color.parseColor("#38BDF8"),
                            Color.parseColor("#A855F7"),
                            Color.parseColor("#FF5E9C"),
                            Color.parseColor("#7DD3FC"),
                            Color.parseColor("#38BDF8")
                        )
                        val sweep = android.graphics.SweepGradient(cx, cy, ringColors, null)
                        val m = android.graphics.Matrix()
                        m.setRotate(pulsePhase * 360f, cx, cy)
                        sweep.setLocalMatrix(m)
                        ringPaint.shader = sweep
                        ringPaint.strokeWidth = dpF(context, 1.85f)
                        canvas.drawCircle(cx, cy, ringR, ringPaint)
                        ringPaint.shader = null

                        // Delicate breathing pearl inner core droplet
                        bgPaint.color = if (palette.isDark) {
                            Color.argb((205 + 40 * breath).roundToInt(), 240, 248, 255)
                        } else {
                            ColorUtils.setAlphaComponent(palette.accent, (195 + 45 * breath).roundToInt())
                        }
                        canvas.drawCircle(cx, cy, dpF(context, 2.2f + 0.35f * breath), bgPaint)
                    }
                }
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
                // SF Symbols `pause.fill`: sleek capsule-ended twin vertical bars
                paint.style = Paint.Style.FILL
                val barW = (strokeWidthPx * 1.18f).coerceAtLeast(2.4f)
                val barH = s * 1.38f
                val gap = s * 0.36f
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
            Glyph.MINIMIZE_PILL -> {
                // SF Symbols `arrow.down.right.and.arrow.up.left`: crisp inward diagonal collapse arrows
                paint.style = Paint.Style.STROKE
                val path = Path().apply {
                    // Top-right arrow pointing inward toward center
                    moveTo(cx + s * 0.68f, cy - s * 0.68f)
                    lineTo(cx + s * 0.16f, cy - s * 0.16f)
                    moveTo(cx + s * 0.58f, cy - s * 0.16f)
                    lineTo(cx + s * 0.14f, cy - s * 0.16f)
                    lineTo(cx + s * 0.14f, cy - s * 0.58f)
                    // Bottom-left arrow pointing inward toward center
                    moveTo(cx - s * 0.68f, cy + s * 0.68f)
                    lineTo(cx - s * 0.16f, cy + s * 0.16f)
                    moveTo(cx - s * 0.58f, cy + s * 0.16f)
                    lineTo(cx - s * 0.14f, cy + s * 0.16f)
                    lineTo(cx - s * 0.14f, cy + s * 0.58f)
                }
                canvas.drawPath(path, paint)
            }
            Glyph.PIP_RESTORE -> {
                // SF Symbols `pip.exit` / clean rounded mini-screen frame with inset glass preview tile
                paint.style = Paint.Style.STROKE
                val outerBox = RectF(cx - s * 0.72f, cy - s * 0.58f, cx + s * 0.72f, cy + s * 0.58f)
                canvas.drawRoundRect(outerBox, s * 0.24f, s * 0.24f, paint)
                paint.style = Paint.Style.FILL
                val innerTile = RectF(cx + s * 0.04f, cy - s * 0.04f, cx + s * 0.48f, cy + s * 0.34f)
                canvas.drawRoundRect(innerTile, s * 0.12f, s * 0.12f, paint)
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
            Glyph.TAKEOVER_HAND -> {
                // SF Symbols `hand.raised`: refined minimal open hand silhouette (1.75dp round stroke)
                paint.style = Paint.Style.STROKE
                // Four graceful raised fingers (left-to-right: index, middle, ring, pinky)
                canvas.drawLine(cx - s * 0.34f, cy - s * 0.52f, cx - s * 0.34f, cy + s * 0.06f, paint)
                canvas.drawLine(cx - s * 0.08f, cy - s * 0.72f, cx - s * 0.08f, cy + s * 0.04f, paint)
                canvas.drawLine(cx + s * 0.18f, cy - s * 0.62f, cx + s * 0.18f, cy + s * 0.08f, paint)
                canvas.drawLine(cx + s * 0.44f, cy - s * 0.38f, cx + s * 0.44f, cy + s * 0.18f, paint)
                // Thumb + curved palm cup
                val palm = Path().apply {
                    moveTo(cx - s * 0.64f, cy - s * 0.02f)
                    lineTo(cx - s * 0.36f, cy + s * 0.36f)
                    quadTo(cx - s * 0.10f, cy + s * 0.74f, cx + s * 0.24f, cy + s * 0.64f)
                    quadTo(cx + s * 0.46f, cy + s * 0.56f, cx + s * 0.44f, cy + s * 0.18f)
                }
                canvas.drawPath(palm, paint)
            }
            Glyph.HAND_BACK_AI -> {
                // SF Symbols `sparkles`: crisp 4-point Apple Intelligence diamond star + mini spark
                paint.style = Paint.Style.FILL
                val mainStar = Path().apply {
                    val ox = cx - s * 0.12f
                    val oy = cy + s * 0.06f
                    val rOuter = s * 0.68f
                    val rInner = s * 0.19f
                    moveTo(ox, oy - rOuter)
                    quadTo(ox + rInner * 0.4f, oy - rInner * 0.4f, ox + rOuter, oy)
                    quadTo(ox + rInner * 0.4f, oy + rInner * 0.4f, ox, oy + rOuter)
                    quadTo(ox - rInner * 0.4f, oy + rInner * 0.4f, ox - rOuter, oy)
                    quadTo(ox - rInner * 0.4f, oy - rInner * 0.4f, ox, oy - rOuter)
                    close()
                }
                canvas.drawPath(mainStar, paint)
                val miniStar = Path().apply {
                    val mx = cx + s * 0.50f
                    val my = cy - s * 0.46f
                    val mr = s * 0.28f
                    val mi = s * 0.08f
                    moveTo(mx, my - mr)
                    quadTo(mx + mi * 0.4f, my - mi * 0.4f, mx + mr, my)
                    quadTo(mx + mi * 0.4f, my + mi * 0.4f, mx, my + mr)
                    quadTo(mx - mi * 0.4f, my + mi * 0.4f, mx - mr, my)
                    quadTo(mx - mi * 0.4f, my - mi * 0.4f, mx, my - mr)
                    close()
                }
                canvas.drawPath(miniStar, paint)
            }
            Glyph.KEYBOARD -> {
                // SF Symbols `text.bubble`: sleek rounded message/instruction bubble with two crisp lines
                paint.style = Paint.Style.STROKE
                val bubble = Path().apply {
                    val left = cx - s * 0.72f
                    val top = cy - s * 0.56f
                    val right = cx + s * 0.72f
                    val bottom = cy + s * 0.42f
                    val cr = s * 0.30f
                    moveTo(left + cr, top)
                    lineTo(right - cr, top)
                    quadTo(right, top, right, top + cr)
                    lineTo(right, bottom - cr)
                    quadTo(right, bottom, right - cr, bottom)
                    lineTo(cx - s * 0.12f, bottom)
                    lineTo(cx - s * 0.52f, bottom + s * 0.28f)
                    lineTo(cx - s * 0.46f, bottom)
                    lineTo(left + cr, bottom)
                    quadTo(left, bottom, left, bottom - cr)
                    lineTo(left, top + cr)
                    quadTo(left, top, left + cr, top)
                    close()
                }
                canvas.drawPath(bubble, paint)
                canvas.drawLine(cx - s * 0.36f, cy - s * 0.16f, cx + s * 0.36f, cy - s * 0.16f, paint)
                canvas.drawLine(cx - s * 0.36f, cy + s * 0.12f, cx + s * 0.14f, cy + s * 0.12f, paint)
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
