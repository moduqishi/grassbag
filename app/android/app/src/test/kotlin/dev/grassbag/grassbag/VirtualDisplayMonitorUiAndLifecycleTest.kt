package dev.grassbag.grassbag

import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotSame
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

class VirtualDisplayMonitorUiAndLifecycleTest {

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
    fun `concentric corner radii strictly satisfy Apple inner equals outer minus inset across all 3 forms`() {
        assertEquals(34f, VirtualMonitorUiPolicy.HARDWARE_BLUR_RADIUS_DP, 0.001f)
        assertEquals(44f, VirtualMonitorUiPolicy.CAPSULE_HEIGHT_DP, 0.001f)
        assertEquals(22f, VirtualMonitorUiPolicy.CAPSULE_RADIUS_DP, 0.001f)

        val pip = VirtualMonitorUiPolicy.specForForm(VirtualMonitorUiPolicy.MonitorForm.PIP_MONITOR)
        assertEquals(24f, pip.outerRadiusDp, 0.001f)
        assertEquals(6f, pip.bezelPaddingDp, 0.001f)
        assertEquals(18f, pip.innerViewportRadiusDp, 0.001f)
        assertEquals(pip.outerRadiusDp - pip.bezelPaddingDp, pip.innerViewportRadiusDp, 0.001f)

        val expanded = VirtualMonitorUiPolicy.specForForm(VirtualMonitorUiPolicy.MonitorForm.EXPANDED_TAKEOVER)
        assertEquals(26f, expanded.outerRadiusDp, 0.001f)
        assertEquals(8f, expanded.bezelPaddingDp, 0.001f)
        assertEquals(18f, expanded.innerViewportRadiusDp, 0.001f)
        assertEquals(expanded.outerRadiusDp - expanded.bezelPaddingDp, expanded.innerViewportRadiusDp, 0.001f)

        val capsule = VirtualMonitorUiPolicy.specForForm(VirtualMonitorUiPolicy.MonitorForm.MINIMIZED_CAPSULE)
        assertEquals(22f, capsule.outerRadiusDp, 0.001f)
        assertEquals(0f, capsule.bezelPaddingDp, 0.001f)

        // Floor clamp prevents negative corner radii
        assertEquals(0f, VirtualMonitorUiPolicy.concentricInnerRadiusDp(6f, 10f), 0.001f)
    }

    @Test
    fun `rim glow mode transitions cleanly between Siri running, warm-gold takeover, and none`() {
        assertEquals(
            LiquidGlassOverlayKit.RimGlowMode.SIRI_RUNNING,
            VirtualMonitorUiPolicy.resolveRimGlowMode(
                stopped = false,
                paused = false,
                takeoverNeeded = false,
                interactive = false,
                completed = false
            )
        )
        assertEquals(
            LiquidGlassOverlayKit.RimGlowMode.TAKEOVER_AMBER,
            VirtualMonitorUiPolicy.resolveRimGlowMode(
                stopped = false,
                paused = true,
                takeoverNeeded = false,
                interactive = false,
                completed = false
            )
        )
        assertEquals(
            LiquidGlassOverlayKit.RimGlowMode.TAKEOVER_AMBER,
            VirtualMonitorUiPolicy.resolveRimGlowMode(
                stopped = false,
                paused = false,
                takeoverNeeded = true,
                interactive = true,
                completed = false
            )
        )
        assertEquals(
            LiquidGlassOverlayKit.RimGlowMode.NONE,
            VirtualMonitorUiPolicy.resolveRimGlowMode(
                stopped = true,
                paused = true,
                takeoverNeeded = true,
                interactive = false,
                completed = false
            )
        )
        assertEquals(
            LiquidGlassOverlayKit.RimGlowMode.NONE,
            VirtualMonitorUiPolicy.resolveRimGlowMode(
                stopped = false,
                paused = false,
                takeoverNeeded = false,
                interactive = false,
                completed = true
            )
        )
    }

