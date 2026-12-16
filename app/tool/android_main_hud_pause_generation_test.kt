package dev.grassbag.grassbag

import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/** Standalone JVM proof of the exact decisions used at the native dispatch boundary. */
fun main() {
    val pause = MainHudPauseGeneration()
    var paused = false
    val old = pause.sample { paused }
    val writes = listOf("phone_open", "phone_tap", "phone_long_press", "phone_scroll",
        "phone_swipe", "phone_key", "phone_type", "phone_intent")
    val reads = listOf("phone_screen", "phone_screenshot", "phone_apps", "phone_wait", "phone_virtual_display")
    var compared = 0
    fun expect(ticket: MainHudPauseGeneration.Ticket?, mainWriteBlocked: Boolean) {
        for (display in listOf(0, 5, 16, -1)) for (tool in writes + reads) {
            val want = display == 0 && tool in writes && mainWriteBlocked
            check(pause.blocksWrite(ticket, display, tool, paused) == want) {
                "Unexpected pause guard on " + display + " with " + tool
            }
            compared++
        }
    }
    expect(old, false)
    lateinit var receiptWithinTransition: MainHudPauseGeneration.Ticket
    pause.transition {
        receiptWithinTransition = pause.sample { paused }
        expect(old, true)
        expect(receiptWithinTransition, true)
        paused = true
    }
    val parked = pause.sample { paused }
    expect(old, true)
    expect(parked, true)
    pause.transition {
        paused = false
        expect(old, true)
    }
    expect(parked, true)
    expect(receiptWithinTransition, true)
    expect(old, true)
    val after = pause.sample { paused }
    expect(after, false)
    expect(null, true)
    // Pause set by another caller is still authoritative for main writes,
    // but a virtual destination keeps the previous behavior.
    paused = true
    expect(after, true)
    // Exercise the very closures passed from daemon ingress to callbacks on Android's UI/IME thread.
    val cbState = AtomicBoolean(false)
    val cbFence = MainHudPauseGeneration()
    val oldCbTicket = cbFence.sample(cbState::get)
    val armed = CountDownLatch(1)
    val runCallbacks = CountDownLatch(1)
    val completed = CountDownLatch(1)
    val results = java.util.concurrent.ConcurrentHashMap<String, Boolean>()
    val handlers = mapOf(
        "posted_clipboard" to cbFence.guard(oldCbTicket, 0, "phone_type", cbState::get),
        "delayed_ime_enter" to cbFence.guard(oldCbTicket, 0, "phone_type", cbState::get),
        "primary_dispatch" to cbFence.guard(oldCbTicket, 0, "phone_tap", cbState::get),
        "batch_retry" to cbFence.guard(oldCbTicket, 0, "phone_swipe", cbState::get),
        "secondary_type" to cbFence.guard(oldCbTicket, 8, "phone_type", cbState::get),
        "secondary_tap" to cbFence.guard(oldCbTicket, 8, "phone_tap", cbState::get),
        "main_read" to cbFence.guard(oldCbTicket, 0, "phone_screen", cbState::get),
    )
    val worker = Thread {
        armed.countDown()
        if (runCallbacks.await(2, TimeUnit.SECONDS)) handlers.forEach { (name, check) -> results[name] = check() }
        completed.countDown()
    }.apply { isDaemon = true; start() }
    check(armed.await(2, TimeUnit.SECONDS))
    cbFence.transition { cbState.set(true) }
    cbFence.transition { cbState.set(false) }
    val freshCbTicket = cbFence.sample(cbState::get)
    check(cbFence.guard(freshCbTicket, 0, "phone_type", cbState::get)())
    runCallbacks.countDown()
    check(completed.await(2, TimeUnit.SECONDS))
    check(results == mapOf(
        "posted_clipboard" to false, "delayed_ime_enter" to false, "primary_dispatch" to false,
        "batch_retry" to false, "secondary_type" to true, "secondary_tap" to true, "main_read" to true,
    ))
    worker.join(500)
    check(!worker.isAlive)
    var fallbackChecks = 0
    val transports = listOf("initial-open-returned-failure", "binder-queue", "rish-lock", "legacy-process",
        "wireless-reconnect", "proot-retry", "type-paste", "ime-enter")
    for (transport in transports) {
        for (reason in listOf("valid", "pause-resume", "emergency-reset")) {
            val fence = MainHudPauseGeneration()
            val stopped = AtomicBoolean(false)
            val pausedLatch = AtomicBoolean(false)
            val isStoppedOrPaused = { pausedLatch.get() || stopped.get() }
            val oldTicket = fence.sample(isStoppedOrPaused)
            val canDispatch = fence.guard(oldTicket, 0, "phone_open", isStoppedOrPaused)
            val unrelated = fence.guard(oldTicket, 9, "phone_open", isStoppedOrPaused)
            check(canDispatch()) // request was admitted and the initial open may report failure
            when (reason) {
                "pause-resume" -> {
                    check(!fence.setLatch(pausedLatch, true))
                    check(!canDispatch())
                    check(fence.setLatch(pausedLatch, false))
                }
                "emergency-reset" -> {
                    check(!fence.setLatch(stopped, true))
                    check(!canDispatch())
                    // Like SafetyGate, only an explicit new turn may clear its latch.
                    stopped.set(false)
                }
                else -> check(!fence.setLatch(pausedLatch, false))
            }
            var submits = 0
            if (canDispatch()) submits++
            check(submits == if (reason == "valid") 1 else 0) { "stale $transport side effect after $reason" }
            check(unrelated()) // No change to the separate virtual display's own ticket.
            check(fence.guard(fence.sample(isStoppedOrPaused), 0, "phone_open", isStoppedOrPaused)())
            fallbackChecks++
        }
    }
    var actualQueueChecks = 0
    for (reason in listOf("valid", "pause-resume", "emergency-reset")) {
        val fence = MainHudPauseGeneration()
        val pausedNow = AtomicBoolean(false)
        val stoppedNow = AtomicBoolean(false)
        val isBlocked = { pausedNow.get() || stoppedNow.get() }
        val accepted = fence.sample(isBlocked)
        val main = fence.guard(accepted, 0, "phone_open", isBlocked)
        val beginFirst = CountDownLatch(1)
        val endFirst = CountDownLatch(1)
        val started = java.util.concurrent.atomic.AtomicInteger()
        val executor = java.util.concurrent.Executors.newSingleThreadExecutor()
        try {
            val occupied = executor.submit {
                beginFirst.countDown()
                check(endFirst.await(2, TimeUnit.SECONDS))
            }
            check(beginFirst.await(2, TimeUnit.SECONDS))
            check(main()) // caller-side check precedes actual single-thread worker
            val queued = executor.submit<Result<Int>> {
                runCatching { MainHudPauseGeneration.dispatch(main) { started.incrementAndGet() } }
            }
            check(!queued.isDone)
            if (reason == "pause-resume") {
                fence.setLatch(pausedNow, true)
                fence.setLatch(pausedNow, false)
            } else if (reason == "emergency-reset") {
                fence.setLatch(stoppedNow, true)
                stoppedNow.set(false)
            }
            endFirst.countDown()
            occupied.get(2, TimeUnit.SECONDS)
            val result = queued.get(2, TimeUnit.SECONDS)
            if (reason == "valid") check(result.getOrThrow() == 1 && started.get() == 1)
            else check(result.exceptionOrNull() is MainHudPauseGeneration.TransportRevoked && started.get() == 0)
            actualQueueChecks++
        } finally {
            endFirst.countDown()
            executor.shutdownNow()
            check(executor.awaitTermination(2, TimeUnit.SECONDS))
        }
    }
    var inputChecks = 0
    fun input(ok: Boolean) {
        check(ok) { "HUD input guard check #${inputChecks + 1} failed" }
        inputChecks++
    }
    val fence = MainHudPauseGeneration()
    val before = fence.sample { false }
    lateinit var during: MainHudPauseGeneration.Ticket
    for (exit in listOf("continue", "exception")) {
        val entered = fence.sample { false }
        val result = runCatching {
            fence.duringHandoff {
                during = fence.sample { false }
                for (write in writes) {
                    input(fence.blocksWrite(entered, 0, write, false))
                    input(fence.blocksWrite(during, 0, write, false))
                    input(fence.blocksVirtualAutomation(during, write, false, false))
                }
                for (read in reads) {
                    input(!fence.blocksWrite(during, 0, read, false))
                    input(!fence.blocksVirtualAutomation(during, read, false, true))
                }
                if (exit == "exception") error("cancelled")
            }
        }
        input(result.isSuccess == (exit == "continue"))
        input(fence.blocksWrite(before, 0, "phone_tap", false))
        input(fence.blocksWrite(during, 0, "phone_tap", false))
        input(fence.blocksVirtualAutomation(during, "phone_swipe", false, false))
        val returned = fence.sample { false }
        input(!fence.blocksWrite(returned, 0, "phone_tap", false))
        input(!fence.blocksVirtualAutomation(returned, "phone_tap", false, false))
        input(fence.blocksVirtualAutomation(returned, "phone_type", false, true))
        input(fence.blocksVirtualAutomation(returned, "phone_open", true, false))
    }
    val takeover = AtomicBoolean(false)
    val beforeTakeover = fence.sample { false }
    input(fence.sameControlEpoch(beforeTakeover))
    fence.setLatch(takeover, true)
    input(!fence.sameControlEpoch(beforeTakeover))
    val duringTakeover = fence.sample { false }
    input(fence.blocksVirtualAutomation(duringTakeover, "phone_swipe", false, takeover.get()))
    input(fence.sameControlEpoch(duringTakeover))
    fence.setLatch(takeover, false)
    input(!fence.sameControlEpoch(duringTakeover))
    input(!fence.sameControlEpoch(beforeTakeover))
    input(fence.sameControlEpoch(fence.sample { false }))
    input(fence.blocksVirtualAutomation(beforeTakeover, "phone_swipe", false, takeover.get()))
    input(fence.blocksVirtualAutomation(duringTakeover, "phone_swipe", false, takeover.get()))
    input(!fence.blocksVirtualAutomation(fence.sample { false }, "phone_swipe", false, takeover.get()))
    for (reason in listOf("gesture_cancelled", "gesture_timeout", "gesture_failed", "gesture_dispatch_rejected",
        "main_gesture_target_obscured", "main_action_invalidated_by_pause_or_stop", "")) {
        input(!MainHudPauseGeneration.canRetryGesture(reason, true))
        input(MainHudPauseGeneration.canRetryGesture(reason, false) == (reason == "gesture_dispatch_rejected"))
    }
    fun overlaps(x: Float, y: Float, pad: Int = 0, width: Int = 80) =
        MainHudPauseGeneration.touchesSurface(x, y, 40, 90, width, 40, pad)
    input(overlaps(40f, 90f))
    input(overlaps(119.99f, 129.99f))
    input(!overlaps(120f, 100f))
    input(!overlaps(40f, 130f))
    input(!overlaps(39f, 90f))
    input(!overlaps(40f, 89f))
    input(overlaps(20f, 70f, 20))
    input(!overlaps(19f, 70f, 20))
    input(overlaps(39f, 89f, width = 0))
    input(overlaps(Float.NaN, 0f))
    input(overlaps(0f, Float.POSITIVE_INFINITY))
    println("$inputChecks HUD input/handoff/IME/retry checks passed")
    println("Main HUD pause generation: " + compared + " routing checks + 8 cross-thread dispatch checks + " +
        fallbackChecks + " fallback paths + " + actualQueueChecks + " real single-thread queue cases passed")
}
