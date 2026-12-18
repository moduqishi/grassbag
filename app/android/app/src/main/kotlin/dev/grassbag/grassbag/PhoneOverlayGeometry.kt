package dev.grassbag.grassbag

import kotlin.math.abs
import kotlin.math.roundToInt

/**
 * Pure, framework-free layout, width-hysteresis, obstacle-avoidance, magnetic edge-snap,
 * and hold-to-stop physics for GrassBag's Liquid Glass Capsule & Virtual Screen PiP overlays.
 *
 * Kept free of `android.*` dependencies so standalone JVM unit tests (`kotlinc`) can verify
 * every geometric invariant deterministically.
 */
internal object PhoneOverlayGeometry {

    enum class HorizontalAnchor {
        LEFT,
        CENTER,
        RIGHT;

        companion object {
            fun fromKey(raw: String?): HorizontalAnchor = when (raw?.trim()?.uppercase()) {
                "LEFT" -> LEFT
                "RIGHT" -> RIGHT
                else -> CENTER
            }
        }
    }

    enum class EdgeSide {
        LEFT,
        RIGHT;

        companion object {
            fun fromKey(raw: String?): EdgeSide =
                if (raw?.trim()?.equals("LEFT", ignoreCase = true) == true) LEFT else RIGHT
        }
    }

    enum class HudForm {
        CAPSULE,
        CARD,
        INPUT,
        ORB
    }

    data class TopAnchoredBox(
        val x: Int,
        val topY: Int,
        val bottomY: Int
    )

    data class BottomAnchoredBox(
        val x: Int,
        val bottomOffset: Int,
        val topY: Int,
        val bottomY: Int
    )

    /**
     * Default ergonomic top-safe-zone placement (near the top status-bar safe edge, centered
     * horizontally) so the slim 38dp capsule stays completely clear of primary app content,
     * lists, input composers, and bottom navigation bars.
     */
    const val DEFAULT_TOP_ZONE_Y_FRACTION = 0.0f

    /**
     * Legacy lower-center thumb-zone placement kept for backward compatibility.
     */
    const val DEFAULT_THUMB_ZONE_Y_FRACTION = 0.73f

    /**
     * Resolves horizontal `x` and `Gravity.TOP` `topY` for the slim top-safe-zone Capsule /
     * Downward Control Card, clamping inside safe screen insets and avoiding bottom IME/cards.
     */
    fun resolveTopAnchoredBox(
        screenWidth: Int,
        screenHeight: Int,
        safeTop: Int,
        safeBottom: Int,
        boxWidth: Int,
        boxHeight: Int,
        marginPx: Int,
        anchor: HorizontalAnchor,
        preferredYFraction: Float = DEFAULT_TOP_ZONE_Y_FRACTION,
        imeTopY: Int? = null,
        confirmCardTopY: Int? = null,
        obstacleGapPx: Int = marginPx
    ): TopAnchoredBox {
        val sw = screenWidth.coerceAtLeast(1)
        val sh = screenHeight.coerceAtLeast(1)
        val w = boxWidth.coerceIn(1, sw)
        val h = boxHeight.coerceIn(1, sh)
        val margin = marginPx.coerceAtLeast(0)

        val minX = margin
        val maxX = (sw - w - margin).coerceAtLeast(minX)
        val x = when (anchor) {
            HorizontalAnchor.LEFT -> minX
            HorizontalAnchor.CENTER -> ((sw - w) / 2).coerceIn(minX, maxX)
            HorizontalAnchor.RIGHT -> maxX
        }

        val minTopY = safeTop + margin
        val defaultMaxTopY = (sh - safeBottom - margin - h).coerceAtLeast(minTopY)
        var ceilingTopY = defaultMaxTopY
        if (imeTopY != null && imeTopY in 1 until sh) {
            ceilingTopY = minOf(ceilingTopY, (imeTopY - obstacleGapPx - h).coerceAtLeast(minTopY))
        }
        if (confirmCardTopY != null && confirmCardTopY in 1 until sh) {
            ceilingTopY = minOf(ceilingTopY, (confirmCardTopY - obstacleGapPx - h).coerceAtLeast(minTopY))
        }

        val usableSpan = (defaultMaxTopY - minTopY).coerceAtLeast(0)
        val frac = preferredYFraction.coerceIn(0f, 1f)
        val desiredTopY = minTopY + (usableSpan * frac).roundToInt()
        val topY = desiredTopY.coerceAtMost(ceilingTopY).coerceIn(minTopY, defaultMaxTopY)
        return TopAnchoredBox(
            x = x,
            topY = topY,
            bottomY = topY + h
        )
    }