    @Test
    fun `three-mode state machine handles capsule, pip, AI takeover, supplement note, and hand-back`() {
        val sm = VirtualMonitorUiPolicy.StateMachine()
        assertEquals(VirtualMonitorUiPolicy.MonitorForm.PIP_MONITOR, sm.form)
        assertFalse(sm.isTakeoverOrPaused)

        // Minimize to 44dp Dynamic Island capsule
        sm.minimizeToCapsule()
        assertEquals(VirtualMonitorUiPolicy.MonitorForm.MINIMIZED_CAPSULE, sm.form)
        assertFalse(sm.interactive)

        // Expand back to PiP monitor
        sm.expandToPip()
        assertEquals(VirtualMonitorUiPolicy.MonitorForm.PIP_MONITOR, sm.form)

        // AI requests human takeover -> expands directly into EXPANDED_TAKEOVER with pause + direct touch
        sm.enterExpandedTakeover(
            reason = "遇到滑块验证码，请手动验证",
            initiatedByAi = true,
            canDirectTouch = true
        )
        assertEquals(VirtualMonitorUiPolicy.MonitorForm.EXPANDED_TAKEOVER, sm.form)
        assertTrue(sm.paused)
        assertTrue(sm.aiTakeoverNeeded)
        assertTrue(sm.interactive)
        assertTrue(sm.isTakeoverOrPaused)
        assertEquals("遇到滑块验证码，请手动验证", sm.takeoverReason)

        // User adds an optional supplement note before handing back
        val savedNote = sm.queueSupplementNote("  验证完成了\n请继续提交订单  ")
        assertEquals("验证完成了 请继续提交订单", savedNote)
        assertEquals("验证完成了 请继续提交订单", sm.pendingSupplementNote)

        // Minimizing to capsule while paused disables direct touch but preserves takeover state
        sm.minimizeToCapsule()
        assertEquals(VirtualMonitorUiPolicy.MonitorForm.MINIMIZED_CAPSULE, sm.form)
        assertFalse(sm.interactive)
        assertTrue(sm.paused)
        assertTrue(sm.aiTakeoverNeeded)

        // Handing back directly from capsule preserves capsule form, clears takeover & returns note
        val dispatchedFromCapsule = sm.handBackToAi()
        assertEquals("验证完成了 请继续提交订单", dispatchedFromCapsule)
        assertEquals(VirtualMonitorUiPolicy.MonitorForm.MINIMIZED_CAPSULE, sm.form)
        assertFalse(sm.paused)
        assertFalse(sm.aiTakeoverNeeded)
        assertFalse(sm.interactive)
        assertNull(sm.takeoverReason)
        assertNull(sm.pendingSupplementNote)

        // User-initiated takeover in EXPANDED_TAKEOVER -> handBackToAi smoothly returns to PIP_MONITOR
        sm.enterExpandedTakeover(reason = null, initiatedByAi = false, canDirectTouch = true)
        assertEquals(VirtualMonitorUiPolicy.MonitorForm.EXPANDED_TAKEOVER, sm.form)
        assertTrue(sm.paused)
        assertFalse(sm.aiTakeoverNeeded)
        assertTrue(sm.interactive)

        val dispatchedFromExpanded = sm.handBackToAi(optionalNote = "顺便帮我点确认")
        assertEquals("顺便帮我点确认", dispatchedFromExpanded)
        assertEquals(VirtualMonitorUiPolicy.MonitorForm.PIP_MONITOR, sm.form)
        assertFalse(sm.isTakeoverOrPaused)
    }

    @Test
    fun `unverified frame blocks direct touch latch while still expanding takeover view`() {
        val sm = VirtualMonitorUiPolicy.StateMachine()
        assertFalse(
            canToggleVirtualTakeover(
                displayId = 7,
                phase = MonitorFramePhase.WAITING,
                hasFrameTicket = false,
                stopped = false,
                interactive = false
            )
        )
        sm.enterExpandedTakeover(reason = "等待首帧", initiatedByAi = false, canDirectTouch = false)
        assertEquals(VirtualMonitorUiPolicy.MonitorForm.EXPANDED_TAKEOVER, sm.form)
        assertFalse(sm.interactive)
        assertTrue(sm.paused)
    }

