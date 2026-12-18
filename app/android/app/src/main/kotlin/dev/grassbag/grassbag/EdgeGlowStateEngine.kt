package dev.grassbag.grassbag

import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.min
import kotlin.math.roundToInt
import kotlin.math.sin

/**
 * Pure, framework-free state machine & optical parameter engine for the Apple Intelligence
 * Siri-grade full-screen marquee edge glow.
 *
 * v3 visual architecture:
 * - Drives both Android 13+ (API 33+) native AGSL GPU `RuntimeShader` full-screen Siri marquee
 *   with organic traveling multi-harmonic wave crests, luminous physical-bezel core filament,
 *   soft inward aurora plume, and gliding specular comets; AND API 31-32 `SweepGradient` fallback.
 * - Strictly hugs device physical rounded corners (`WindowInsets.getRoundedCorner`), leaving the
 *   center 90%+ interactive viewport 100% sharp and unobstructed.
 * - Smoothly crossfades across states:
 *   - RUNNING: Apple Intelligence Siri marquee (Electric Blue -> Violet -> Rose-Magenta -> Peach-Orange -> Ice Cyan)
 *   - LISTENING_INPUT: Warm luminous Siri Amber / Rose-Gold swirl
 *   - SUPPLEMENT_SENT_PULSE: Radiant Emerald-Mint-Aqua surge (~900ms) smoothly returning to RUNNING
 *   - COMPLETED: Crystalline Emerald soft surge then graceful fade out
 *   - ERROR_STOPPED: Dignified Coral-Rose / Warm Amber pulse then settle
 * - Respects `reduceMotion` (`ANIMATOR_DURATION_SCALE == 0`) with a calm static luminous halo.
 */
internal object EdgeGlowStateEngine {

    const val FALLBACK_CORNER_RADIUS_DP: Float = 36f
    const val SUPPLEMENT_PULSE_DURATION_MS: Long = 900L
    const val COMPLETED_DURATION_MS: Long = 1_650L
    const val ERROR_DURATION_MS: Long = 1_150L

    enum class GlowMode {
        IDLE,
        RUNNING,
        LISTENING_INPUT,
        PAUSED_TAKEOVER,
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
        fun uniformOrAverage(): Float = (topLeft + topRight + bottomRight + bottomLeft) * 0.25f
        fun toFloatArray(): FloatArray = floatArrayOf(
            topLeft, topLeft,
            topRight, topRight,
            bottomRight, bottomRight,
            bottomLeft, bottomLeft
        )
        fun toPathRadii(): FloatArray = toFloatArray()
        fun insetBy(insetPx: Float): CornerRadii = CornerRadii(
            topLeft = (topLeft - insetPx).coerceAtLeast(0f),
            topRight = (topRight - insetPx).coerceAtLeast(0f),
            bottomRight = (bottomRight - insetPx).coerceAtLeast(0f),
            bottomLeft = (bottomLeft - insetPx).coerceAtLeast(0f)
        )
    }

    data class GlowPalette(
        /** 5 primary Siri marquee spectrum colors for Android 13+ AGSL GPU shader. */
        val siriColors5: IntArray,
        /** Seamless 7-stop sweep colors for API 31-32 Canvas fallback. */
        val sweepColors: IntArray,
        val sweepPositions: FloatArray,
        val glintColors: IntArray,
        val glintPositions: FloatArray,
        val outerRimDp: Float,
        val innerFeatherDp: Float,
        val baseOuterAlpha: Float,
        val baseInnerAlpha: Float,
        val baseGlintAlpha: Float,
        val waveAmplitude: Float,
        val rotationPeriodMs: Long,
        val breathPeriodMs: Long
    )

    data class FrameSpec(
        val mode: GlowMode,
        val visible: Boolean,
        val siriColors5: IntArray,
        val sweepColors: IntArray,
        val sweepPositions: FloatArray,
        val glintColors: IntArray,
        val glintPositions: FloatArray,
        val outerRimDp: Float,
        val innerFeatherDp: Float,
        val outerAlpha: Float,
        val innerAlpha: Float,
        val glintAlpha: Float,
        val waveAmplitude: Float,
        val timeSec: Float,
        val rotationDegrees: Float,
        val glintRotationDegrees: Float,
        val shouldContinueAnimating: Boolean
    )

    private val MARQUEE_POSITIONS = floatArrayOf(
        0.00f, 0.17f, 0.34f, 0.52f, 0.70f, 0.86f, 1.00f
    )