    /**
     * Converts a user-dragged top-anchored capsule `topY` into a normalized `[0.0..1.0]` fraction.
     */
    fun topYToFraction(
        topY: Int,
        screenHeight: Int,
        safeTop: Int,
        safeBottom: Int,
        boxHeight: Int,
        marginPx: Int
    ): Float {
        val minTopY = safeTop + marginPx
        val maxTopY = (screenHeight - safeBottom - marginPx - boxHeight).coerceAtLeast(minTopY)
        val usable = (maxTopY - minTopY).coerceAtLeast(1)
        return ((topY - minTopY).toFloat() / usable.toFloat()).coerceIn(0f, 1f)
    }

    /**
     * Resolves horizontal `x` and `Gravity.BOTTOM` `bottomOffset` for the Capsule / Upward Card,
     * automatically dodging bottom obstacles (IME soft keyboard and bottom Confirmation Cards)
     * with [obstacleGapPx] clearance while clamping cleanly inside safe screen insets.
     */
    fun resolveBottomAnchoredBox(
        screenWidth: Int,
        screenHeight: Int,
        safeTop: Int,
        safeBottom: Int,
        boxWidth: Int,
        boxHeight: Int,
        marginPx: Int,
        anchor: HorizontalAnchor,
        preferredBottomYFraction: Float = DEFAULT_THUMB_ZONE_Y_FRACTION,
        imeTopY: Int? = null,
        confirmCardTopY: Int? = null,
        obstacleGapPx: Int = marginPx
    ): BottomAnchoredBox {
        val sw = screenWidth.coerceAtLeast(1)
        val sh = screenHeight.coerceAtLeast(1)
        val w = boxWidth.coerceIn(1, sw)
        val h = boxHeight.coerceIn(1, sh)
        val margin = marginPx.coerceAtLeast(0)

        val minX = margin
        val maxX = (sw - w - margin).coerceAtLeast(minX)
        val x = when (anchor) {
            HorizontalAnchor.LEFT -> minX
            HorizontalAnchor.CENTER -> ((sw - w) / 2).coerceIn(minX, maxX)
            HorizontalAnchor.RIGHT -> maxX
        }

        val minTopY = safeTop + margin
        val defaultMaxBottomY = (sh - safeBottom - margin).coerceAtLeast(minTopY + h)

        var ceilingBottomY = defaultMaxBottomY
        if (imeTopY != null && imeTopY in 1 until sh) {
            ceilingBottomY = minOf(ceilingBottomY, imeTopY - obstacleGapPx)
        }
        if (confirmCardTopY != null && confirmCardTopY in 1 until sh) {
            ceilingBottomY = minOf(ceilingBottomY, confirmCardTopY - obstacleGapPx)
        }

        val safeSpan = (defaultMaxBottomY - minTopY).coerceAtLeast(1)
        val frac = preferredBottomYFraction.coerceIn(0.15f, 0.96f)
        val desiredBottomY = minTopY + h + ((safeSpan - h).coerceAtLeast(0) * frac).roundToInt()

        val clampedBottomY = desiredBottomY
            .coerceAtMost(ceilingBottomY)
            .coerceIn(minTopY + h, defaultMaxBottomY)
        val topY = clampedBottomY - h
        val bottomOffset = (sh - clampedBottomY).coerceAtLeast(0)
        return BottomAnchoredBox(
            x = x,
            bottomOffset = bottomOffset,
            topY = topY,
            bottomY = clampedBottomY
        )
    }

    /**
     * Converts a user-dragged capsule/card bottom-Y coordinate back into a normalized
     * [0.15..0.96] vertical preference fraction within the unobstructed safe area.
     */
    fun bottomYToFraction(
        bottomY: Int,
        screenHeight: Int,
        safeTop: Int,
        safeBottom: Int,
        boxHeight: Int,
        marginPx: Int
    ): Float {
        val minTopY = safeTop + marginPx
        val maxBottomY = (screenHeight - safeBottom - marginPx).coerceAtLeast(minTopY + boxHeight)
        val usable = (maxBottomY - (minTopY + boxHeight)).coerceAtLeast(1)
        val raw = (bottomY - (minTopY + boxHeight)).toFloat() / usable.toFloat()
        return raw.coerceIn(0.15f, 0.96f)
    }

