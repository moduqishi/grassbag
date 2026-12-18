package dev.grassbag.grassbag

import kotlin.math.PI
import kotlin.math.min
import kotlin.math.roundToInt
import kotlin.math.sin

/**
 * Pure, framework-free state machine & visual synthesis math for GrassBag's
 * Apple Intelligence / iOS 27 Organic Screen Edge Aurora.
 *
 * Computes:
 * 1. Device physical rounded-corner clamping (API 31+ `WindowInsets.getRoundedCorner` or 36dp fallback).
 * 2. Restrained low-saturation multi-stop palettes per mode (`RUNNING`, `LISTENING_INPUT`,
 *    `COMPLETED`, `ERROR_STOPPED`) with smooth cross-mode color interpolation.
 * 3. Dual-layer geometry: delicate flowing outer rim (`2.5–3.5dp`) + ultra-soft feathered
 *    inner glow (`18–26dp`, peak opacity `0.18–0.32`) that NEVER muddies screen content.
 * 4. System reduced-motion (`ANIMATOR_DURATION_SCALE == 0f`) static ambient degradation.
 */
internal object EdgeGlowStateEngine {

    enum class GlowMode {
        IDLE,
        RUNNING,
        LISTENING_INPUT,
        COMPLETED,
        ERROR_STOPPED
    }

    data class CornerRadii(
        val topLeft: Float,
        val topRight: Float,
        val bottomRight: Float,
        val bottomLeft: Float
    ) {
        fun toPathRadii(): FloatArray = floatArrayOf(
            topLeft, topLeft,
            topRight, topRight,
            bottomRight, bottomRight,
            bottomLeft, bottomLeft
        )

        fun insetBy(insetPx: Float): CornerRadii = CornerRadii(
            topLeft = (topLeft - insetPx).coerceAtLeast(0f),
            topRight = (topRight - insetPx).coerceAtLeast(0f),
            bottomRight = (bottomRight - insetPx).coerceAtLeast(0f),
            bottomLeft = (bottomLeft - insetPx).coerceAtLeast(0f)
        )
    }

    data class GlowPalette(
        val sweepColors: IntArray,
        val sweepPositions: FloatArray,
        val outerRimDp: Float,
        val innerFeatherDp: Float,
        val baseOuterAlpha: Float,
        val baseInnerAlpha: Float,
        val rotationPeriodMs: Long,
        val breathPeriodMs: Long
    )

    data class FrameSpec(
        val visible: Boolean,
        val mode: GlowMode,
        val sweepColors: IntArray,
        val sweepPositions: FloatArray,
        val rotationDegrees: Float,
        val outerRimDp: Float,
        val innerFeatherDp: Float,
        val outerAlpha: Float,
        val innerAlpha: Float,
        val shouldContinueAnimating: Boolean
    )

    const val FALLBACK_CORNER_RADIUS_DP: Float = 36f
    const val COMPLETED_DURATION_MS: Long = 950L
    const val ERROR_DURATION_MS: Long = 800L
    const val TRANSITION_DURATION_MS: Long = 320L

    // Restrained Apple Intelligence / iOS 27 low-saturation harmonized ARGB stops.
    private val RUNNING_COLORS = intArrayOf(
        0xFF64B5F6.toInt(), // Gulf Ice Blue
        0xFF9B8AFB.toInt(), // Soft Iris Violet
        0xFF5EEAD4.toInt(), // Airy Cyan-Teal
        0xFFF2F7FF.toInt(), // Pearl White Highlight
        0xFF64B5F6.toInt()  // Seamless 360° wrap
    )
    private val RUNNING_POSITIONS = floatArrayOf(0f, 0.28f, 0.56f, 0.80f, 1f)

    private val LISTENING_COLORS = intArrayOf(
        0xFFF4C57A.toInt(), // Warm Amber Pearl
        0xFFFCE7C2.toInt(), // Soft Champagne
        0xFFF0A68A.toInt(), // Subtle Warm Apricot
        0xFFFFF8EE.toInt(), // Warm Pearl Highlight
        0xFFF4C57A.toInt()
    )
    private val LISTENING_POSITIONS = floatArrayOf(0f, 0.30f, 0.58f, 0.82f, 1f)

    private val COMPLETED_COLORS = intArrayOf(
        0xFF34D399.toInt(), // Clear Emerald
        0xFF6EE7B7.toInt(), // Soft Mint
        0xFFA7F3D0.toInt(), // Translucent Jade Mist
        0xFFECFEF5.toInt(), // Pearl Highlight
        0xFF34D399.toInt()
    )
    private val COMPLETED_POSITIONS = floatArrayOf(0f, 0.30f, 0.60f, 0.82f, 1f)

    private val ERROR_COLORS = intArrayOf(
        0xFFF47B7B.toInt(), // Restrained Coral Warm Red
        0xFFFCA5A5.toInt(), // Soft Blush
        0xFFE86674.toInt(), // Warm Rose
        0xFFFFE4E6.toInt(), // Soft Highlight
        0xFFF47B7B.toInt()
    )
    private val ERROR_POSITIONS = floatArrayOf(0f, 0.30f, 0.60f, 0.82f, 1f)

