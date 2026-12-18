package dev.grassbag.grassbag

import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

class FloatingCapsuleAndEdgeGlowTest {

    @Before
    fun setUp() {
        SafetyGate.resetEmergencyStop()
        SafetyGate.endAllTurns()
        SafetyGate.setPaused(false)
        SafetyGate.setSupplementInputActive(false)
    }

    @After
    fun tearDown() {
        SafetyGate.setSupplementInputActive(false)
        SafetyGate.setPaused(false)
        SafetyGate.resetEmergencyStop()
        SafetyGate.endAllTurns()
    }

    @Test
    fun `OverlayFocusPolicy keeps FLAG_NOT_FOCUSABLE in compact mode and clears it only while input is open`() {
        val compact = OverlayFocusPolicy.compactFlags(injectingGesture = false)
        assertTrue((compact and OverlayFocusPolicy.FLAG_NOT_FOCUSABLE) != 0)
        assertTrue((compact and OverlayFocusPolicy.FLAG_NOT_TOUCH_MODAL) != 0)
        assertEquals(0, compact and OverlayFocusPolicy.FLAG_DIM_BEHIND)
        assertEquals(0, compact and OverlayFocusPolicy.FLAG_BLUR_BEHIND)
        assertEquals(0, compact and OverlayFocusPolicy.FLAG_NOT_TOUCHABLE)

        val compactInjecting = OverlayFocusPolicy.compactFlags(injectingGesture = true)
        assertTrue((compactInjecting and OverlayFocusPolicy.FLAG_NOT_FOCUSABLE) != 0)
        assertTrue((compactInjecting and OverlayFocusPolicy.FLAG_NOT_TOUCHABLE) != 0)

        val inputFlags = OverlayFocusPolicy.enterInputFlags(compact)
        assertEquals(0, inputFlags and OverlayFocusPolicy.FLAG_NOT_FOCUSABLE)
        assertEquals(0, inputFlags and OverlayFocusPolicy.FLAG_LAYOUT_IN_SCREEN)
        assertEquals(0, inputFlags and OverlayFocusPolicy.FLAG_LAYOUT_NO_LIMITS)
        assertTrue((inputFlags and OverlayFocusPolicy.FLAG_NOT_TOUCH_MODAL) != 0)
        assertTrue((inputFlags and OverlayFocusPolicy.FLAG_WATCH_OUTSIDE_TOUCH) != 0)
        assertEquals(0, inputFlags and OverlayFocusPolicy.FLAG_DIM_BEHIND)
        assertEquals(0, inputFlags and OverlayFocusPolicy.FLAG_BLUR_BEHIND)

        val restored = OverlayFocusPolicy.exitInputFlags(inputFlags, injectingGesture = false)
        assertTrue((restored and OverlayFocusPolicy.FLAG_NOT_FOCUSABLE) != 0)
        assertEquals(0, restored and OverlayFocusPolicy.FLAG_WATCH_OUTSIDE_TOUCH)
    }

    @Test
    fun `FloatingCapsuleInputController restores FLAG_NOT_FOCUSABLE across every dismiss path`() {
        val reasons = listOf(
            FloatingCapsuleInputController.DismissReason.CLOSE_BUTTON,
            FloatingCapsuleInputController.DismissReason.OUTSIDE_TOUCH,
            FloatingCapsuleInputController.DismissReason.BACK_KEY,
            FloatingCapsuleInputController.DismissReason.HIDE_OR_DESTROY
        )

        val ctrl = FloatingCapsuleInputController(throttleMs = 300L, postDismissDispatchDelayMs = 200L)
        assertFalse(ctrl.isInputOpen)
        assertTrue((ctrl.currentWindowFlags and OverlayFocusPolicy.FLAG_NOT_FOCUSABLE) != 0)

        for (reason in reasons) {
            val openPlan = ctrl.openInput(
                currentForm = PhoneOverlayGeometry.HudForm.CAPSULE,
                currentAnchor = PhoneOverlayGeometry.HorizontalAnchor.RIGHT,
                currentYFraction = 0.12f
            )
            assertTrue(ctrl.isInputOpen)
            assertEquals(0, openPlan.windowFlags and OverlayFocusPolicy.FLAG_NOT_FOCUSABLE)
            assertTrue(openPlan.showSoftKeyboard)
            assertTrue(openPlan.suspendPhoneAutomation)
            assertTrue(openPlan.notifyInputStateActive)
            assertEquals(OverlayFocusPolicy.inputSoftInputMode(), openPlan.softInputMode)

            val closePlan = ctrl.dismissInput(reason)
            assertTrue("Expected non-null closePlan for $reason", closePlan != null)
            assertFalse(ctrl.isInputOpen)
            assertTrue(closePlan!!.hideKeyboardFirst)
            assertTrue((closePlan.restoreWindowFlags and OverlayFocusPolicy.FLAG_NOT_FOCUSABLE) != 0)
            assertEquals(PhoneOverlayGeometry.HudForm.CAPSULE, closePlan.restoreForm)
            assertEquals(PhoneOverlayGeometry.HorizontalAnchor.RIGHT, closePlan.restoreAnchor)
            assertEquals(0.12f, closePlan.restoreYFraction, 0.0001f)
            assertTrue(closePlan.resumePhoneAutomation)
            assertTrue(closePlan.notifyInputStateInactive)
            assertNull(closePlan.dispatchText)
            assertTrue((ctrl.currentWindowFlags and OverlayFocusPolicy.FLAG_NOT_FOCUSABLE) != 0)
        }
    }