    /**
     * Chooses the nearest horizontal anchor (`LEFT` / `CENTER` / `RIGHT`) after dragging the capsule,
     * factoring in horizontal fling velocity (`px/s`).
     */
    fun snapHorizontalAnchor(
        boxCenterX: Float,
        screenWidth: Int,
        velocityXPerSec: Float = 0f,
        flingThresholdPxPerSec: Float = 900f
    ): HorizontalAnchor {
        if (screenWidth <= 0) return HorizontalAnchor.CENTER
        val projectedX = if (abs(velocityXPerSec) >= flingThresholdPxPerSec) {
            boxCenterX + velocityXPerSec * 0.14f
        } else {
            boxCenterX
        }
        val third = screenWidth / 3f
        return when {
            projectedX < third -> HorizontalAnchor.LEFT
            projectedX > third * 2f -> HorizontalAnchor.RIGHT
            else -> HorizontalAnchor.CENTER
        }
    }

    /**
     * Detects whether a horizontal capsule drag pushed far enough past the screen bezel
     * (or flung fast toward the nearest edge) to fold automatically into the Edge-Docked Orb.
     */
    fun detectPastEdgeFold(
        rawLeftX: Float,
        boxWidth: Int,
        screenWidth: Int,
        pastEdgeThresholdPx: Int,
        velocityXPerSec: Float = 0f,
        edgeFlingVelocityPxPerSec: Float = 1_350f
    ): EdgeSide? {
        if (screenWidth <= 0) return null
        val rightX = rawLeftX + boxWidth
        if (rawLeftX <= -pastEdgeThresholdPx) return EdgeSide.LEFT
        if (rightX >= screenWidth + pastEdgeThresholdPx) return EdgeSide.RIGHT
        if (rawLeftX < pastEdgeThresholdPx && velocityXPerSec <= -edgeFlingVelocityPxPerSec) {
            return EdgeSide.LEFT
        }
        if (rightX > screenWidth - pastEdgeThresholdPx && velocityXPerSec >= edgeFlingVelocityPxPerSec) {
            return EdgeSide.RIGHT
        }
        return null
    }

    /**
     *Chooses which screen edge the Orb should dock to given current position and horizontal velocity.
     */
    fun snapEdgeSide(
        centerX: Float,
        screenWidth: Int,
        velocityXPerSec: Float = 0f,
        flingVelocityPxPerSec: Float = 850f
    ): EdgeSide {
        if (abs(velocityXPerSec) >= flingVelocityPxPerSec) {
            return if (velocityXPerSec < 0f) EdgeSide.LEFT else EdgeSide.RIGHT
        }
        return if (centerX < screenWidth / 2f) EdgeSide.LEFT else EdgeSide.RIGHT
    }

    /**
     * Computes the Orb's horizontal `x` coordinate (`Gravity.TOP | Gravity.START`):
     *  - Awake: rests cleanly [edgeMarginPx] inside the bezel.
     *  - Idle tucked: tucks half-way into the bezel by [tuckHiddenPx] so it stays out of the way.
     */
    fun resolveOrbX(
        side: EdgeSide,
        screenWidth: Int,
        orbSizePx: Int,
        edgeMarginPx: Int,
        tucked: Boolean,
        tuckHiddenPx: Int = (orbSizePx * 0.44f).roundToInt()
    ): Int = when (side) {
        EdgeSide.LEFT -> if (tucked) -tuckHiddenPx else edgeMarginPx
        EdgeSide.RIGHT -> if (tucked) {
            screenWidth - orbSizePx + tuckHiddenPx
        } else {
            (screenWidth - orbSizePx - edgeMarginPx).coerceAtLeast(0)
        }
    }

