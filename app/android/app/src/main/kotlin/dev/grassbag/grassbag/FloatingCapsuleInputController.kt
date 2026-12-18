package dev.grassbag.grassbag

import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min

/**
 * Pure, framework-free state machine & policy helpers for the Floating Capsule's
 * keyboard supplement input dock, WindowManager focus flag transitions, and
 * zero-obstruction gesture avoidance.
 *
 * Kept free of `android.*` UI dependencies so deterministic JVM JUnit tests can
 * verify every invariant without an emulator.
 */
internal object OverlayFocusPolicy {
    // Mirror standard WindowManager.LayoutParams flag bit constants for JVM-pure tests.
    const val FLAG_NOT_FOCUSABLE: Int = 0x00000008
    const val FLAG_NOT_TOUCHABLE: Int = 0x00000010
    const val FLAG_NOT_TOUCH_MODAL: Int = 0x00000020
    const val FLAG_LAYOUT_IN_SCREEN: Int = 0x00000100
    const val FLAG_LAYOUT_NO_LIMITS: Int = 0x00000200
    const val FLAG_WATCH_OUTSIDE_TOUCH: Int = 0x00040000
    const val FLAG_DIM_BEHIND: Int = 0x00000002
    const val FLAG_BLUR_BEHIND: Int = 0x00000004

    // Mirror WindowManager.LayoutParams.SOFT_INPUT_* bit constants.
    const val SOFT_INPUT_STATE_UNCHANGED: Int = 0x00000001
    const val SOFT_INPUT_STATE_ALWAYS_VISIBLE: Int = 0x00000005
    const val SOFT_INPUT_ADJUST_RESIZE: Int = 0x00000010

    /**
     * Compact / Card / Orb flags: ALWAYS includes `FLAG_NOT_FOCUSABLE | FLAG_NOT_TOUCH_MODAL`
     * so the underlying app keeps full keyboard & back-button focus at all times.
     */
    fun compactFlags(injectingGesture: Boolean = false): Int {
        var flags = FLAG_NOT_FOCUSABLE or
            FLAG_NOT_TOUCH_MODAL or
            FLAG_LAYOUT_IN_SCREEN or
            FLAG_LAYOUT_NO_LIMITS
        if (injectingGesture) {
            flags = flags or FLAG_NOT_TOUCHABLE
        }
        return flags
    }

    /**
     * Expanded keyboard input dock flags:
     * - Removes `FLAG_NOT_FOCUSABLE` so the single-line EditText receives IME input & `KEYCODE_BACK`.
     * - Keeps `FLAG_NOT_TOUCH_MODAL | FLAG_WATCH_OUTSIDE_TOUCH` so tapping outside immediately
     *   dismisses the keyboard & input bar without blocking the upper viewport.
     * - Excludes `FLAG_LAYOUT_IN_SCREEN` so Android 11+ `WindowInsets.Type.ime()` cleanly lifts
     *   the `Gravity.BOTTOM` dock flush above the soft keyboard (never hidden behind IME!).
     * - NEVER sets `FLAG_DIM_BEHIND`, `FLAG_BLUR_BEHIND`, or `FLAG_NOT_TOUCHABLE`.
     */
    fun inputDockFlags(): Int =
        FLAG_NOT_TOUCH_MODAL or
            FLAG_WATCH_OUTSIDE_TOUCH

    fun inputSoftInputMode(): Int = SOFT_INPUT_ADJUST_RESIZE or SOFT_INPUT_STATE_ALWAYS_VISIBLE

    fun compactSoftInputMode(): Int = SOFT_INPUT_STATE_UNCHANGED

    /** Removes `FLAG_NOT_FOCUSABLE` safely from an existing flag mask. */
    fun enterInputFlags(currentFlags: Int): Int =
        ((currentFlags and FLAG_NOT_FOCUSABLE.inv()) and FLAG_NOT_TOUCHABLE.inv()
            and FLAG_LAYOUT_IN_SCREEN.inv() and FLAG_LAYOUT_NO_LIMITS.inv()
            and FLAG_DIM_BEHIND.inv() and FLAG_BLUR_BEHIND.inv()) or
            FLAG_NOT_TOUCH_MODAL or
            FLAG_WATCH_OUTSIDE_TOUCH