    @Test
    fun `SupplementInputSanitizer and controller sanitize, clamp, and throttle submissions`() {
        assertNull(SupplementInputSanitizer.sanitize(null).text)
        assertNull(SupplementInputSanitizer.sanitize("   \t\n  ").text)
        assertNull(SupplementInputSanitizer.sanitize("\u0000\u0007\u001F").text)

        val cleaned = SupplementInputSanitizer.sanitize("  先点  第二个\n不要下单\u0007  ")
        assertEquals("先点 第二个 不要下单", cleaned.text)
        assertFalse(cleaned.truncated)

        val longText = "补充".repeat(320) // 640 chars > 500
        val clamped = SupplementInputSanitizer.sanitize(longText)
        assertTrue(clamped.truncated)
        assertEquals(SupplementInputSanitizer.MAX_LENGTH, clamped.text!!.length)

        val ctrl = FloatingCapsuleInputController(throttleMs = 300L, postDismissDispatchDelayMs = 200L)
        ctrl.openInput(
            PhoneOverlayGeometry.HudForm.CAPSULE,
            PhoneOverlayGeometry.HorizontalAnchor.CENTER,
            0.0f
        )

        // Blank text rejected while keeping input open
        val blankRes = ctrl.submitInstruction("   ", nowMs = 1_000L)
        assertTrue(blankRes is FloatingCapsuleInputController.SubmitOutcome.Rejected)
        assertTrue(ctrl.isInputOpen)

        // Valid text accepted with zero-residue close order + delayed dispatch
        val okRes = ctrl.submitInstruction("改选顺丰包邮的那个", nowMs = 1_100L)
        assertTrue(okRes is FloatingCapsuleInputController.SubmitOutcome.Accepted)
        val accepted = okRes as FloatingCapsuleInputController.SubmitOutcome.Accepted
        assertEquals("改选顺丰包邮的那个", accepted.text)
        assertFalse(ctrl.isInputOpen)
        assertTrue(accepted.closePlan.hideKeyboardFirst)
        assertTrue((accepted.closePlan.restoreWindowFlags and OverlayFocusPolicy.FLAG_NOT_FOCUSABLE) != 0)
        assertTrue(accepted.closePlan.resumePhoneAutomation)
        assertTrue(accepted.closePlan.notifyInputStateInactive)
        assertEquals("改选顺丰包邮的那个", accepted.closePlan.dispatchText)
        assertEquals(200L, accepted.closePlan.dispatchDelayMs)

        // Rapid double submit within 300ms throttled
        ctrl.openInput(
            PhoneOverlayGeometry.HudForm.CAPSULE,
            PhoneOverlayGeometry.HorizontalAnchor.CENTER,
            0.0f
        )
        val dupRes = ctrl.submitInstruction("改选顺丰包邮的那个", nowMs = 1_250L)
        assertTrue(dupRes is FloatingCapsuleInputController.SubmitOutcome.Rejected)
        assertEquals("throttled", (dupRes as FloatingCapsuleInputController.SubmitOutcome.Rejected).reason)

        // After >= 300ms passes, next submission succeeds
        val nextRes = ctrl.submitInstruction("顺便截个图给我", nowMs = 1_500L)
        assertTrue(nextRes is FloatingCapsuleInputController.SubmitOutcome.Accepted)
        assertEquals("顺便截个图给我", (nextRes as FloatingCapsuleInputController.SubmitOutcome.Accepted).text)
    }

