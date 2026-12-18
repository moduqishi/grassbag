package dev.grassbag.grassbag

import kotlin.math.PI
import kotlin.math.min
import kotlin.math.roundToInt
import kotlin.math.sin

/**
 * Pure, framework-free state machine & visual synthesis math for GrassBag's
 * Apple Intelligence Siri-grade Organic Screen Edge Liquid Glow (v2).
 *
 * Key v2 optical upgrades over v1:
 * 1. Strict physical rounded-corner hug (API 31+ `WindowInsets.getRoundedCorner`, 36dp fallback).
 * 2. Razor-refined glass-chamfer proportions: delicate `2.4–3.0dp` silk core filament +
 *    restrained `10–14dp` tight inward feathering (`innerAlpha <= 0.24`) — ZERO thick neon
 *    gaming border and ZERO inward color-muddy wash over app content.
 * 3. Asymmetric 8-stop liquid silk luminance curve (gossamer mist troughs + two gliding
 *    crystalline pearl-white / ice-blue / periwinkle crests) + subtle moving specular highlight.
 * 4. Dedicated emerald shimmer pulse when a supplemental instruction is dispatched.
 * 5. System reduced-motion (`ANIMATOR_DURATION_SCALE == 0f`) static ambient degradation.
 */
internal object EdgeGlowStateEngine {

    enum class GlowMode {
        IDLE,
        RUNNING,
        LISTENING_INPUT,
        SUPPLEMENT_SENT_PULSE,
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
        val glintColors: IntArray,
        val glintPositions: FloatArray,
        val outerRimDp: Float,
        val innerFeatherDp: Float,
        val baseOuterAlpha: Float,
        val baseInnerAlpha: Float,
        val baseGlintAlpha: Float,
        val rotationPeriodMs: Long,
        val breathPeriodMs: Long
    )

    data class FrameSpec(
        val visible: Boolean,
        val mode: GlowMode,
        val sweepColors: IntArray,
        val sweepPositions: FloatArray,
        val glintColors: IntArray,
        val glintPositions: FloatArray,
        val rotationDegrees: Float,
        val glintRotationDegrees: Float,
        val outerRimDp: Float,
        val innerFeatherDp: Float,
        val outerAlpha: Float,
        val innerAlpha: Float,
        val glintAlpha: Float,
        val shouldContinueAnimating: Boolean
    )

    const val FALLBACK_CORNER_RADIUS_DP: Float = 36f
    const val SUPPLEMENT_PULSE_DURATION_MS: Long = 850L
    const val COMPLETED_DURATION_MS: Long = 950L
    const val ERROR_DURATION_MS: Long = 800L
    const val TRANSITION_DURATION_MS: Long = 320L

    private val SILK_POSITIONS = floatArrayOf(0f, 0.14f, 0.28f, 0.44f, 0.58f, 0.72f, 0.86f, 1f)
    private val GLINT_POSITIONS = floatArrayOf(0f, 0.09f, 0.18f, 0.48f, 0.57f, 0.66f, 1f)

    // v2 Running: Apple Intelligence high-clarity crystalline silk (ice blue / pearl white / ethereal periwinkle / glacier aqua)
    private val RUNNING_COLORS = intArrayOf(
        0x4488C8FF, // Gossamer Ice Mist trough
        0xEB8AC7FF.toInt(), // Silk Ice Blue crest
        0xFFF6FAFF.toInt(), // Pure Pearl White optical peak
        0xD8B4A6FF.toInt(), // Ethereal Periwinkle
        0x469AD4FF, // Gossamer trough
        0xE47CE8DC.toInt(), // Crystalline Glacier Aqua crest
        0xF4F3E8FF.toInt(), // Whisper Dawn Pearl
        0x4488C8FF  // Seamless 360° wrap
    )
    private val RUNNING_GLINT = intArrayOf(
        0x00FFFFFF,
        0xE8FFFFFF.toInt(),
        0x00FFFFFF,
        0x00FFFFFF,
        0xA8E0F4FF.toInt(),
        0x00FFFFFF,
        0x00FFFFFF
    )