    /** Restores `FLAG_NOT_FOCUSABLE` safely and drops `FLAG_WATCH_OUTSIDE_TOUCH`. */
    fun exitInputFlags(currentFlags: Int, injectingGesture: Boolean = false): Int {
        var next = (currentFlags and FLAG_WATCH_OUTSIDE_TOUCH.inv()
            and FLAG_DIM_BEHIND.inv() and FLAG_BLUR_BEHIND.inv()) or
            FLAG_NOT_FOCUSABLE or
            FLAG_NOT_TOUCH_MODAL or
            FLAG_LAYOUT_IN_SCREEN or
            FLAG_LAYOUT_NO_LIMITS
        next = if (injectingGesture) {
            next or FLAG_NOT_TOUCHABLE
        } else {
            next and FLAG_NOT_TOUCHABLE.inv()
        }
        return next
    }
}

/**
 * Cleans, validates, clamps, and deduplicates supplemental instructions entered from the capsule.
 */
internal object SupplementInputSanitizer {
    const val MAX_LENGTH: Int = 500
    const val DEFAULT_THROTTLE_MS: Long = 300L

    data class SanitizeOutcome(
        val text: String?,
        val truncated: Boolean,
        val rejectedReason: String?
    )

    fun sanitize(raw: String?, maxLength: Int = MAX_LENGTH): SanitizeOutcome {
        if (raw == null) return SanitizeOutcome(null, false, "empty")
        val sb = StringBuilder(raw.length)
        for (ch in raw) {
            when {
                ch == '\n' || ch == '\r' || ch == '\t' -> sb.append(' ')
                ch.code < 0x20 || ch.code == 0x7F -> continue
                else -> sb.append(ch)
            }
        }
        val collapsed = sb.toString().replace(Regex("\\s{2,}"), " ").trim()
        if (collapsed.isEmpty()) {
            return SanitizeOutcome(null, false, "blank")
        }
        val limit = maxLength.coerceAtLeast(1)
        return if (collapsed.length > limit) {
            SanitizeOutcome(collapsed.substring(0, limit).trimEnd(), true, null)
        } else {
            SanitizeOutcome(collapsed, false, null)
        }
    }
}

/**
 * Pure deterministic controller for the Capsule's "tap keyboard -> type -> dismiss -> dispatch"
 * zero-residue lifecycle.
 */