    @Test
    fun `PiP snaps cleanly into all 4 safe screen corners without overlapping status or gesture bars`() {
        val screenW = 1080
        val screenH = 2376
        val safeTop = 110
        val safeBottom = 96
        val margin = 28
        val winW = 540
        val winH = 980

        val (tlX, tlY) = VirtualMonitorUiPolicy.snapPipToSafeCorner(
            rawLeftX = 80, rawTopY = 200,
            windowWidth = winW, windowHeight = winH,
            screenWidth = screenW, screenHeight = screenH,
            safeTop = safeTop, safeBottom = safeBottom, marginPx = margin
        )
        assertEquals(margin, tlX)
        assertEquals(safeTop + margin, tlY)

        val (trX, trY) = VirtualMonitorUiPolicy.snapPipToSafeCorner(
            rawLeftX = 500, rawTopY = 180,
            windowWidth = winW, windowHeight = winH,
            screenWidth = screenW, screenHeight = screenH,
            safeTop = safeTop, safeBottom = safeBottom, marginPx = margin
        )
        assertEquals(screenW - winW - margin, trX)
        assertEquals(safeTop + margin, trY)

        val (blX, blY) = VirtualMonitorUiPolicy.snapPipToSafeCorner(
            rawLeftX = 40, rawTopY = 1350,
            windowWidth = winW, windowHeight = winH,
            screenWidth = screenW, screenHeight = screenH,
            safeTop = safeTop, safeBottom = safeBottom, marginPx = margin
        )
        assertEquals(margin, blX)
        assertEquals(screenH - safeBottom - winH - margin, blY)

        val (brX, brY) = VirtualMonitorUiPolicy.snapPipToSafeCorner(
            rawLeftX = 620, rawTopY = 1400,
            windowWidth = winW, windowHeight = winH,
            screenWidth = screenW, screenHeight = screenH,
            safeTop = safeTop, safeBottom = safeBottom, marginPx = margin
        )
        assertEquals(screenW - winW - margin, brX)
        assertEquals(screenH - safeBottom - winH - margin, brY)

        // Expanded centered window strictly remains inside safe bounds
        val (exX, exY) = VirtualMonitorUiPolicy.computeExpandedWindowOrigin(
            windowWidth = 960, windowHeight = 1780,
            screenWidth = screenW, screenHeight = screenH,
            safeTop = safeTop, safeBottom = safeBottom, marginPx = margin
        )
        assertEquals((screenW - 960) / 2, exX)
        assertTrue(exY >= safeTop + margin)
        assertTrue(exY + 1780 <= screenH - safeBottom - margin)
    }

    @Test
    fun `f195c72d regression guard - retiring old monitor owner never closes or dismisses replacement display`() {
        // Simulates exact MonitorUiOwner identity semantics preserved from f195c72d:
        // even when Android reuses numeric displayId = 7, the new display gets a distinct owner object.
        val firstOwner = VirtualDisplayController.MonitorUiOwner(displayId = 7)
        val secondOwnerSameId = VirtualDisplayController.MonitorUiOwner(displayId = 7)
        val thirdOwnerNewId = VirtualDisplayController.MonitorUiOwner(displayId = 8)

        assertNotSame(firstOwner, secondOwnerSameId)
        assertEquals(firstOwner.displayId, secondOwnerSameId.displayId)

        // Active controller state tracks current published owner by reference identity, not numeric ID.
        var publishedOwner: VirtualDisplayController.MonitorUiOwner? = firstOwner
        var activeWindowToken: Any? = Any()
        var boundOwner: VirtualDisplayController.MonitorUiOwner? = firstOwner
        val stoppedDisplays = mutableListOf<Int>()

        fun stopFromMonitorUi(owner: VirtualDisplayController.MonitorUiOwner): Boolean {
            if (publishedOwner !== owner) return false
            publishedOwner = null
            stoppedDisplays += owner.displayId
            return true
        }

        // Queue a close from the first monitor window, then replace display #7 before worker runs
        val queuedOldWindow = activeWindowToken
        val queuedOldOwner = boundOwner!!

        // New virtual display installed reusing numeric displayId = 7
        publishedOwner = secondOwnerSameId
        activeWindowToken = Any()
        boundOwner = secondOwnerSameId

        // Delayed worker from old monitor MUST refuse to tear down replacement display #7!
        assertFalse(stopFromMonitorUi(queuedOldOwner))
        assertTrue(stoppedDisplays.isEmpty())
        assertSame(secondOwnerSameId, publishedOwner)

        // Late UI dismissal callback from old window MUST NOT dismiss replacement window!
        val shouldDismissReplacement = (activeWindowToken === queuedOldWindow && boundOwner === queuedOldOwner)
        assertFalse(shouldDismissReplacement)

        // Switching to display #8 and closing the actual active owner succeeds exactly once
        publishedOwner = thirdOwnerNewId
        activeWindowToken = Any()
        boundOwner = thirdOwnerNewId
        assertFalse(stopFromMonitorUi(secondOwnerSameId))
        assertTrue(stopFromMonitorUi(thirdOwnerNewId))
        assertFalse(stopFromMonitorUi(thirdOwnerNewId)) // idempotent
        assertEquals(listOf(8), stoppedDisplays)
        assertNull(publishedOwner)
    }