    // v2 Listening / Keyboard Input: Serene Champagne Pearl & Warm Ivory Silk
    private val LISTENING_COLORS = intArrayOf(
        0x40F4D098,
        0xE8F6D396.toInt(),
        0xFFFFFAF0.toInt(),
        0xDCF0B98C.toInt(),
        0x44F7DFBE,
        0xE4F9E3BA.toInt(),
        0xFFFFF8EC.toInt(),
        0x40F4D098
    )
    private val LISTENING_GLINT = intArrayOf(
        0x00FFFFFF,
        0xDCFFF7E8.toInt(),
        0x00FFFFFF,
        0x00FFFFFF,
        0x98FBE6C2.toInt(),
        0x00FFFFFF,
        0x00FFFFFF
    )

    // v2 Supplement Sent / Completed: Pure Crystalline Emerald Shimmer
    private val EMERALD_COLORS = intArrayOf(
        0x4434D399,
        0xF05EEAD4.toInt(),
        0xFFF4FFF9.toInt(),
        0xE46EE7B7.toInt(),
        0x4834D399,
        0xECA7F3D0.toInt(),
        0xFFECFEF5.toInt(),
        0x4434D399
    )
    private val EMERALD_GLINT = intArrayOf(
        0x00FFFFFF,
        0xF0FFFFFF.toInt(),
        0x00FFFFFF,
        0x00FFFFFF,
        0xC0A7F3D0.toInt(),
        0x00FFFFFF,
        0x00FFFFFF
    )

    // v2 Error / Emergency Stop: Dignified Amber-Coral Whisper
    private val ERROR_COLORS = intArrayOf(
        0x40F48B82,
        0xE8F59B7E.toInt(),
        0xFFFFF0EE.toInt(),
        0xDCF47C84.toInt(),
        0x44F59B7E,
        0xE0F8B4A8.toInt(),
        0xFFFFF3F0.toInt(),
        0x40F48B82
    )
    private val ERROR_GLINT = intArrayOf(
        0x00FFFFFF,
        0xD4FFEAE8.toInt(),
        0x00FFFFFF,
        0x00FFFFFF,
        0x90FCA5A5.toInt(),
        0x00FFFFFF,
        0x00FFFFFF
    )

    fun paletteFor(mode: GlowMode): GlowPalette = when (mode) {
        GlowMode.RUNNING -> GlowPalette(
            sweepColors = RUNNING_COLORS,
            sweepPositions = SILK_POSITIONS,
            glintColors = RUNNING_GLINT,
            glintPositions = GLINT_POSITIONS,
            outerRimDp = 2.6f,
            innerFeatherDp = 11.5f,
            baseOuterAlpha = 0.84f,
            baseInnerAlpha = 0.17f,
            baseGlintAlpha = 0.72f,
            rotationPeriodMs = 6_400L,
            breathPeriodMs = 3_600L
        )
        GlowMode.LISTENING_INPUT -> GlowPalette(
            sweepColors = LISTENING_COLORS,
            sweepPositions = SILK_POSITIONS,
            glintColors = LISTENING_GLINT,
            glintPositions = GLINT_POSITIONS,
            outerRimDp = 2.4f,
            innerFeatherDp = 10.5f,
            baseOuterAlpha = 0.78f,
            baseInnerAlpha = 0.15f,
            baseGlintAlpha = 0.62f,
            rotationPeriodMs = 7_800L,
            breathPeriodMs = 3_000L
        )
        GlowMode.SUPPLEMENT_SENT_PULSE -> GlowPalette(
            sweepColors = EMERALD_COLORS,
            sweepPositions = SILK_POSITIONS,
            glintColors = EMERALD_GLINT,
            glintPositions = GLINT_POSITIONS,
            outerRimDp = 3.0f,
            innerFeatherDp = 13.5f,
            baseOuterAlpha = 0.90f,
            baseInnerAlpha = 0.21f,
            baseGlintAlpha = 0.85f,
            rotationPeriodMs = 2_800L,
            breathPeriodMs = 900L
        )
        GlowMode.COMPLETED -> GlowPalette(
            sweepColors = EMERALD_COLORS,
            sweepPositions = SILK_POSITIONS,
            glintColors = EMERALD_GLINT,
            glintPositions = GLINT_POSITIONS,
            outerRimDp = 2.9f,
            innerFeatherDp = 13.0f,
            baseOuterAlpha = 0.86f,
            baseInnerAlpha = 0.20f,
            baseGlintAlpha = 0.78f,
            rotationPeriodMs = 3_400L,
            breathPeriodMs = 1_100L
        )
        GlowMode.ERROR_STOPPED -> GlowPalette(
            sweepColors = ERROR_COLORS,
            sweepPositions = SILK_POSITIONS,
            glintColors = ERROR_GLINT,
            glintPositions = GLINT_POSITIONS,
            outerRimDp = 2.6f,
            innerFeatherDp = 11.0f,
            baseOuterAlpha = 0.82f,
            baseInnerAlpha = 0.17f,
            baseGlintAlpha = 0.66f,
            rotationPeriodMs = 3_600L,
            breathPeriodMs = 950L
        )
        GlowMode.IDLE -> GlowPalette(
            sweepColors = RUNNING_COLORS,
            sweepPositions = SILK_POSITIONS,
            glintColors = RUNNING_GLINT,
            glintPositions = GLINT_POSITIONS,
            outerRimDp = 2.4f,
            innerFeatherDp = 10.0f,
            baseOuterAlpha = 0f,
            baseInnerAlpha = 0f,
            baseGlintAlpha = 0f,
            rotationPeriodMs = 6_400L,
            breathPeriodMs = 3_600L
        )
    }