    @Test
    fun `CapsuleGestureAvoidancePolicy transiently dodges floating capsule while strictly blocking hard obstacles`() {
        val hudBox = CapsuleGestureAvoidancePolicy.Box(left = 200, top = 110, right = 880, bottom = 224)
        val confirmBox = CapsuleGestureAvoidancePolicy.Box(left = 80, top = 1600, right = 1000, bottom = 2100)
        val vMonitorBox = CapsuleGestureAvoidancePolicy.Box(left = 700, top = 600, right = 1060, bottom = 1200)

        // Tap clear of all overlays -> CLEAR
        assertEquals(
            CapsuleGestureAvoidancePolicy.Action.CLEAR,
            CapsuleGestureAvoidancePolicy.evaluateMainGesture(
                x = 540f, y = 900f,
                hudVisible = true, hudInputOpen = false, hudBox = hudBox,
                confirmActive = false, confirmBox = null,
                handoffActive = false, handoffBox = null,
                virtualMonitorBox = null, padPx = 12
            )
        )

        // Tap inside floating capsule -> DODGE_HUD_TRANSIENTLY (never blocks AI!)
        assertEquals(
            CapsuleGestureAvoidancePolicy.Action.DODGE_HUD_TRANSIENTLY,
            CapsuleGestureAvoidancePolicy.evaluateMainGesture(
                x = 540f, y = 160f,
                hudVisible = true, hudInputOpen = false, hudBox = hudBox,
                confirmActive = false, confirmBox = null,
                handoffActive = false, handoffBox = null,
                virtualMonitorBox = null, padPx = 12
            )
        )

        // Swipe crossing the floating capsule -> DODGE_HUD_TRANSIENTLY
        assertEquals(
            CapsuleGestureAvoidancePolicy.Action.DODGE_HUD_TRANSIENTLY,
            CapsuleGestureAvoidancePolicy.evaluateMainSwipe(
                x1 = 540f, y1 = 60f, x2 = 540f, y2 = 420f,
                hudVisible = true, hudInputOpen = false, hudBox = hudBox,
                confirmActive = false, confirmBox = null,
                handoffActive = false, handoffBox = null,
                virtualMonitorBox = null, padPx = 12
            )
        )

        // Keyboard supplement input open -> ALWAYS BLOCK_HARD_OBSTACLE anywhere on screen
        assertEquals(
            CapsuleGestureAvoidancePolicy.Action.BLOCK_HARD_OBSTACLE,
            CapsuleGestureAvoidancePolicy.evaluateMainGesture(
                x = 540f, y = 900f,
                hudVisible = true, hudInputOpen = true, hudBox = hudBox,
                confirmActive = false, confirmBox = null,
                handoffActive = false, handoffBox = null,
                virtualMonitorBox = null, padPx = 12
            )
        )

        // Confirm card overlap -> BLOCK_HARD_OBSTACLE
        assertEquals(
            CapsuleGestureAvoidancePolicy.Action.BLOCK_HARD_OBSTACLE,
            CapsuleGestureAvoidancePolicy.evaluateMainGesture(
                x = 540f, y = 1800f,
                hudVisible = true, hudInputOpen = false, hudBox = hudBox,
                confirmActive = true, confirmBox = confirmBox,
                handoffActive = false, handoffBox = null,
                virtualMonitorBox = null, padPx = 12
            )
        )

        // Virtual monitor overlap -> BLOCK_HARD_OBSTACLE
        assertEquals(
            CapsuleGestureAvoidancePolicy.Action.BLOCK_HARD_OBSTACLE,
            CapsuleGestureAvoidancePolicy.evaluateMainGesture(
                x = 850f, y = 900f,
                hudVisible = true, hudInputOpen = false, hudBox = hudBox,
                confirmActive = false, confirmBox = null,
                handoffActive = false, handoffBox = null,
                virtualMonitorBox = vMonitorBox, padPx = 12
            )
        )
    }