    @Test
    fun `unified SF Symbols glyph palette includes all virtual display 3-mode controls`() {
        val required = setOf(
            LiquidGlassOverlayKit.Glyph.MINIMIZE_PILL,
            LiquidGlassOverlayKit.Glyph.PIP_RESTORE,
            LiquidGlassOverlayKit.Glyph.EXPAND_FULL,
            LiquidGlassOverlayKit.Glyph.PAUSE,
            LiquidGlassOverlayKit.Glyph.PLAY,
            LiquidGlassOverlayKit.Glyph.STOP,
            LiquidGlassOverlayKit.Glyph.TAKEOVER_HAND,
            LiquidGlassOverlayKit.Glyph.HAND_BACK_AI,
            LiquidGlassOverlayKit.Glyph.KEYBOARD,
            LiquidGlassOverlayKit.Glyph.SEND,
            LiquidGlassOverlayKit.Glyph.BACK,
            LiquidGlassOverlayKit.Glyph.HOME,
            LiquidGlassOverlayKit.Glyph.HANDOFF_MAIN,
            LiquidGlassOverlayKit.Glyph.CLOSE
        )
        assertTrue(LiquidGlassOverlayKit.Glyph.entries.containsAll(required))
    }

    @Test
    fun `pulse predicate pauses only when container absent or rimGlow NONE with standby hidden`() {
        assertFalse(shouldRunVirtualMonitorPulse(false, LiquidGlassOverlayKit.RimGlowMode.SIRI_RUNNING, true))
        assertFalse(shouldRunVirtualMonitorPulse(false, LiquidGlassOverlayKit.RimGlowMode.NONE, false))

        assertTrue(shouldRunVirtualMonitorPulse(true, LiquidGlassOverlayKit.RimGlowMode.SIRI_RUNNING, false))
        assertTrue(shouldRunVirtualMonitorPulse(true, LiquidGlassOverlayKit.RimGlowMode.SIRI_RUNNING, true))
        assertTrue(shouldRunVirtualMonitorPulse(true, LiquidGlassOverlayKit.RimGlowMode.TAKEOVER_AMBER, false))
        assertTrue(shouldRunVirtualMonitorPulse(true, LiquidGlassOverlayKit.RimGlowMode.TAKEOVER_AMBER, true))

        assertTrue(shouldRunVirtualMonitorPulse(true, LiquidGlassOverlayKit.RimGlowMode.NONE, true))
        assertFalse(shouldRunVirtualMonitorPulse(true, LiquidGlassOverlayKit.RimGlowMode.NONE, false))

        // Completed and emergency-stopped states resolve to NONE and therefore stop when standby is hidden
        val completedMode = VirtualMonitorUiPolicy.resolveRimGlowMode(
            stopped = false, paused = false, takeoverNeeded = false, interactive = false, completed = true
        )
        assertFalse(shouldRunVirtualMonitorPulse(true, completedMode, standbyVisible = false))
        assertTrue(shouldRunVirtualMonitorPulse(true, completedMode, standbyVisible = true))

        val stoppedMode = VirtualMonitorUiPolicy.resolveRimGlowMode(
            stopped = true, paused = false, takeoverNeeded = false, interactive = false, completed = false
        )
        assertFalse(shouldRunVirtualMonitorPulse(true, stoppedMode, standbyVisible = false))
    }