    fun paletteFor(mode: GlowMode): GlowPalette = when (mode) {
        GlowMode.RUNNING -> GlowPalette(
            sweepColors = RUNNING_COLORS,
            sweepPositions = RUNNING_POSITIONS,
            outerRimDp = 2.8f,
            innerFeatherDp = 22f,
            baseOuterAlpha = 0.72f,
            baseInnerAlpha = 0.24f,
            rotationPeriodMs = 5_600L,
            breathPeriodMs = 3_400L
        )
        GlowMode.LISTENING_INPUT -> GlowPalette(
            sweepColors = LISTENING_COLORS,
            sweepPositions = LISTENING_POSITIONS,
            outerRimDp = 2.6f,
            innerFeatherDp = 20f,
            baseOuterAlpha = 0.66f,
            baseInnerAlpha = 0.22f,
            rotationPeriodMs = 7_200L,
            breathPeriodMs = 2_800L
        )
        GlowMode.COMPLETED -> GlowPalette(
            sweepColors = COMPLETED_COLORS,
            sweepPositions = COMPLETED_POSITIONS,
            outerRimDp = 3.2f,
            innerFeatherDp = 25f,
            baseOuterAlpha = 0.78f,
            baseInnerAlpha = 0.28f,
            rotationPeriodMs = 3_800L,
            breathPeriodMs = 1_200L
        )
        GlowMode.ERROR_STOPPED -> GlowPalette(
            sweepColors = ERROR_COLORS,
            sweepPositions = ERROR_POSITIONS,
            outerRimDp = 3.0f,
            innerFeatherDp = 22f,
            baseOuterAlpha = 0.76f,
            baseInnerAlpha = 0.26f,
            rotationPeriodMs = 3_600L,
            breathPeriodMs = 900L
        )
        GlowMode.IDLE -> GlowPalette(
            sweepColors = RUNNING_COLORS,
            sweepPositions = RUNNING_POSITIONS,
            outerRimDp = 2.5f,
            innerFeatherDp = 18f,
            baseOuterAlpha = 0f,
            baseInnerAlpha = 0f,
            rotationPeriodMs = 6_000L,
            breathPeriodMs = 3_400L
        )
    }

    /**
     * Clamps physical device corner radii safely to `[0, min(width, height) * 0.25]`.
     * When all reported device radii are null or <= 0 (e.g. API < 31 or emulator without
     * rounded display corners), falls back cleanly to `fallbackRadiusPx` (typically `36dp`).
     */
    fun resolveCornerRadii(
        widthPx: Float,
        heightPx: Float,
        fallbackRadiusPx: Float,
        topLeftPx: Float? = null,
        topRightPx: Float? = null,
        bottomRightPx: Float? = null,
        bottomLeftPx: Float? = null
    ): CornerRadii {
        val maxAllowed = (min(widthPx, heightPx) * 0.25f).coerceAtLeast(0f)
        val clampedFallback = fallbackRadiusPx.coerceIn(0f, maxAllowed)
        val anyPhysical = listOf(topLeftPx, topRightPx, bottomRightPx, bottomLeftPx)
            .any { it != null && it.isFinite() && it > 0.5f }
        if (!anyPhysical) {
            return CornerRadii(clampedFallback, clampedFallback, clampedFallback, clampedFallback)
        }
        fun clampOne(v: Float?): Float {
            if (v == null || !v.isFinite() || v < 0f) return clampedFallback
            return v.coerceIn(0f, maxAllowed)
        }
        return CornerRadii(
            topLeft = clampOne(topLeftPx),
            topRight = clampOne(topRightPx),
            bottomRight = clampOne(bottomRightPx),
            bottomLeft = clampOne(bottomLeftPx)
        )
    }

    fun lerpArgb(from: Int, to: Int, fraction: Float): Int {
        val f = fraction.coerceIn(0f, 1f)
        val a1 = (from ushr 24) and 0xFF
        val r1 = (from ushr 16) and 0xFF
        val g1 = (from ushr 8) and 0xFF
        val b1 = from and 0xFF

        val a2 = (to ushr 24) and 0xFF
        val r2 = (to ushr 16) and 0xFF
        val g2 = (to ushr 8) and 0xFF
        val b2 = to and 0xFF

        val a = (a1 + (a2 - a1) * f).roundToInt().coerceIn(0, 255)
        val r = (r1 + (r2 - r1) * f).roundToInt().coerceIn(0, 255)
        val g = (g1 + (g2 - g1) * f).roundToInt().coerceIn(0, 255)
        val b = (b1 + (b2 - b1) * f).roundToInt().coerceIn(0, 255)
        return (a shl 24) or (r shl 16) or (g shl 8) or b
    }

    /**
     * Stateful evaluator tracking mode transitions, transient completion/error envelopes,
     * and system reduced-motion degradation.
     */
    class Controller {
        var currentMode: GlowMode = GlowMode.IDLE
            private set
        private var previousMode: GlowMode = GlowMode.IDLE
        private var modeChangedAtMs: Long = 0L