internal class FloatingCapsuleInputController(
    private val throttleMs: Long = SupplementInputSanitizer.DEFAULT_THROTTLE_MS,
    private val postDismissDispatchDelayMs: Long = 200L
) {
    enum class DismissReason {
        SUBMITTED,
        CLOSE_BUTTON,
        OUTSIDE_TOUCH,
        BACK_KEY,
        HIDE_OR_DESTROY
    }

    data class OpenPlan(
        val windowFlags: Int,
        val softInputMode: Int,
        val showSoftKeyboard: Boolean,
        val suspendPhoneAutomation: Boolean,
        val notifyInputStateActive: Boolean
    )

    data class ClosePlan(
        val reason: DismissReason,
        val hideKeyboardFirst: Boolean,
        val restoreWindowFlags: Int,
        val restoreSoftInputMode: Int,
        val restoreForm: PhoneOverlayGeometry.HudForm,
        val restoreAnchor: PhoneOverlayGeometry.HorizontalAnchor,
        val restoreYFraction: Float,
        val resumePhoneAutomation: Boolean,
        val notifyInputStateInactive: Boolean,
        val dispatchText: String? = null,
        val dispatchDelayMs: Long = 0L
    )

    sealed class SubmitOutcome {
        data class Accepted(
            val text: String,
            val truncated: Boolean,
            val closePlan: ClosePlan
        ) : SubmitOutcome()

        data class Rejected(val reason: String) : SubmitOutcome()
    }

    var isInputOpen: Boolean = false
        private set

    var savedForm: PhoneOverlayGeometry.HudForm = PhoneOverlayGeometry.HudForm.CAPSULE
        private set

    var savedAnchor: PhoneOverlayGeometry.HorizontalAnchor = PhoneOverlayGeometry.HorizontalAnchor.CENTER
        private set

    var savedYFraction: Float = PhoneOverlayGeometry.DEFAULT_TOP_ZONE_Y_FRACTION
        private set

    var currentWindowFlags: Int = OverlayFocusPolicy.compactFlags()
        private set

    private var lastSubmittedAtMs: Long = -1L
    private var lastSubmittedText: String = ""

    fun openInput(
        currentForm: PhoneOverlayGeometry.HudForm,
        currentAnchor: PhoneOverlayGeometry.HorizontalAnchor,
        currentYFraction: Float
    ): OpenPlan {
        if (!isInputOpen) {
            savedForm = if (currentForm == PhoneOverlayGeometry.HudForm.INPUT) {
                PhoneOverlayGeometry.HudForm.CAPSULE
            } else {
                currentForm
            }
            savedAnchor = currentAnchor
            savedYFraction = currentYFraction
        }
        isInputOpen = true
        currentWindowFlags = OverlayFocusPolicy.inputDockFlags()
        return OpenPlan(
            windowFlags = currentWindowFlags,
            softInputMode = OverlayFocusPolicy.inputSoftInputMode(),
            showSoftKeyboard = true,
            suspendPhoneAutomation = true,
            notifyInputStateActive = true
        )
    }

    fun dismissInput(
        reason: DismissReason,
        injectingGesture: Boolean = false
    ): ClosePlan? {
        if (!isInputOpen) {
            // Still enforce compact non-focusable flags defensively on HIDE_OR_DESTROY.
            currentWindowFlags = OverlayFocusPolicy.compactFlags(injectingGesture)
            return null
        }
        isInputOpen = false
        currentWindowFlags = OverlayFocusPolicy.compactFlags(injectingGesture)
        val targetForm = if (savedForm == PhoneOverlayGeometry.HudForm.ORB) {
            PhoneOverlayGeometry.HudForm.CAPSULE
        } else if (savedForm == PhoneOverlayGeometry.HudForm.CARD) {
            PhoneOverlayGeometry.HudForm.CAPSULE
        } else {
            PhoneOverlayGeometry.HudForm.CAPSULE
        }
        return ClosePlan(
            reason = reason,
            hideKeyboardFirst = true,
            restoreWindowFlags = currentWindowFlags,
            restoreSoftInputMode = OverlayFocusPolicy.compactSoftInputMode(),
            restoreForm = targetForm,
            restoreAnchor = savedAnchor,
            restoreYFraction = savedYFraction,
            resumePhoneAutomation = true,
            notifyInputStateInactive = true,
            dispatchText = null,
            dispatchDelayMs = 0L
        )
    }

    fun submitInstruction(
        rawText: String?,
        nowMs: Long,
        injectingGesture: Boolean = false
    ): SubmitOutcome {
        val sanitized = SupplementInputSanitizer.sanitize(rawText)
        val clean = sanitized.text ?: return SubmitOutcome.Rejected(sanitized.rejectedReason ?: "blank")
        if (lastSubmittedAtMs >= 0L &&
            nowMs - lastSubmittedAtMs in 0L until throttleMs &&
            (clean == lastSubmittedText || nowMs - lastSubmittedAtMs < throttleMs)
        ) {
            return SubmitOutcome.Rejected("throttled")
        }
        lastSubmittedAtMs = nowMs
        lastSubmittedText = clean

        isInputOpen = false
        currentWindowFlags = OverlayFocusPolicy.compactFlags(injectingGesture)
        val closePlan = ClosePlan(
            reason = DismissReason.SUBMITTED,
            hideKeyboardFirst = true,
            restoreWindowFlags = currentWindowFlags,
            restoreSoftInputMode = OverlayFocusPolicy.compactSoftInputMode(),
            restoreForm = PhoneOverlayGeometry.HudForm.CAPSULE,
            restoreAnchor = savedAnchor,
            restoreYFraction = savedYFraction,
            resumePhoneAutomation = true,
            notifyInputStateInactive = true,
            dispatchText = clean,
            dispatchDelayMs = postDismissDispatchDelayMs
        )
        return SubmitOutcome.Accepted(
            text = clean,
            truncated = sanitized.truncated,
            closePlan = closePlan
        )
    }

    fun reset() {
        isInputOpen = false
        currentWindowFlags = OverlayFocusPolicy.compactFlags()
        lastSubmittedAtMs = -1L
        lastSubmittedText = ""
    }
}

/**
 * Pure geometric zero-obstruction avoidance policy: decides whether an incoming main-screen
 * gesture overlaps the floating capsule so the capsule can transiently hide and let the
 * gesture pass cleanly to the underlying app, while NEVER bypassing safety confirmations,
 * handoff cards, virtual display monitor, or active keyboard input.
 */
internal object CapsuleGestureAvoidancePolicy {
    data class Box(val left: Int, val top: Int, val right: Int, val bottom: Int) {
        val width: Int get() = right - left
        val height: Int get() = bottom - top
    }