    @Test
    fun `Top-safe-zone capsule geometry stays near status bar safe edge and SafetyGate isolates supplement suspension`() {
        val box = PhoneOverlayGeometry.resolveTopAnchoredBox(
            screenWidth = 1080,
            screenHeight = 2400,
            safeTop = 96,
            safeBottom = 72,
            boxWidth = 660,
            boxHeight = 114,
            marginPx = 18,
            anchor = PhoneOverlayGeometry.HorizontalAnchor.CENTER,
            preferredYFraction = PhoneOverlayGeometry.DEFAULT_TOP_ZONE_Y_FRACTION
        )
        assertEquals(210, box.x)
        assertEquals(114, box.topY) // safeTop(96) + margin(18), well above app content & bottom nav
        assertEquals(228, box.bottomY)

        // Supplement input suspends automation independently of manual pause
        assertFalse(SafetyGate.isAutomationSuspended())
        SafetyGate.setSupplementInputActive(true)
        assertTrue(SafetyGate.isSupplementInputActive())
        assertTrue(SafetyGate.isAutomationSuspended())
        assertFalse(SafetyGate.isPaused())

        // Closing supplement input resumes automation cleanly
        SafetyGate.setSupplementInputActive(false)
        assertFalse(SafetyGate.isSupplementInputActive())
        assertFalse(SafetyGate.isAutomationSuspended())

        // If user manually paused before opening keyboard, closing keyboard preserves manual pause!
        SafetyGate.setPaused(true)
        SafetyGate.setSupplementInputActive(true)
        SafetyGate.setSupplementInputActive(false)
        assertTrue(SafetyGate.isPaused())
        assertTrue(SafetyGate.isAutomationSuspended())
    }

    @Test
    fun `EdgeGlowStateEngine clamps physical corners, separates mode palettes, and degrades under reduceMotion`() {
        // Fallback when physical corners unavailable
        val fallback = EdgeGlowStateEngine.resolveCornerRadii(
            widthPx = 1080f,
            heightPx = 2400f,
            fallbackRadiusPx = 108f
        )
        assertEquals(108f, fallback.topLeft, 0.01f)
        assertEquals(108f, fallback.bottomRight, 0.01f)

        // Physical corners clamped to min(w,h) * 0.25 = 270f
        val clamped = EdgeGlowStateEngine.resolveCornerRadii(
            widthPx = 1080f,
            heightPx = 2400f,
            fallbackRadiusPx = 108f,
            topLeftPx = 126f,
            topRightPx = 126f,
            bottomRightPx = 500f,
            bottomLeftPx = 120f
        )
        assertEquals(126f, clamped.topLeft, 0.01f)
        assertEquals(270f, clamped.bottomRight, 0.01f)
        assertEquals(120f, clamped.bottomLeft, 0.01f)

        val runningPal = EdgeGlowStateEngine.paletteFor(EdgeGlowStateEngine.GlowMode.RUNNING)
        val listeningPal = EdgeGlowStateEngine.paletteFor(EdgeGlowStateEngine.GlowMode.LISTENING_INPUT)
        val completedPal = EdgeGlowStateEngine.paletteFor(EdgeGlowStateEngine.GlowMode.COMPLETED)
        val errorPal = EdgeGlowStateEngine.paletteFor(EdgeGlowStateEngine.GlowMode.ERROR_STOPPED)
        assertNotEquals(runningPal.sweepColors[0], listeningPal.sweepColors[0])
        assertNotEquals(runningPal.sweepColors[0], completedPal.sweepColors[0])
        assertNotEquals(runningPal.sweepColors[0], errorPal.sweepColors[0])

        val ctrl = EdgeGlowStateEngine.Controller()
        ctrl.setMode(EdgeGlowStateEngine.GlowMode.RUNNING, nowMs = 1_000L)
        val frame = ctrl.evaluate(nowMs = 2_400L, reduceMotion = false)
        assertTrue(frame.visible)
        assertTrue(frame.shouldContinueAnimating)
        // v3 Apple Intelligence Siri marquee proportions: 5-color spectrum, lively wave amplitude,
        // luminous bezel filament + soft inward plume leaving center 90%+ completely clear.
        assertEquals(5, frame.siriColors5.size)
        assertTrue(frame.waveAmplitude > 0.25f)
        assertTrue(frame.outerRimDp in 3.5f..5.2f)
        assertTrue(frame.innerFeatherDp in 16f..26f)
        assertTrue(frame.innerAlpha in 0.25f..0.55f)
        assertTrue(frame.glintAlpha > 0.5f)

        // Reduced motion -> static ambient glow (waveAmplitude zeroed, no animation churn)
        val staticFrame = ctrl.evaluate(nowMs = 2_400L, reduceMotion = true)
        assertTrue(staticFrame.visible)
        assertFalse(staticFrame.shouldContinueAnimating)
        assertEquals(0f, staticFrame.waveAmplitude, 0.001f)
        assertEquals(24f, staticFrame.rotationDegrees, 0.01f)

        // Supplement-sent emerald shimmer pulse transitions cleanly back to RUNNING
        ctrl.setMode(EdgeGlowStateEngine.GlowMode.SUPPLEMENT_SENT_PULSE, nowMs = 2_500L)
        val pulseFrame = ctrl.evaluate(nowMs = 2_800L, reduceMotion = false)
        assertTrue(pulseFrame.visible)
        assertEquals(EdgeGlowStateEngine.GlowMode.SUPPLEMENT_SENT_PULSE, pulseFrame.mode)
        val afterPulse = ctrl.evaluate(
            nowMs = 2_500L + EdgeGlowStateEngine.SUPPLEMENT_PULSE_DURATION_MS + 20L,
            reduceMotion = false
        )
        assertTrue(afterPulse.visible)
        assertEquals(EdgeGlowStateEngine.GlowMode.RUNNING, afterPulse.mode)

        // Completed transient glow blooms then fades cleanly back to IDLE
        ctrl.setMode(EdgeGlowStateEngine.GlowMode.COMPLETED, nowMs = 3_000L)
        val midDone = ctrl.evaluate(nowMs = 3_300L, reduceMotion = false)
        assertTrue(midDone.visible)
        val afterDone = ctrl.evaluate(
            nowMs = 3_000L + EdgeGlowStateEngine.COMPLETED_DURATION_MS + 10L,
            reduceMotion = false
        )
        assertFalse(afterDone.visible)
        assertEquals(EdgeGlowStateEngine.GlowMode.IDLE, ctrl.currentMode)

        // Error transient glow pulses then settles to IDLE
        ctrl.setMode(EdgeGlowStateEngine.GlowMode.ERROR_STOPPED, nowMs = 5_000L)
        assertTrue(ctrl.evaluate(nowMs = 5_200L, reduceMotion = false).visible)
        val afterErr = ctrl.evaluate(
            nowMs = 5_000L + EdgeGlowStateEngine.ERROR_DURATION_MS + 10L,
            reduceMotion = false
        )
        assertFalse(afterErr.visible)
        assertEquals(EdgeGlowStateEngine.GlowMode.IDLE, ctrl.currentMode)
    }

