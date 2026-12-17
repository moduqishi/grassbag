#!/usr/bin/env python3
"""Emit a JVM receipt regression for the actual controller with fake transports.

Pass VirtualDisplayController.kt (tap by default, or add --swipe) and compile
the output alongside MainHudPauseGeneration.kt.
"""
from argparse import ArgumentParser
from pathlib import Path

parser = ArgumentParser(description=__doc__)
parser.add_argument("controller", type=Path)
parser.add_argument("--swipe", action="store_true")
args = parser.parse_args()
source = args.controller.read_text(encoding="utf-8")


def extract(start, end):
    return source[source.index(start):source.index(end)]


helpers = (
    extract("    internal fun inactiveError(", "    internal fun startError(")
    + extract("    private fun virtualError(", "    internal fun inputFrameTicket(")
    + extract("    private fun incompleteVirtualInput(", "    fun displaySize(")
)
gesture = (
    extract("    fun injectSwipe(", "    fun injectSystemKey(") if args.swipe
    else extract("    fun injectTap(", "    fun injectSwipe(")
)

# Synthetic boundary ports only; neither the privileged host nor an Android runtime is loaded.

print(r"""
package dev.grassbag.grassbag

private const val VIRTUAL = 7
private data class FrameTicket(val displayId: Int)
private class JSONObject {
    private val values = mutableMapOf<String, Any>()
    fun put(key: String, value: Any) = apply { values[key] = value }
    fun optBoolean(key: String, fallback: Boolean = false) = values[key] as? Boolean ?: fallback
    fun optString(key: String) = values[key] as? String ?: ""
    operator fun get(key: String) = values[key]
}

private enum class Receipt { COMPLETED, PARTIAL, LOST_REPLY }
private enum class AlternateReceipt { COMPLETED, REJECTED, BLOCKED, TIMED_OUT }
private object Fakes {
    var connected = true
    var receipt = Receipt.COMPLETED
    var serviceAvailable = true
    var alternateReceipt = AlternateReceipt.COMPLETED
    var frameCurrent = true
    var expireWhileSelecting = false
    var expireAfterPrimary = false
    val submissions = mutableListOf<Pair<String, Int>>()

    fun reset() {
        connected = true
        receipt = Receipt.COMPLETED
        serviceAvailable = true
        alternateReceipt = AlternateReceipt.COMPLETED
        frameCurrent = true
        expireWhileSelecting = false
        expireAfterPrimary = false
        submissions.clear()
    }
}
private object PrivilegedVirtualDisplayClient {
    fun isConnected(): Boolean {
        if (Fakes.expireWhileSelecting) Fakes.frameCurrent = false
        return Fakes.connected
    }
    fun injectTap(displayId: Int, x: Float, y: Float, durationMs: Long) = record(displayId)
    fun injectSwipe(displayId: Int, x1: Float, y1: Float, x2: Float, y2: Float, durationMs: Long) = record(displayId)
    private fun record(displayId: Int): Boolean {
        Fakes.submissions += "primary" to displayId
        if (Fakes.expireAfterPrimary) Fakes.frameCurrent = false
        // Both partial completion and a lost receipt become the same Boolean false at this boundary.
        return Fakes.receipt == Receipt.COMPLETED
    }
}
private object Display { const val DEFAULT_DISPLAY = 0 }
private object Build {
    object VERSION { const val SDK_INT = 36 }
    object VERSION_CODES { const val R = 30 }
}
private object VirtualDisplayMonitorOverlay {
    fun peekInstance(): VirtualDisplayMonitorOverlay? = null
    fun showTapFx(vx: Float, vy: Float, vWidth: Int, vHeight: Int, label: String?, isLongPress: Boolean, durationMs: Long) = Unit
    fun showSwipeFx(x1: Float, y1: Float, x2: Float, y2: Float, vWidth: Int, vHeight: Int, durationMs: Long) = Unit
}
private object GrassBagAccessibilityService {
    fun current() = takeIf { Fakes.serviceAvailable }
    fun executeTapGesture(x: Float, y: Float, duration: Long, label: String?, displayId: Int, virtualFrame: FrameTicket) = record(displayId)
    fun executeSwipeGesture(x1: Float, y1: Float, x2: Float, y2: Float, duration: Long, displayId: Int, virtualFrame: FrameTicket) = record(displayId)
    private fun record(displayId: Int): JSONObject {
        val receipt = Fakes.alternateReceipt
        if (receipt == AlternateReceipt.REJECTED || receipt == AlternateReceipt.BLOCKED) {
            return JSONObject().put("ok", false).put("reason", "gesture_dispatch_rejected")
                .put("blocked", receipt == AlternateReceipt.BLOCKED)
        }
        Fakes.submissions += "alternate" to displayId
        return if (receipt == AlternateReceipt.TIMED_OUT) {
            JSONObject().put("ok", false).put("reason", "gesture_timeout")
        } else JSONObject().put("ok", true)
    }
}
private object AdbPrivilegeController {
    data class Result(val ok: Boolean, val exitCode: Int)
    fun activePrivilegeChannel() = "fixture"
    fun execPrivilegedShellSync(cmd: String, timeoutMs: Long, beforeDispatch: () -> Boolean): Result {
        check(beforeDispatch())
        Fakes.submissions += "legacy" to cmd.split(" ")[2].toInt()
        return Result(true, 0)
    }
}
private object Controller {
    private const val currentWidth = 40
    private const val currentHeight = 80
    private const val isPrivilegedHosted = true
    fun activeDisplayId() = VIRTUAL
    private fun awaitInputFrameTicket(displayId: Int, maxWaitMs: Long) =
        FrameTicket(displayId).takeIf { it.displayId == VIRTUAL && Fakes.frameCurrent }
    private fun isInputFrameCurrent(ticket: FrameTicket) = ticket.displayId == VIRTUAL && Fakes.frameCurrent
    private fun isDeferredInputCurrent(ticket: FrameTicket) = isInputFrameCurrent(ticket)
    private fun withDeferredInputFrame(ticket: FrameTicket, submit: () -> Boolean) =
        if (isDeferredInputCurrent(ticket)) submit() else null
    private fun queryHostDisplayState(displayId: Int, force: Boolean) = Unit
""")
print(helpers + gesture + "}")
print("private const val SWIPE = " + str(args.swipe).lower())
call = "injectSwipe(10f, 20f, 18f, 26f" if args.swipe else "injectTap(10f, 20f"
print(f"private fun invokeGesture(displayId: Int) = Controller.{call}, expectedDisplayId = displayId)")
print(r"""
fun main() {
    val failures = mutableListOf<String>()
    fun verify(
        name: String, reason: String?, calls: List<String>, displayId: Int = VIRTUAL,
        setup: () -> Unit = {}
    ) {
        Fakes.reset()
        setup()
        val result = invokeGesture(displayId)
        val expected = calls.map { it to VIRTUAL }
        if (result.optBoolean("ok") != (reason == null) ||
            result.optString("reason") != reason.orEmpty() || result["displayId"] != displayId.takeIf { it != Display.DEFAULT_DISPLAY } ||
            Fakes.submissions != expected
        ) failures += "$name: reason=${result.optString("reason")}, submissions=${Fakes.submissions}"
    }

    if (SWIPE) {
        verify("lost swipe reply, no alternate", "virtual_input_incomplete", listOf("primary")) {
            Fakes.receipt = Receipt.LOST_REPLY
        }
        verify("lost swipe reply, no legacy passage", "virtual_input_incomplete", listOf("primary")) {
            Fakes.receipt = Receipt.LOST_REPLY
            Fakes.serviceAvailable = false
        }
        verify("lost swipe reply with a different frame, no retry hint", "virtual_input_incomplete", listOf("primary")) {
            Fakes.receipt = Receipt.LOST_REPLY
            Fakes.expireAfterPrimary = true
        }
        verify("primary not called, existing alternate once", null, listOf("alternate")) {
            Fakes.connected = false
        }
        verify("primary not called and alternate definitely not submitted, existing fallback once", null, listOf("legacy")) {
            Fakes.connected = false
            Fakes.alternateReceipt = AlternateReceipt.REJECTED
        }
        verify("alternate timed out after submission, no legacy passage", "virtual_input_incomplete", listOf("alternate")) {
            Fakes.connected = false
            Fakes.alternateReceipt = AlternateReceipt.TIMED_OUT
        }
        verify("blocked alternate is not permission to fall back", "virtual_input_incomplete", emptyList()) {
            Fakes.connected = false
            Fakes.alternateReceipt = AlternateReceipt.BLOCKED
        }
        verify("frame expires before an unselected primary can be bypassed", "virtual_frame_not_ready", emptyList()) {
            Fakes.connected = false
            Fakes.expireWhileSelecting = true
        }
        check(failures.isEmpty()) { failures.joinToString("\n") }
        println("8 virtual swipe receipt checks passed (JVM/fakes only)")
        return
    }

    verify("primary completed once", null, listOf("primary"))
    verify("partial receipt, no alternate", "virtual_input_incomplete", listOf("primary")) {
        Fakes.receipt = Receipt.PARTIAL
    }
    verify("lost reply, no legacy replay", "virtual_input_incomplete", listOf("primary")) {
        Fakes.receipt = Receipt.LOST_REPLY
        Fakes.serviceAvailable = false
    }
    verify("lost reply after frame changed, still no replay", "virtual_input_incomplete", listOf("primary")) {
        Fakes.receipt = Receipt.LOST_REPLY
        Fakes.expireAfterPrimary = true
    }
    verify("unselected primary, existing alternate once", null, listOf("alternate")) {
        Fakes.connected = false
    }
    verify("unselected primary, stale ticket before alternate", "virtual_frame_not_ready", emptyList()) {
        Fakes.connected = false
        Fakes.expireWhileSelecting = true
    }
    verify("stale ticket before selected primary", "virtual_frame_not_ready", emptyList()) {
        Fakes.expireWhileSelecting = true
    }
    verify("virtual entry rejects physical display", "virtual_display_not_active", emptyList(), displayId = 0)

    check(failures.isEmpty()) { failures.joinToString("\n") }
    println("8 virtual tap receipt checks passed (JVM/fakes only)")
}
""")