    enum class Action {
        /** Target point does not touch any overlay; dispatch normally. */
        CLEAR,
        /** Only the floating HUD capsule/orb/card overlaps; transiently hide HUD during gesture! */
        DODGE_HUD_TRANSIENTLY,
        /** Confirm card, handoff card, virtual monitor, or active keyboard/input covers target; BLOCK! */
        BLOCK_HARD_OBSTACLE
    }

    fun overlapsPoint(box: Box?, x: Float, y: Float, padPx: Int): Boolean {
        if (box == null || box.width <= 0 || box.height <= 0) return false
        if (!x.isFinite() || !y.isFinite()) return true
        return x >= box.left - padPx &&
            x < box.right + padPx &&
            y >= box.top - padPx &&
            y < box.bottom + padPx
    }

    fun overlapsSegment(
        box: Box?,
        x1: Float,
        y1: Float,
        x2: Float,
        y2: Float,
        padPx: Int
    ): Boolean {
        if (box == null || box.width <= 0 || box.height <= 0) return false
        if (overlapsPoint(box, x1, y1, padPx) || overlapsPoint(box, x2, y2, padPx)) return true
        val minX = min(x1, x2)
        val maxX = max(x1, x2)
        val minY = min(y1, y2)
        val maxY = max(y1, y2)
        val expandedLeft = (box.left - padPx).toFloat()
        val expandedRight = (box.right + padPx).toFloat()
        val expandedTop = (box.top - padPx).toFloat()
        val expandedBottom = (box.bottom + padPx).toFloat()
        if (maxX < expandedLeft || minX > expandedRight || maxY < expandedTop || minY > expandedBottom) {
            return false
        }
        // Sample along the segment to detect swipe lines passing right across the capsule.
        val steps = 8
        for (i in 1 until steps) {
            val t = i.toFloat() / steps.toFloat()
            val sx = x1 + (x2 - x1) * t
            val sy = y1 + (y2 - y1) * t
            if (overlapsPoint(box, sx, sy, padPx)) return true
        }
        return false
    }

    fun evaluateMainGesture(
        x: Float,
        y: Float,
        hudVisible: Boolean,
        hudInputOpen: Boolean,
        hudBox: Box?,
        confirmActive: Boolean,
        confirmBox: Box?,
        handoffActive: Boolean,
        handoffBox: Box?,
        virtualMonitorBox: Box?,
        padPx: Int
    ): Action {
        if (hudInputOpen) return Action.BLOCK_HARD_OBSTACLE
        if (confirmActive && overlapsPoint(confirmBox, x, y, padPx)) {
            return Action.BLOCK_HARD_OBSTACLE
        }
        if (handoffActive && overlapsPoint(handoffBox, x, y, padPx)) {
            return Action.BLOCK_HARD_OBSTACLE
        }
        if (overlapsPoint(virtualMonitorBox, x, y, padPx)) {
            return Action.BLOCK_HARD_OBSTACLE
        }
        if (hudVisible && overlapsPoint(hudBox, x, y, padPx)) {
            return Action.DODGE_HUD_TRANSIENTLY
        }
        return Action.CLEAR
    }

    fun evaluateMainSwipe(
        x1: Float,
        y1: Float,
        x2: Float,
        y2: Float,
        hudVisible: Boolean,
        hudInputOpen: Boolean,
        hudBox: Box?,
        confirmActive: Boolean,
        confirmBox: Box?,
        handoffActive: Boolean,
        handoffBox: Box?,
        virtualMonitorBox: Box?,
        padPx: Int
    ): Action {
        if (hudInputOpen) return Action.BLOCK_HARD_OBSTACLE
        if (confirmActive && overlapsPoint(confirmBox, x1, y1, padPx)) {
            return Action.BLOCK_HARD_OBSTACLE
        }
        if (handoffActive && overlapsPoint(handoffBox, x1, y1, padPx)) {
            return Action.BLOCK_HARD_OBSTACLE
        }
        if (overlapsPoint(virtualMonitorBox, x1, y1, padPx)) {
            return Action.BLOCK_HARD_OBSTACLE
        }
        if (hudVisible && overlapsSegment(hudBox, x1, y1, x2, y2, padPx)) {
            return Action.DODGE_HUD_TRANSIENTLY
        }
        return Action.CLEAR
    }
}