        fun setMode(mode: GlowMode, nowMs: Long) {
            if (currentMode == mode) return
            previousMode = currentMode
            currentMode = mode
            modeChangedAtMs = nowMs
        }

        fun evaluate(nowMs: Long, reduceMotion: Boolean): FrameSpec {
            if (currentMode == GlowMode.IDLE) {
                return FrameSpec(
                    visible = false,
                    mode = GlowMode.IDLE,
                    sweepColors = RUNNING_COLORS,
                    sweepPositions = RUNNING_POSITIONS,
                    rotationDegrees = 0f,
                    outerRimDp = 2.5f,
                    innerFeatherDp = 18f,
                    outerAlpha = 0f,
                    innerAlpha = 0f,
                    shouldContinueAnimating = false
                )
            }

            val elapsedInMode = (nowMs - modeChangedAtMs).coerceAtLeast(0L)
            val targetPalette = paletteFor(currentMode)
            val prevPalette = paletteFor(previousMode)

            // Transient envelope for COMPLETED and ERROR_STOPPED so they softly bloom & fade out.
            val transientEnvelope = when (currentMode) {
                GlowMode.COMPLETED -> {
                    if (elapsedInMode >= COMPLETED_DURATION_MS) {
                        currentMode = GlowMode.IDLE
                        return evaluate(nowMs, reduceMotion)
                    }
                    val p = elapsedInMode.toFloat() / COMPLETED_DURATION_MS.toFloat()
                    if (p < 0.25f) p / 0.25f else (1f - (p - 0.25f) / 0.75f).coerceIn(0f, 1f)
                }
                GlowMode.ERROR_STOPPED -> {
                    if (elapsedInMode >= ERROR_DURATION_MS) {
                        currentMode = GlowMode.IDLE
                        return evaluate(nowMs, reduceMotion)
                    }
                    val p = elapsedInMode.toFloat() / ERROR_DURATION_MS.toFloat()
                    if (p < 0.18f) p / 0.18f else (1f - (p - 0.18f) / 0.82f).coerceIn(0f, 1f)
                }
                else -> 1f
            }

            val transitionFrac = if (reduceMotion || previousMode == GlowMode.IDLE || currentMode == previousMode) {
                1f
            } else {
                (elapsedInMode.toFloat() / TRANSITION_DURATION_MS.toFloat()).coerceIn(0f, 1f)
            }

            val blendedColors = if (transitionFrac >= 0.999f) {
                targetPalette.sweepColors
            } else {
                IntArray(targetPalette.sweepColors.size) { i ->
                    lerpArgb(prevPalette.sweepColors[i], targetPalette.sweepColors[i], transitionFrac)
                }
            }

            if (reduceMotion) {
                // Static soft ambient aura when system Animator Duration Scale == 0.
                return FrameSpec(
                    visible = transientEnvelope > 0.01f,
                    mode = currentMode,
                    sweepColors = targetPalette.sweepColors,
                    sweepPositions = targetPalette.sweepPositions,
                    rotationDegrees = 24f,
                    outerRimDp = targetPalette.outerRimDp,
                    innerFeatherDp = targetPalette.innerFeatherDp,
                    outerAlpha = (targetPalette.baseOuterAlpha * 0.85f * transientEnvelope).coerceIn(0f, 0.85f),
                    innerAlpha = (targetPalette.baseInnerAlpha * 0.85f * transientEnvelope).coerceIn(0f, 0.34f),
                    shouldContinueAnimating = currentMode == GlowMode.COMPLETED || currentMode == GlowMode.ERROR_STOPPED
                )
            }

            val rotPhase = ((nowMs % targetPalette.rotationPeriodMs).toFloat() /
                targetPalette.rotationPeriodMs.toFloat())
            val breathPhase = ((nowMs % targetPalette.breathPeriodMs).toFloat() /
                targetPalette.breathPeriodMs.toFloat())
            val breath = 0.5f + 0.5f * sin(breathPhase * PI.toFloat() * 2f)

            val outerAlpha = (targetPalette.baseOuterAlpha * (0.82f + 0.18f * breath) * transientEnvelope)
                .coerceIn(0f, 0.90f)
            val innerAlpha = (targetPalette.baseInnerAlpha * (0.78f + 0.28f * breath) * transientEnvelope)
                .coerceIn(0.0f, 0.34f)
            val dynamicFeatherDp = targetPalette.innerFeatherDp +
                (if (currentMode == GlowMode.COMPLETED) 4f * (1f - transientEnvelope) else 2.2f * breath)

            return FrameSpec(
                visible = outerAlpha > 0.005f || innerAlpha > 0.005f,
                mode = currentMode,
                sweepColors = blendedColors,
                sweepPositions = targetPalette.sweepPositions,
                rotationDegrees = rotPhase * 360f,
                outerRimDp = targetPalette.outerRimDp,
                innerFeatherDp = dynamicFeatherDp.coerceIn(18f, 26f),
                outerAlpha = outerAlpha,
                innerAlpha = innerAlpha,
                shouldContinueAnimating = true
            )
        }
    }
}