    @Test
    fun `OverlayFocusPolicy expandedCardFlags keeps FLAG_NOT_FOCUSABLE and watches outside touches`() {
        val cardFlags = OverlayFocusPolicy.expandedCardFlags(injectingGesture = false)
        assertTrue((cardFlags and OverlayFocusPolicy.FLAG_NOT_FOCUSABLE) != 0)
        assertTrue((cardFlags and OverlayFocusPolicy.FLAG_NOT_TOUCH_MODAL) != 0)
        assertTrue((cardFlags and OverlayFocusPolicy.FLAG_WATCH_OUTSIDE_TOUCH) != 0)
        assertEquals(0, cardFlags and OverlayFocusPolicy.FLAG_DIM_BEHIND)
        assertEquals(0, cardFlags and OverlayFocusPolicy.FLAG_BLUR_BEHIND)
        assertEquals(0, cardFlags and OverlayFocusPolicy.FLAG_NOT_TOUCHABLE)

        val cardInjecting = OverlayFocusPolicy.expandedCardFlags(injectingGesture = true)
        assertTrue((cardInjecting and OverlayFocusPolicy.FLAG_NOT_TOUCHABLE) != 0)
    }

    @Test
    fun `PhoneControlStepTimeline tracks real step durations, user supplements, and session completion`() {
        val timeline = PhoneControlStepTimeline()
        assertTrue(timeline.entries().isEmpty())

        val s1 = timeline.recordAction("打开京东", "当前页面 · 首页", nowMs = 1_000L)
        assertEquals(1, s1.stepNumber)
        assertEquals(PhoneControlStepTimeline.StepKind.RUNNING, s1.kind)
        assertEquals("进行中", PhoneControlStepTimeline.formatDuration(s1.durationMs))

        val s2 = timeline.recordAction("搜索「无线降噪耳机」", "当前页面 · 京东", nowMs = 1_850L)
        assertEquals(2, s2.stepNumber)
        val afterS2 = timeline.entries()
        assertEquals(2, afterS2.size)
        assertEquals(PhoneControlStepTimeline.StepKind.COMPLETED, afterS2[0].kind)
        assertEquals(850L, afterS2[0].durationMs)
        assertEquals("0.9s", PhoneControlStepTimeline.formatDuration(afterS2[0].durationMs))

        val sup = timeline.recordUserSupplement("  帮我改选顺丰包邮，先别下单  ", nowMs = 2_100L)
        assertTrue(sup != null)
        assertEquals(PhoneControlStepTimeline.StepKind.USER_SUPPLEMENT, sup!!.kind)
        assertEquals("帮我改选顺丰包邮，先别下单", sup.detail)

        timeline.finishSession(isError = false, summary = "已加入购物车", nowMs = 3_250L)
        val finalList = timeline.entries()
        assertEquals(3, finalList.size)
        assertEquals(PhoneControlStepTimeline.StepKind.COMPLETED, finalList[1].kind)
        assertEquals("已加入购物车", finalList[1].detail)

        // Showcase seeding produces rich multi-step DSHGo timeline
        timeline.seedShowcase(nowMs = 10_000L)
        assertEquals(4, timeline.entries().size)
        assertEquals(3, timeline.activeStepNumber())
        assertTrue(timeline.entries().any { it.kind == PhoneControlStepTimeline.StepKind.USER_SUPPLEMENT })
        assertTrue(timeline.entries().any { it.kind == PhoneControlStepTimeline.StepKind.RUNNING })

        // Takeover timeline tracking & resolution
        timeline.seedTakeoverShowcase("遇到图形/滑块验证码，请手动完成后交还 AI", nowMs = 15_000L)
        assertEquals(3, timeline.entries().size)
        assertEquals(PhoneControlStepTimeline.StepKind.TAKEOVER_NEEDED, timeline.entries().last().kind)
        timeline.resolveTakeoverCompleted(nowMs = 18_200L)
        assertEquals(PhoneControlStepTimeline.StepKind.COMPLETED, timeline.entries().last().kind)
        assertTrue(timeline.entries().last().title.contains("交还 AI"))
    }

