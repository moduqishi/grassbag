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
     * Expanded step-timeline card flags:
     * - ALWAYS keeps `FLAG_NOT_FOCUSABLE | FLAG_NOT_TOUCH_MODAL` (never steals back key or app focus).
     * - Adds `FLAG_WATCH_OUTSIDE_TOUCH` so tapping outside the floating timeline card smoothly
     *   collapses it back to the compact top capsule.
     * - NEVER sets `FLAG_DIM_BEHIND` or `FLAG_BLUR_BEHIND`.
     */
    fun expandedCardFlags(injectingGesture: Boolean = false): Int {
        var flags = FLAG_NOT_FOCUSABLE or
            FLAG_NOT_TOUCH_MODAL or
            FLAG_WATCH_OUTSIDE_TOUCH or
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

/**
 * Pure, JVM-testable step timeline tracker powering the DSHGo-inspired expanded detailed
 * steps panel inside the top Liquid Glass floating capsule.
 *
 * Tracks completed actions (with real elapsed duration), the live active step (with detail/target),
 * and user supplement instructions injected via the keyboard dock.
 */
internal class PhoneControlStepTimeline(
    private val maxEntries: Int = 14
) {
    enum class StepKind {
        COMPLETED,
        RUNNING,
        USER_SUPPLEMENT,
        TAKEOVER_NEEDED,
        ERROR
    }

    data class StepEntry(
        val id: Int,
        val stepNumber: Int,
        val kind: StepKind,
        val title: String,
        val detail: String?,
        val startedAtMs: Long,
        val durationMs: Long?
    )

    private val items = ArrayList<StepEntry>()
    private var nextId = 1
    private var actionStepCounter = 0

    fun clear() {
        items.clear()
        nextId = 1
        actionStepCounter = 0
    }

    fun entries(): List<StepEntry> = items.toList()

    fun activeStepNumber(): Int = actionStepCounter

    fun recordAction(title: String, detail: String?, nowMs: Long): StepEntry {
        val cleanTitle = title.trim().ifBlank { "正在操控手机…" }
        val cleanDetail = detail?.trim()?.takeIf { it.isNotBlank() && it != cleanTitle }

        // If latest entry is already RUNNING with the exact same title, update its detail in place.
        val lastIdx = items.indexOfLast { it.kind == StepKind.RUNNING }
        if (lastIdx >= 0 && items[lastIdx].title == cleanTitle) {
            val updated = items[lastIdx].copy(detail = cleanDetail ?: items[lastIdx].detail)
            items[lastIdx] = updated
            return updated
        }

        // Mark any previously RUNNING step as COMPLETED with its real elapsed duration.
        if (lastIdx >= 0) {
            val prev = items[lastIdx]
            val elapsed = (nowMs - prev.startedAtMs).coerceAtLeast(100L)
            items[lastIdx] = prev.copy(kind = StepKind.COMPLETED, durationMs = elapsed)
        }

        actionStepCounter += 1
        val entry = StepEntry(
            id = nextId++,
            stepNumber = actionStepCounter,
            kind = StepKind.RUNNING,
            title = cleanTitle,
            detail = cleanDetail,
            startedAtMs = nowMs,
            durationMs = null
        )
        items.add(entry)
        trimToMax()
        return entry
    }

    fun recordUserSupplement(text: String, nowMs: Long): StepEntry? {
        val clean = SupplementInputSanitizer.sanitize(text).text ?: return null
        val entry = StepEntry(
            id = nextId++,
            stepNumber = actionStepCounter,
            kind = StepKind.USER_SUPPLEMENT,
            title = "你的补充要求",
            detail = clean,
            startedAtMs = nowMs,
            durationMs = null
        )
        items.add(entry)
        trimToMax()
        return entry
    }

    fun recordTakeoverNeeded(reason: String, nowMs: Long): StepEntry {
        val cleanReason = reason.trim().ifBlank { "请手动完成当前验证或授权后交还 AI" }
        val lastIdx = items.indexOfLast { it.kind == StepKind.RUNNING }
        if (lastIdx >= 0) {
            val prev = items[lastIdx]
            val elapsed = (nowMs - prev.startedAtMs).coerceAtLeast(100L)
            items[lastIdx] = prev.copy(kind = StepKind.COMPLETED, durationMs = elapsed)
        }
        val existingTakeoverIdx = items.indexOfLast { it.kind == StepKind.TAKEOVER_NEEDED }
        if (existingTakeoverIdx >= 0) {
            val updated = items[existingTakeoverIdx].copy(detail = cleanReason)
            items[existingTakeoverIdx] = updated
            return updated
        }
        val entry = StepEntry(
            id = nextId++,
            stepNumber = actionStepCounter.coerceAtLeast(1),
            kind = StepKind.TAKEOVER_NEEDED,
            title = "等待你接管操作",
            detail = cleanReason,
            startedAtMs = nowMs,
            durationMs = null
        )
        items.add(entry)
        trimToMax()
        return entry
    }

    fun resolveTakeoverCompleted(nowMs: Long) {
        val idx = items.indexOfLast { it.kind == StepKind.TAKEOVER_NEEDED }
        if (idx >= 0) {
            val prev = items[idx]
            val elapsed = (nowMs - prev.startedAtMs).coerceAtLeast(100L)
            items[idx] = prev.copy(
                kind = StepKind.COMPLETED,
                title = "已完成人工接管并交还 AI",
                durationMs = elapsed
            )
        }
    }

    fun finishSession(isError: Boolean, summary: String?, nowMs: Long) {
        val lastIdx = items.indexOfLast { it.kind == StepKind.RUNNING }
        if (lastIdx >= 0) {
            val prev = items[lastIdx]
            val elapsed = (nowMs - prev.startedAtMs).coerceAtLeast(100L)
            items[lastIdx] = prev.copy(
                kind = if (isError) StepKind.ERROR else StepKind.COMPLETED,
                detail = summary?.trim()?.takeIf { it.isNotBlank() } ?: prev.detail,
                durationMs = elapsed
            )
        }
    }

    /**
     * Populates a realistic multi-step DSHGo execution timeline for interactive preview / QA
     * verification without hardcoding fake views inside the Android overlay renderer.
     */
    fun seedShowcase(nowMs: Long) {
        clear()
        val t0 = nowMs - 4_600L
        items.add(
            StepEntry(
                id = nextId++,
                stepNumber = 1,
                kind = StepKind.COMPLETED,
                title = "打开京东 · 进入商品详情",
                detail = "已切换至目标应用并完成首屏语义识别",
                startedAtMs = t0,
                durationMs = 820L
            )
        )
        items.add(
            StepEntry(
                id = nextId++,
                stepNumber = 2,
                kind = StepKind.COMPLETED,
                title = "搜索「无线降噪耳机」并筛选自营",
                detail = "已点击综合销量首位商品卡片",
                startedAtMs = t0 + 820L,
                durationMs = 1_340L
            )
        )
        items.add(
            StepEntry(
                id = nextId++,
                stepNumber = 2,
                kind = StepKind.USER_SUPPLEMENT,
                title = "你的补充要求",
                detail = "帮我改选顺丰包邮，先别下单",
                startedAtMs = t0 + 2_200L,
                durationMs = null
            )
        )
        items.add(
            StepEntry(
                id = nextId++,
                stepNumber = 3,
                kind = StepKind.RUNNING,
                title = "正在点击「加入购物车」",
                detail = "已按补充要求切换顺丰配送 · 已定位底部操作栏坐标",
                startedAtMs = nowMs - 600L,
                durationMs = null
            )
        )
        actionStepCounter = 3
    }

    fun seedTakeoverShowcase(reason: String, nowMs: Long) {
        clear()
        val t0 = nowMs - 5_200L
        items.add(
            StepEntry(
                id = nextId++,
                stepNumber = 1,
                kind = StepKind.COMPLETED,
                title = "打开京东 · 进入结算页",
                detail = "已核对商品规格与顺丰包邮配送",
                startedAtMs = t0,
                durationMs = 910L
            )
        )
        items.add(
            StepEntry(
                id = nextId++,
                stepNumber = 2,
                kind = StepKind.COMPLETED,
                title = "触发账号安全验证弹窗",
                detail = "检测到滑块/图形验证码，自动触控已挂起",
                startedAtMs = t0 + 910L,
                durationMs = 1_180L
            )
        )
        items.add(
            StepEntry(
                id = nextId++,
                stepNumber = 3,
                kind = StepKind.TAKEOVER_NEEDED,
                title = "等待你接管操作",
                detail = reason.trim().ifBlank { "遇到图形/滑块验证码，请手动完成后交还 AI" },
                startedAtMs = nowMs - 800L,
                durationMs = null
            )
        )
        actionStepCounter = 3
    }

    private fun trimToMax() {
        while (items.size > maxEntries) {
            items.removeAt(0)
        }
    }

    companion object {
        fun formatDuration(durationMs: Long?): String {
            if (durationMs == null) return "进行中"
            val clamped = durationMs.coerceAtLeast(100L)
            return if (clamped < 10_000L) {
                val tenths = ((clamped + 50L) / 100L)
                "${tenths / 10}.${tenths % 10}s"
            } else {
                "${(clamped + 500L) / 1000L}s"
            }
        }
    }
}

/**
 * Pure, JVM-testable state machine governing Phone Control pause, AI-requested user takeover
 * (CAPTCHA / login / payment / manual verification), and seamless hand-back to AI.
 */
internal class PhoneControlTakeoverState {
    enum class Phase {
        OPERATING,
        PAUSED,
        TAKEOVER_NEEDED
    }

    data class Snapshot(
        val phase: Phase,
        val reason: String?,
        val initiatedByAi: Boolean
    ) {
        val isUserInControl: Boolean
            get() = phase == Phase.PAUSED || phase == Phase.TAKEOVER_NEEDED

        val isAiTakeoverNeeded: Boolean
            get() = phase == Phase.TAKEOVER_NEEDED
    }

    @Volatile
    private var current = Snapshot(Phase.OPERATING, null, false)

    fun snapshot(): Snapshot = current

    fun pauseByUser(reason: String? = null): Snapshot {
        val clean = reason?.trim()?.takeIf { it.isNotBlank() } ?: "已暂停自动触控与截屏，请直接操作手机"
        current = Snapshot(Phase.PAUSED, clean, initiatedByAi = false)
        return current
    }

    fun requestAiTakeover(reason: String?): Snapshot {
        val clean = reason?.trim()?.takeIf { it.isNotBlank() } ?: "遇到需要你亲自操作的验证步骤，完成后请交还 AI"
        current = Snapshot(Phase.TAKEOVER_NEEDED, clean, initiatedByAi = true)
        return current
    }

    fun handBackToAi(): Snapshot {
        current = Snapshot(Phase.OPERATING, null, initiatedByAi = false)
        return current
    }

    fun reset(): Snapshot = handBackToAi()
}