    private val GLINT_POSITIONS = floatArrayOf(
        0.00f, 0.08f, 0.16f, 0.50f, 0.57f, 0.65f, 1.00f
    )

    // v3 Running: Authentic Apple Intelligence Siri Full-Screen Marquee Spectrum
    // Electric Cyan-Blue -> Siri Sky -> Vivid Violet -> Rose-Magenta -> Warm Peach-Orange
    private val RUNNING_SIRI_5 = intArrayOf(
        0xFF38BDF8.toInt(), // Ice Cyan
        0xFF4DA6FF.toInt(), // Siri Electric Blue
        0xFFA855F7.toInt(), // Vivid Violet
        0xFFFF5E9C.toInt(), // Luminous Rose-Magenta
        0xFFFF9F43.toInt()  // Warm Peach-Orange
    )
    private val RUNNING_COLORS = intArrayOf(
        0xFF38BDF8.toInt(),
        0xFF4DA6FF.toInt(),
        0xFFA855F7.toInt(),
        0xFFFF5E9C.toInt(),
        0xFFFF9F43.toInt(),
        0xFF7DD3FC.toInt(),
        0xFF38BDF8.toInt()
    )
    private val RUNNING_GLINT = intArrayOf(
        0x00FFFFFF,
        0xF2FFFFFF.toInt(),
        0x00FFFFFF,
        0x00FFFFFF,
        0xCCF0F9FF.toInt(),
        0x00FFFFFF,
        0x00FFFFFF
    )

    // v3 Listening / Keyboard Supplement Input: Warm Golden-Amber & Rose-Gold Swirl
    private val LISTENING_SIRI_5 = intArrayOf(
        0xFFFFBF47.toInt(), // Luminous Amber Gold
        0xFFFF8A5B.toInt(), // Warm Coral Peach
        0xFFF472B6.toInt(), // Soft Rose Glow
        0xFFFFDF8E.toInt(), // Pearl Champagne
        0xFFFB923C.toInt()  // Sunset Tangerine
    )
    private val LISTENING_COLORS = intArrayOf(
        0xFFFFBF47.toInt(),
        0xFFFF8A5B.toInt(),
        0xFFF472B6.toInt(),
        0xFFFFDF8E.toInt(),
        0xFFFB923C.toInt(),
        0xFFFFC978.toInt(),
        0xFFFFBF47.toInt()
    )
    private val LISTENING_GLINT = intArrayOf(
        0x00FFFFFF,
        0xE8FFF8EB.toInt(),
        0x00FFFFFF,
        0x00FFFFFF,
        0xB0FDE68A.toInt(),
        0x00FFFFFF,
        0x00FFFFFF
    )

    // v3 Supplement Sent Pulse & Completed: Radiant Emerald-Mint-Aqua Surge
    private val EMERALD_SIRI_5 = intArrayOf(
        0xFF10B981.toInt(), // Vivid Emerald
        0xFF34D399.toInt(), // Luminous Mint
        0xFF38BDF8.toInt(), // Aqua Sky
        0xFFA7F3D0.toInt(), // Pearl Mint
        0xFF2DD4BF.toInt()  // Electric Teal
    )
    private val EMERALD_COLORS = intArrayOf(
        0xFF10B981.toInt(),
        0xFF34D399.toInt(),
        0xFF38BDF8.toInt(),
        0xFFA7F3D0.toInt(),
        0xFF2DD4BF.toInt(),
        0xFF6EE7B7.toInt(),
        0xFF10B981.toInt()
    )
    private val EMERALD_GLINT = intArrayOf(
        0x00FFFFFF,
        0xF5FFFFFF.toInt(),
        0x00FFFFFF,
        0x00FFFFFF,
        0xCCA7F3D0.toInt(),
        0x00FFFFFF,
        0x00FFFFFF
    )

    // v3 Error / Emergency Stop: Dignified Coral-Crimson & Amber Pulse
    private val ERROR_SIRI_5 = intArrayOf(
        0xFFFB7185.toInt(), // Luminous Coral Rose
        0xFFF97316.toInt(), // Warm Amber
        0xFFF43F5E.toInt(), // Crisp Crimson
        0xFFFDA4AF.toInt(), // Soft Pearl Rose
        0xFFFB923C.toInt()  // Warm Apricot
    )
    private val ERROR_COLORS = intArrayOf(
        0xFFFB7185.toInt(),
        0xFFF97316.toInt(),
        0xFFF43F5E.toInt(),
        0xFFFDA4AF.toInt(),
        0xFFFB923C.toInt(),
        0xFFFB7185.toInt(),
        0xFFFB7185.toInt()
    )
    private val ERROR_GLINT = intArrayOf(
        0x00FFFFFF,
        0xE0FFE4E6.toInt(),
        0x00FFFFFF,
        0x00FFFFFF,
        0xA8FCA5A5.toInt(),
        0x00FFFFFF,
        0x00FFFFFF
    )