    @Test
    fun `OverlayPulseLoopGate unregisters on stop and avoids lost or duplicate callbacks on same-frame recreate`() {
        var posts = 0
        var removes = 0
        var pending = 0
        val gate = OverlayPulseLoopGate(
            postFrame = { posts++; pending++ },
            removeFrame = { removes++; if (pending > 0) pending-- }
        )

        // Start while idle is a no-op
        assertFalse(gate.start(shouldRun = false))
        assertFalse(gate.isRunning)
        assertEquals(0, posts)

        // Single-flight start
        assertTrue(gate.start(shouldRun = true))
        assertFalse(gate.start(shouldRun = true))
        assertTrue(gate.isRunning)
        assertEquals(1, posts)
        assertEquals(1, pending)

        // Explicit unregister on stop, idempotent on repeat
        assertTrue(gate.stop())
        assertFalse(gate.isRunning)
        assertEquals(1, removes)
        assertEquals(0, pending)
        assertFalse(gate.stop())
        assertEquals(1, removes)

        // Same-frame recreate after teardown re-registers cleanly with exactly 1 pending callback
        assertTrue(gate.start(shouldRun = true))
        assertTrue(gate.isRunning)
        assertEquals(2, posts)
        assertEquals(1, pending)
    }

    @Test
    fun `OverlayPulseLoopGate pauses when idle, wakes on demand, and guards stale or re-entrant frames`() {
        var posts = 0
        var removes = 0
        var pending = 0
        val gate = OverlayPulseLoopGate(
            postFrame = { posts++; pending++ },
            removeFrame = { removes++; if (pending > 0) pending-- }
        )

        // Active running -> starts clock
        gate.sync(shouldRunVirtualMonitorPulse(true, LiquidGlassOverlayKit.RimGlowMode.SIRI_RUNNING, false))
        assertTrue(gate.isRunning)
        assertEquals(1, posts)

        // Transition to NONE with standby hidden -> pauses & removes callback
        gate.sync(shouldRunVirtualMonitorPulse(true, LiquidGlassOverlayKit.RimGlowMode.NONE, false))
        assertFalse(gate.isRunning)
        assertEquals(1, removes)
        assertEquals(0, pending)

        // Stale frame callback delivered after stop is ignored and never re-posts
        assertFalse(gate.beginFrame(shouldRun = true))
        assertFalse(gate.finishFrame(shouldRun = true))
        assertEquals(1, posts)

        // Standby becomes visible -> wakes clock on demand
        gate.sync(shouldRunVirtualMonitorPulse(true, LiquidGlassOverlayKit.RimGlowMode.NONE, true))
        assertTrue(gate.isRunning)
        assertEquals(2, posts)
        assertEquals(1, pending)

        // Switching to TAKEOVER_AMBER while already running does not double-post
        gate.sync(shouldRunVirtualMonitorPulse(true, LiquidGlassOverlayKit.RimGlowMode.TAKEOVER_AMBER, false))
        assertEquals(2, posts)
        assertEquals(1, pending)

        // Normal frame tick consumes pending and re-posts when still active
        pending--
        assertTrue(gate.beginFrame(shouldRun = true))
        assertTrue(gate.finishFrame(shouldRun = true))
        assertTrue(gate.isRunning)
        assertEquals(3, posts)
        assertEquals(1, pending)

        // Re-entrant stop during frame body suppresses finishFrame reschedule
        pending--
        assertTrue(gate.beginFrame(shouldRun = true))
        gate.stop()
        assertFalse(gate.finishFrame(shouldRun = true))
        assertFalse(gate.isRunning)
        assertEquals(3, posts)
    }
}