    /**
     * Clamps physical device corner radii safely to `[0, min(width, height) * 0.25]`.
     * When all reported device radii are null or <= 0 (e.g. API < 31 or square display),
     * falls back cleanly to `fallbackRadiusPx` (typically `36dp`).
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
     * Stateful evaluator tracking mode transitions, transient emerald/completion/error pulses,
     * and system reduced-motion degradation.
     */
    class Controller {
        var currentMode: GlowMode = GlowMode.IDLE
            private set
        private var previousMode: GlowMode = GlowMode.IDLE
        private var resumeModeAfterPulse: GlowMode = GlowMode.RUNNING
        private var modeChangedAtMs: Long = 0L

        fun setMode(mode: GlowMode, nowMs: Long) {
            if (currentMode == mode) return
            if (mode == GlowMode.SUPPLEMENT_SENT_PULSE) {
                resumeModeAfterPulse = if (currentMode == GlowMode.IDLE) GlowMode.IDLE else GlowMode.RUNNING
            }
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
                    sweepPositions = SILK_POSITIONS,
                    glintColors = RUNNING_GLINT,
                    glintPositions = GLINT_POSITIONS,
                    rotationDegrees = 0f,
                    glintRotationDegrees = 0f,
                    outerRimDp = 2.4f,
                    innerFeatherDp = 10f,
                    outerAlpha = 0f,
                    innerAlpha = 0f,
                    glintAlpha = 0f,
                    shouldContinueAnimating = false
                )
            }

            val elapsedInMode = (nowMs - modeChangedAtMs).coerceAtLeast(0L)
            if (currentMode == GlowMode.SUPPLEMENT_SENT_PULSE && elapsedInMode >= SUPPLEMENT_PULSE_DURATION_MS) {
                previousMode = GlowMode.SUPPLEMENT_SENT_PULSE
                currentMode = resumeModeAfterPulse
                modeChangedAtMs = nowMs
                return evaluate(nowMs, reduceMotion)
            }

            val targetPalette = paletteFor(currentMode)
            val prevPalette = paletteFor(previousMode)