    fun paletteFor(mode: GlowMode): GlowPalette = when (mode) {
        GlowMode.RUNNING -> GlowPalette(
            siriColors5 = RUNNING_SIRI_5,
            sweepColors = RUNNING_COLORS,
            sweepPositions = MARQUEE_POSITIONS,
            glintColors = RUNNING_GLINT,
            glintPositions = GLINT_POSITIONS,
            outerRimDp = 4.2f,
            innerFeatherDp = 21.0f,
            baseOuterAlpha = 0.94f,
            baseInnerAlpha = 0.44f,
            baseGlintAlpha = 0.85f,
            waveAmplitude = 0.48f,
            rotationPeriodMs = 4_200L,
            breathPeriodMs = 2_800L
        )
        GlowMode.LISTENING_INPUT -> GlowPalette(
            siriColors5 = LISTENING_SIRI_5,
            sweepColors = LISTENING_COLORS,
            sweepPositions = MARQUEE_POSITIONS,
            glintColors = LISTENING_GLINT,
            glintPositions = GLINT_POSITIONS,
            outerRimDp = 3.8f,
            innerFeatherDp = 18.5f,
            baseOuterAlpha = 0.88f,
            baseInnerAlpha = 0.36f,
            baseGlintAlpha = 0.74f,
            waveAmplitude = 0.36f,
            rotationPeriodMs = 5_400L,
            breathPeriodMs = 2_600L
        )
        GlowMode.PAUSED_TAKEOVER -> GlowPalette(
            // Calm, gentle low-frequency warm amber-gold breathing reminder while user operates
            // the phone manually (CAPTCHA / login / payment) — zero distraction, zero touch block.
            siriColors5 = LISTENING_SIRI_5,
            sweepColors = LISTENING_COLORS,
            sweepPositions = MARQUEE_POSITIONS,
            glintColors = LISTENING_GLINT,
            glintPositions = GLINT_POSITIONS,
            outerRimDp = 3.2f,
            innerFeatherDp = 15.0f,
            baseOuterAlpha = 0.76f,
            baseInnerAlpha = 0.24f,
            baseGlintAlpha = 0.45f,
            waveAmplitude = 0.18f,
            rotationPeriodMs = 9_600L,
            breathPeriodMs = 4_200L
        )
        GlowMode.SUPPLEMENT_SENT_PULSE -> GlowPalette(
            siriColors5 = EMERALD_SIRI_5,
            sweepColors = EMERALD_COLORS,
            sweepPositions = MARQUEE_POSITIONS,
            glintColors = EMERALD_GLINT,
            glintPositions = GLINT_POSITIONS,
            outerRimDp = 4.8f,
            innerFeatherDp = 24.0f,
            baseOuterAlpha = 0.96f,
            baseInnerAlpha = 0.48f,
            baseGlintAlpha = 0.92f,
            waveAmplitude = 0.56f,
            rotationPeriodMs = 2_400L,
            breathPeriodMs = 850L
        )
        GlowMode.COMPLETED -> GlowPalette(
            siriColors5 = EMERALD_SIRI_5,
            sweepColors = EMERALD_COLORS,
            sweepPositions = MARQUEE_POSITIONS,
            glintColors = EMERALD_GLINT,
            glintPositions = GLINT_POSITIONS,
            outerRimDp = 4.4f,
            innerFeatherDp = 22.0f,
            baseOuterAlpha = 0.92f,
            baseInnerAlpha = 0.42f,
            baseGlintAlpha = 0.86f,
            waveAmplitude = 0.42f,
            rotationPeriodMs = 3_000L,
            breathPeriodMs = 1_050L
        )
        GlowMode.ERROR_STOPPED -> GlowPalette(
            siriColors5 = ERROR_SIRI_5,
            sweepColors = ERROR_COLORS,
            sweepPositions = MARQUEE_POSITIONS,
            glintColors = ERROR_GLINT,
            glintPositions = GLINT_POSITIONS,
            outerRimDp = 4.0f,
            innerFeatherDp = 19.0f,
            baseOuterAlpha = 0.90f,
            baseInnerAlpha = 0.38f,
            baseGlintAlpha = 0.78f,
            waveAmplitude = 0.38f,
            rotationPeriodMs = 3_200L,
            breathPeriodMs = 900L
        )
        GlowMode.IDLE -> GlowPalette(
            siriColors5 = RUNNING_SIRI_5,
            sweepColors = RUNNING_COLORS,
            sweepPositions = MARQUEE_POSITIONS,
            glintColors = RUNNING_GLINT,
            glintPositions = GLINT_POSITIONS,
            outerRimDp = 3.6f,
            innerFeatherDp = 16.0f,
            baseOuterAlpha = 0f,
            baseInnerAlpha = 0f,
            baseGlintAlpha = 0f,
            waveAmplitude = 0f,
            rotationPeriodMs = 4_200L,
            breathPeriodMs = 2_800L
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
     * Stateful controller driving smooth Siri marquee transitions, transient completion/error
     * fades, emerald supplement-sent surges, and reduced-motion static degradation.
     */
    class Controller(
        private val transitionDurationMs: Long = 360L,
        private val supplementPulseDurationMs: Long = SUPPLEMENT_PULSE_DURATION_MS,
        private val completedDurationMs: Long = COMPLETED_DURATION_MS,
        private val errorDurationMs: Long = ERROR_DURATION_MS
    ) {
        var mode: GlowMode = GlowMode.IDLE
            private set

        val currentMode: GlowMode
            get() = mode

        private var prevMode: GlowMode = GlowMode.IDLE
        private var transitionStartMs: Long = 0L
        private var modeEnteredMs: Long = 0L

        fun setMode(nextMode: GlowMode, nowMs: Long) {
            if (nextMode == mode && nextMode != GlowMode.SUPPLEMENT_SENT_PULSE) return
            prevMode = mode
            mode = nextMode
            transitionStartMs = nowMs
            modeEnteredMs = nowMs
        }

        fun evaluate(nowMs: Long, reduceMotion: Boolean): FrameSpec {
            if (mode == GlowMode.SUPPLEMENT_SENT_PULSE &&
                nowMs - modeEnteredMs >= supplementPulseDurationMs
            ) {
                prevMode = GlowMode.SUPPLEMENT_SENT_PULSE
                mode = GlowMode.RUNNING
                transitionStartMs = nowMs
                modeEnteredMs = nowMs
            } else if (mode == GlowMode.COMPLETED &&
                nowMs - modeEnteredMs >= completedDurationMs
            ) {
                prevMode = GlowMode.IDLE
                mode = GlowMode.IDLE
                transitionStartMs = nowMs
                modeEnteredMs = nowMs
            } else if (mode == GlowMode.ERROR_STOPPED &&
                nowMs - modeEnteredMs >= errorDurationMs
            ) {
                prevMode = GlowMode.IDLE
                mode = GlowMode.IDLE
                transitionStartMs = nowMs
                modeEnteredMs = nowMs
            }

            val fromPalette = paletteFor(prevMode)
            val toPalette = paletteFor(mode)

            val blend = if (transitionDurationMs <= 0L) {
                1f
            } else {
                val raw = ((nowMs - transitionStartMs).toFloat() / transitionDurationMs.toFloat())
                    .coerceIn(0f, 1f)
                // Smoothstep ease-in-out
                raw * raw * (3f - 2f * raw)
            }

            val blendedSiri5 = IntArray(toPalette.siriColors5.size) { idx ->
                val a = fromPalette.siriColors5[idx % fromPalette.siriColors5.size]
                val b = toPalette.siriColors5[idx]
                lerpArgb(a, b, blend)
            }

            val blendedColors = IntArray(toPalette.sweepColors.size) { idx ->
                val a = fromPalette.sweepColors[idx % fromPalette.sweepColors.size]
                val b = toPalette.sweepColors[idx]
                lerpArgb(a, b, blend)
            }

            val blendedGlint = IntArray(toPalette.glintColors.size) { idx ->
                val a = fromPalette.glintColors[idx % fromPalette.glintColors.size]
                val b = toPalette.glintColors[idx]
                lerpArgb(a, b, blend)
            }

            val outerRimDp = lerp(fromPalette.outerRimDp, toPalette.outerRimDp, blend)
            val innerFeatherDp = lerp(fromPalette.innerFeatherDp, toPalette.innerFeatherDp, blend)
            var outerAlpha = lerp(fromPalette.baseOuterAlpha, toPalette.baseOuterAlpha, blend)
            var innerAlpha = lerp(fromPalette.baseInnerAlpha, toPalette.baseInnerAlpha, blend)
            var glintAlpha = lerp(fromPalette.baseGlintAlpha, toPalette.baseGlintAlpha, blend)
            val waveAmp = if (reduceMotion) 0f else lerp(fromPalette.waveAmplitude, toPalette.waveAmplitude, blend)

            val elapsedInMode = (nowMs - modeEnteredMs).coerceAtLeast(0L)
            var envelope = 1f
            var transientActive = false

            when (mode) {
                GlowMode.IDLE -> {
                    envelope = 1f
                }
                GlowMode.SUPPLEMENT_SENT_PULSE -> {
                    val frac = (elapsedInMode.toFloat() / supplementPulseDurationMs.toFloat()).coerceIn(0f, 1f)
                    val surge = sin(frac * PI).toFloat().coerceIn(0f, 1f)
                    envelope = 0.85f + 0.30f * surge
                    transientActive = true
                }
                GlowMode.COMPLETED -> {
                    val frac = (elapsedInMode.toFloat() / completedDurationMs.toFloat()).coerceIn(0f, 1f)
                    envelope = if (frac < 0.22f) {
                        val rise = frac / 0.22f
                        0.82f + 0.26f * sin(rise * PI * 0.5).toFloat()
                    } else {
                        val fade = ((frac - 0.22f) / 0.78f).coerceIn(0f, 1f)
                        (1f - fade) * (1f - fade)
                    }
                    transientActive = frac < 1f
                }
                GlowMode.ERROR_STOPPED -> {
                    val frac = (elapsedInMode.toFloat() / errorDurationMs.toFloat()).coerceIn(0f, 1f)
                    val pulse = 0.65f + 0.35f * abs(sin(frac * PI * 2.0)).toFloat()
                    val tail = (1f - frac).coerceIn(0f, 1f)
                    envelope = pulse * tail
                    transientActive = frac < 1f
                }
                GlowMode.RUNNING, GlowMode.LISTENING_INPUT, GlowMode.PAUSED_TAKEOVER -> {
                    if (!reduceMotion) {
                        val phase = (nowMs % toPalette.breathPeriodMs).toFloat() /
                            toPalette.breathPeriodMs.toFloat()
                        val breath = 0.5f + 0.5f * cos(phase * PI * 2.0).toFloat()
                        envelope = if (mode == GlowMode.PAUSED_TAKEOVER) {
                            0.74f + 0.22f * breath
                        } else {
                            0.88f + 0.16f * breath
                        }
                    }
                }
            }

            outerAlpha = (outerAlpha * envelope).coerceIn(0f, 1f)
            innerAlpha = (innerAlpha * envelope).coerceIn(0f, 0.58f)
            glintAlpha = (glintAlpha * envelope).coerceIn(0f, 1f)

            val visible = outerAlpha > 0.01f || innerAlpha > 0.01f
            val timeSec = if (reduceMotion) 0.42f else ((nowMs % 600_000L).toFloat() / 1000f)

            val rotationDeg = if (reduceMotion) {
                24f
            } else {
                val period = toPalette.rotationPeriodMs.coerceAtLeast(1_000L)
                ((nowMs % period).toFloat() / period.toFloat()) * 360f
            }

            val glintRotationDeg = if (reduceMotion) {
                148f
            } else {
                val glintPeriod = (toPalette.rotationPeriodMs * 7L / 10L).coerceAtLeast(1_200L)
                360f - (((nowMs % glintPeriod).toFloat() / glintPeriod.toFloat()) * 360f)
            }

            val keepAnimating = visible && (
                blend < 0.999f ||
                    transientActive ||
                    (!reduceMotion && (mode == GlowMode.RUNNING || mode == GlowMode.LISTENING_INPUT || mode == GlowMode.PAUSED_TAKEOVER))
                )

            return FrameSpec(
                mode = mode,
                visible = visible,
                siriColors5 = blendedSiri5,
                sweepColors = blendedColors,
                sweepPositions = toPalette.sweepPositions,
                glintColors = blendedGlint,
                glintPositions = toPalette.glintPositions,
                outerRimDp = outerRimDp,
                innerFeatherDp = innerFeatherDp,
                outerAlpha = outerAlpha,
                innerAlpha = innerAlpha,
                glintAlpha = glintAlpha,
                waveAmplitude = waveAmp,
                timeSec = timeSec,
                rotationDegrees = rotationDeg,
                glintRotationDegrees = glintRotationDeg,
                shouldContinueAnimating = keepAnimating
            )
        }

        private fun lerp(a: Float, b: Float, f: Float): Float = a + (b - a) * f
    }
}
