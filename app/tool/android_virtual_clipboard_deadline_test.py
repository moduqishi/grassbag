#!/usr/bin/env python3
"""Emit a JVM test for the actual posted clipboard block, using fake queue/data only.

Pass GrassBagAccessibilityService.kt (optionally with --claim-race-only) and
compile the output alongside
MainHudPauseGeneration.kt. No Android classes, system clipboard, or device are loaded.
"""
import sys
from pathlib import Path

source = Path(sys.argv[1]).read_text(encoding="utf-8")
start = source.index("            if (!ok && text.isNotEmpty()) {", source.index("    fun executeType("))
end = source.index("            if (mainFenceRejected.get()) return staleMainHudAction()", start)

print(r"""
package dev.grassbag.grassbag

import java.util.concurrent.CountDownLatch as ThreadLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference

private object android {
    object os {
        object SystemClock {
            fun elapsedRealtime(): Long {
                val observed = Fakes.now
                // The pre-claim read gets the last still-valid time; time advances
                // before the caller can claim the write, without waking the waiter.
                if (Fakes.mode == Mode.DEADLINE_ACROSS_CLAIM && Fakes.reads == 1 && observed == 0L) {
                    Fakes.now = 1501L
                }
                return observed
            }
        }
    }
}
private object Context { const val CLIPBOARD_SERVICE = "fixture" }
private object Display { const val DEFAULT_DISPLAY = 0 }
private object AccessibilityNodeInfo { const val ACTION_PASTE = 14 }
private object Focused {
    fun performAction(action: Int): Boolean {
        check(action == AccessibilityNodeInfo.ACTION_PASTE)
        Fakes.pastes++
        return true
    }
}
private data class ClipData(val label: String, val payload: String) {
    companion object {
        fun newPlainText(label: String, payload: String) = ClipData(label, payload)
    }
}
private class ClipboardManager {
    val primaryClip: ClipData
        get() {
            Fakes.reads++
            if (Fakes.mode == Mode.DEADLINE_DURING_READ) Fakes.now = 1501L
            if (Fakes.mode == Mode.STOP_DURING_READ) MainHudPauseGeneration.shared.setLatch(Fakes.stop, true)
            return Fakes.clip
        }
    val primaryClipDescription get() = Fakes.clip
    fun setPrimaryClip(value: ClipData) {
        if (Fakes.mode == Mode.ADMITTED_IN_FLIGHT && value !== Fakes.original) {
            Fakes.admitted.countDown()
            check(Fakes.release.await(3, TimeUnit.SECONDS))
        }
        Fakes.writes++
        Fakes.clip = value
    }
}
private val mainHandler = Fakes.handler
private fun getSystemService(name: String): Any? = ClipboardManager()
private class FakeQueue {
    val immediate = ArrayDeque<() -> Unit>()
    val delayed = ArrayDeque<() -> Unit>()
    fun post(action: () -> Unit) { immediate.addLast(action) }
    fun postDelayed(action: () -> Unit, delay: Long) { delayed.addLast(action) }
    fun runOne() = immediate.removeFirst().invoke()
}
private enum class Mode {
    DEADLINE_BEFORE_WAITER, DEADLINE_DURING_READ, DEADLINE_ACROSS_CLAIM, INTERRUPTED_WAIT, STOP_DURING_READ,
    ADMITTED_IN_FLIGHT, TIMELY
}
private object Fakes {
    var mode = Mode.TIMELY
    @Volatile var now = 0L
    val original = ClipData("fixture-original", "previous value")
    var clip = original
    var reads = 0
    var writes = 0
    var pastes = 0
    val handler = FakeQueue()
    val stop = AtomicBoolean(false)
    val admitted = ThreadLatch(1)
    val release = ThreadLatch(1)
    var worker: Thread? = null
    fun reset(next: Mode) {
        mode = next
        now = 0L
        clip = original
        reads = 0
        writes = 0
        pastes = 0
        handler.immediate.clear()
        handler.delayed.clear()
        MainHudPauseGeneration.shared.setLatch(stop, false)
    }
}
private class CountDownLatch(count: Int) {
    private var complete = false
    fun countDown() { complete = true }
    fun await(timeout: Long, unit: TimeUnit): Boolean {
        check(timeout == 1500L && unit == TimeUnit.MILLISECONDS)
        when (Fakes.mode) {
            Mode.DEADLINE_BEFORE_WAITER -> Fakes.now = 1501L
            Mode.INTERRUPTED_WAIT -> throw InterruptedException("fixture interrupts the wait")
            Mode.ADMITTED_IN_FLIGHT -> {
                Fakes.worker = Thread { Fakes.handler.runOne() }.apply { isDaemon = true; start() }
                check(Fakes.admitted.await(3, TimeUnit.SECONDS))
                Fakes.now = 1501L
                return false
            }
            else -> Unit
        }
        Fakes.handler.runOne()
        return complete
    }
}
private fun exercise(virtual: Boolean): Boolean {
    val displayId = if (virtual) 7 else 0
    val frame = if (virtual) MainHudPauseGeneration.shared.sample(Fakes.stop::get) else null
    val canWriteMain: (() -> Boolean)? = if (virtual) null else ({ !Fakes.stop.get() })
    fun onFrame(action: () -> Boolean): Boolean? {
        if (frame != null && !MainHudPauseGeneration.shared.sameControlEpoch(frame)) return null
        if (canWriteMain?.invoke() == false) return null
        return action()
    }
    val text = "fixture input"
    val focused = Focused
    var ok = false   // Enter precisely where the existing non-sensitive ACTION_SET_TEXT returned false.
""")
print(source[start:end])
print(r"""
    return ok
}
""")
print("private const val CLAIM_RACE_ONLY = " + str(sys.argv[2:] == ["--claim-race-only"]).lower())
print(r"""
fun main() {
    val failures = mutableListOf<String>()
    fun verify(condition: Boolean, name: String) {
        if (!condition) failures += "$name: reads=${Fakes.reads}, writes=${Fakes.writes}, pastes=${Fakes.pastes}"
    }
    fun noLateWrites(mode: Mode) {
        Fakes.reset(mode)
        val accepted = exercise(true)
        while (Fakes.handler.immediate.isNotEmpty()) Fakes.handler.runOne()
        verify(!accepted && Fakes.writes == 0 && Fakes.pastes == 0 && Fakes.clip === Fakes.original,
            mode.name)
    }
    noLateWrites(Mode.DEADLINE_ACROSS_CLAIM)
    if (CLAIM_RACE_ONLY) {
        check(failures.isEmpty()) { failures.joinToString("\n") }
        println("1 clipboard claim/deadline case passed (JVM/fakes only)")
        return
    }
    noLateWrites(Mode.DEADLINE_BEFORE_WAITER)
    noLateWrites(Mode.DEADLINE_DURING_READ)
    noLateWrites(Mode.INTERRUPTED_WAIT)
    noLateWrites(Mode.STOP_DURING_READ)

    for (virtual in listOf(true, false)) {
        Fakes.reset(Mode.TIMELY)
        val ok = exercise(virtual)
        verify(ok && Fakes.writes == 1 && Fakes.pastes == 1 && Fakes.handler.delayed.size == 1,
            "existing timely write/paste/restore virtual=$virtual")
        Fakes.handler.delayed.removeFirst().invoke()
        verify(Fakes.writes == 2 && Fakes.clip === Fakes.original, "existing timely restoration virtual=$virtual")
    }

    Fakes.reset(Mode.ADMITTED_IN_FLIGHT)
    val admittedButUnconfirmed = exercise(true)
    Fakes.release.countDown()
    val worker = checkNotNull(Fakes.worker)
    worker.join(3000)
    // Already admitted before the deadline cannot be revoked here. This test
    // only proves that the unconfirmed write cannot do paste or be replayed.
    verify(!worker.isAlive && Fakes.admitted.count == 0L && !admittedButUnconfirmed && Fakes.writes <= 1 &&
        Fakes.pastes == 0 && Fakes.handler.immediate.isEmpty() && Fakes.handler.delayed.isEmpty(),
        "already-admitted write is not retried")
    check(failures.isEmpty()) { failures.joinToString("\n") }
    println("8 clipboard schedule cases passed (JVM/fakes only; no system clipboard)")
}
""")