            val transientEnvelope = when (currentMode) {
                GlowMode.COMPLETED -> {
                    if (elapsedInMode >= COMPLETED_DURATION_MS) {
                        currentMode = GlowMode.IDLE
                        return evaluate(nowMs, reduceMotion)
                    }
                    val p = elapsedInMode.toFloat() / COMPLETED_DURATION_MS.toFloat()
                    if (p < 0.22f) p / 0.22f else (1f - (p - 0.22f) / 0.78f).coerceIn(0f, 1f)
                }
                GlowMode.ERROR_STOPPED -> {
                    if (elapsedInMode >= ERROR_DURATION_MS) {
                        currentMode = GlowMode.IDLE
                        return evaluate(nowMs, reduceMotion)
                    }
                    val p = elapsedInMode.toFloat() / ERROR_DURATION_MS.toFloat()
                    if (p < 0.18f) p / 0.18f else (1f - (p - 0.18f) / 0.82f).coerceIn(0f, 1f)
                }
                GlowMode.SUPPLEMENT_SENT_PULSE -> {
                    val p = elapsedInMode.toFloat() / SUPPLEMENT_PULSE_DURATION_MS.toFloat()
                    val bell = sin(p * PI.toFloat()).coerceIn(0f, 1f)
                    0.55f + 0.45f * bell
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
                return FrameSpec(
                    visible = transientEnvelope > 0.01f,
                    mode = currentMode,
                    sweepColors = targetPalette.sweepColors,
                    sweepPositions = targetPalette.sweepPositions,
                    glintColors = targetPalette.glintColors,
                    glintPositions = targetPalette.glintPositions,
                    rotationDegrees = 24f,
                    glintRotationDegrees = 24f,
                    outerRimDp = targetPalette.outerRimDp,
                    innerFeatherDp = targetPalette.innerFeatherDp.coerceIn(10f, 14f),
                    outerAlpha = (targetPalette.baseOuterAlpha * 0.85f * transientEnvelope).coerceIn(0f, 0.88f),
                    innerAlpha = (targetPalette.baseInnerAlpha * 0.85f * transientEnvelope).coerceIn(0f, 0.24f),
                    glintAlpha = (targetPalette.baseGlintAlpha * 0.65f * transientEnvelope).coerceIn(0f, 0.72f),
                    shouldContinueAnimating = currentMode == GlowMode.COMPLETED ||
                        currentMode == GlowMode.ERROR_STOPPED ||
                        currentMode == GlowMode.SUPPLEMENT_SENT_PULSE
                )
            }

            val rotPhase = ((nowMs % targetPalette.rotationPeriodMs).toFloat() /
                targetPalette.rotationPeriodMs.toFloat())
            val glintPeriod = (targetPalette.rotationPeriodMs * 0.72f).toLong().coerceAtLeast(1_600L)
            val glintPhase = ((nowMs % glintPeriod).toFloat() / glintPeriod.toFloat())
            val breathPhase = ((nowMs % targetPalette.breathPeriodMs).toFloat() /
                targetPalette.breathPeriodMs.toFloat())
            val breath = 0.5f + 0.5f * sin(breathPhase * PI.toFloat() * 2f)

            val outerAlpha = (targetPalette.baseOuterAlpha * (0.86f + 0.14f * breath) * transientEnvelope)
                .coerceIn(0f, 0.94f)
            val innerAlpha = (targetPalette.baseInnerAlpha * (0.82f + 0.18f * breath) * transientEnvelope)
                .coerceIn(0f, 0.24f)
            val glintAlpha = (targetPalette.baseGlintAlpha * (0.76f + 0.24f * breath) * transientEnvelope)
                .coerceIn(0f, 0.90f)
            val dynamicFeatherDp = (targetPalette.innerFeatherDp + 1.2f * breath).coerceIn(10f, 14f)

            return FrameSpec(
                visible = outerAlpha > 0.005f || innerAlpha > 0.005f,
                mode = currentMode,
                sweepColors = blendedColors,
                sweepPositions = targetPalette.sweepPositions,
                glintColors = targetPalette.glintColors,
                glintPositions = targetPalette.glintPositions,
                rotationDegrees = rotPhase * 360f,
                glintRotationDegrees = (glintPhase * 360f + 42f) % 360f,
                outerRimDp = targetPalette.outerRimDp,
                innerFeatherDp = dynamicFeatherDp,
                outerAlpha = outerAlpha,
                innerAlpha = innerAlpha,
                glintAlpha = glintAlpha,
                shouldContinueAnimating = true
            )
        }
    }
}