    /**
     * Prevents two edge-docked floating pills/orbs (e.g., Main Phone-Control Orb and Virtual Screen
     * Docked Capsule) from overlapping when docked on the same edge.
     */
    fun resolveNonOverlappingEdgeTopY(
        desiredTopY: Int,
        ownHeight: Int,
        safeTop: Int,
        safeBottom: Int,
        screenHeight: Int,
        marginPx: Int,
        otherSide: EdgeSide?,
        ownSide: EdgeSide,
        otherTopY: Int?,
        otherHeight: Int = 0,
        minGapPx: Int = marginPx
    ): Int {
        val minTop = safeTop + marginPx
        val maxTop = (screenHeight - safeBottom - marginPx - ownHeight).coerceAtLeast(minTop)
        val clamped = desiredTopY.coerceIn(minTop, maxTop)
        if (otherSide != ownSide || otherTopY == null || otherHeight <= 0) {
            return clamped
        }
        val ownBottom = clamped + ownHeight
        val otherBottom = otherTopY + otherHeight
        val overlaps = clamped < (otherBottom + minGapPx) && ownBottom > (otherTopY - minGapPx)
        if (!overlaps) return clamped

        val aboveCandidate = otherTopY - minGapPx - ownHeight
        val belowCandidate = otherBottom + minGapPx
        return when {
            belowCandidate <= maxTop -> belowCandidate
            aboveCandidate >= minTop -> aboveCandidate
            else -> clamped
        }
    }

    /**
     * Dynamic width stabilizer for the Liquid Glass Capsule:
     *  - Quantizes desired widths to [stepPx] increments (e.g. `8dp`).
     *  - Grows **immediately** when longer text arrives so labels never clip needlessly.
     *  - Shrinks **only** after [shrinkHoldMs] (`1,200ms`) AND when at least [shrinkSlackPx]
     *    (`24dp`) narrower, eliminating jitter across rapid consecutive agent steps.
     */
    class CapsuleWidthStabilizer(
        private val minWidthPx: Int,
        private val maxWidthPx: Int,
        private val stepPx: Int,
        private val shrinkSlackPx: Int,
        private val shrinkHoldMs: Long = 1_200L
    ) {
        var currentWidthPx: Int = 0
            private set
        private var shrinkCandidateSinceMs: Long = -1L

        fun reset() {
            currentWidthPx = 0
            shrinkCandidateSinceMs = -1L
        }

        fun quantize(rawWidthPx: Int): Int {
            val step = stepPx.coerceAtLeast(1)
            val lo = minWidthPx.coerceAtLeast(1)
            val hi = maxWidthPx.coerceAtLeast(lo)
            val stepped = ((rawWidthPx + step - 1) / step) * step
            return stepped.coerceIn(lo, hi)
        }

        fun update(desiredRawWidthPx: Int, nowMs: Long, forceExact: Boolean = false): Int {
            val target = quantize(desiredRawWidthPx)
            if (forceExact || currentWidthPx <= 0) {
                currentWidthPx = target
                shrinkCandidateSinceMs = -1L
                return currentWidthPx
            }
            if (target > currentWidthPx) {
                currentWidthPx = target
                shrinkCandidateSinceMs = -1L
                return currentWidthPx
            }
            val slack = currentWidthPx - target
            if (slack < shrinkSlackPx) {
                shrinkCandidateSinceMs = -1L
                return currentWidthPx
            }
            if (shrinkCandidateSinceMs < 0L) {
                shrinkCandidateSinceMs = nowMs
                return currentWidthPx
            }
            if (nowMs - shrinkCandidateSinceMs >= shrinkHoldMs) {
                currentWidthPx = target
                shrinkCandidateSinceMs = -1L
            }
            return currentWidthPx
        }
    }

    /**
     * Pure state tracker for the 1-second Press-and-Hold Emergency Stop gesture on docked orbs.
     */
    class HoldToStopTracker(
        private val holdDurationMs: Long = 950L
    ) {
        private var downAtMs: Long = -1L
        var triggered: Boolean = false
            private set
        var cancelledByDrag: Boolean = false
            private set

        val isArmed: Boolean
            get() = downAtMs >= 0L && !triggered && !cancelledByDrag

        fun onDown(nowMs: Long) {
            downAtMs = nowMs
            triggered = false
            cancelledByDrag = false
        }

        fun onDragExceededSlop() {
            cancelledByDrag = true
        }

        fun progress(nowMs: Long): Float {
            if (!isArmed) return if (triggered) 1f else 0f
            val elapsed = (nowMs - downAtMs).coerceAtLeast(0L)
            return (elapsed.toFloat() / holdDurationMs.coerceAtLeast(1L).toFloat()).coerceIn(0f, 1f)
        }

        /**
         * Advances the timer and returns `true` **exactly once** when the hold reaches 100%.
         */
        fun pollTrigger(nowMs: Long): Boolean {
            if (!isArmed) return false
            if (nowMs - downAtMs >= holdDurationMs) {
                triggered = true
                return true
            }
            return false
        }

        fun reset() {
            downAtMs = -1L
            triggered = false
            cancelledByDrag = false
        }
    }
}