    @Test
    fun `PhoneControlTakeoverState transitions cleanly across OPERATING, PAUSED, TAKEOVER_NEEDED and hand-back`() {
        val state = PhoneControlTakeoverState()
        assertEquals(PhoneControlTakeoverState.Phase.OPERATING, state.snapshot().phase)
        assertFalse(state.snapshot().isUserInControl)
        assertFalse(state.snapshot().isAiTakeoverNeeded)

        // User taps Pause / Takeover
        val pausedSnap = state.pauseByUser()
        assertEquals(PhoneControlTakeoverState.Phase.PAUSED, pausedSnap.phase)
        assertTrue(pausedSnap.isUserInControl)
        assertFalse(pausedSnap.isAiTakeoverNeeded)
        assertFalse(pausedSnap.initiatedByAi)
        assertTrue(!pausedSnap.reason.isNullOrBlank())

        // User hands back to AI
        val resumed = state.handBackToAi()
        assertEquals(PhoneControlTakeoverState.Phase.OPERATING, resumed.phase)
        assertFalse(resumed.isUserInControl)
        assertNull(resumed.reason)

        // AI requests user takeover for CAPTCHA
        val aiReq = state.requestAiTakeover("遇到图形/滑块验证码，请手动完成后交还 AI")
        assertEquals(PhoneControlTakeoverState.Phase.TAKEOVER_NEEDED, aiReq.phase)
        assertTrue(aiReq.isUserInControl)
        assertTrue(aiReq.isAiTakeoverNeeded)
        assertTrue(aiReq.initiatedByAi)
        assertEquals("遇到图形/滑块验证码，请手动完成后交还 AI", aiReq.reason)

        // Calm amber PAUSED_TAKEOVER edge glow stays gentle and degrades under reduceMotion
        val glowCtrl = EdgeGlowStateEngine.Controller()
        glowCtrl.setMode(EdgeGlowStateEngine.GlowMode.PAUSED_TAKEOVER, nowMs = 1_000L)
        val takeoverFrame = glowCtrl.evaluate(nowMs = 2_000L, reduceMotion = false)
        assertTrue(takeoverFrame.visible)
        assertTrue(takeoverFrame.waveAmplitude in 0.10f..0.24f)
        assertTrue(takeoverFrame.innerAlpha <= 0.30f)
        val staticTakeover = glowCtrl.evaluate(nowMs = 2_000L, reduceMotion = true)
        assertEquals(0f, staticTakeover.waveAmplitude, 0.001f)
        assertFalse(staticTakeover.shouldContinueAnimating)

        // Hand back clears takeover state cleanly
        assertEquals(PhoneControlTakeoverState.Phase.OPERATING, state.handBackToAi().phase)
    }
}
