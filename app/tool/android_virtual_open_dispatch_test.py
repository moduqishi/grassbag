#!/usr/bin/env python3
"""Print a Kotlin/JVM regression using the production virtual-open adapter and fake transports.

Compile the generated source alongside MainHudPauseGeneration.kt and
VirtualDisplayFrameEpoch.kt. No Android, shell, Binder, ADB, or device is used.
"""
import sys
from pathlib import Path

source = Path(sys.argv[1]).read_text()
method = source[source.index("    internal fun startOnAuthorizedVirtualDisplay("):
                source.index("    private fun rejectedMainDispatch(")]
guarded = "beforeDispatch: () -> Boolean" in method

print("""
package dev.grassbag.grassbag

private object SafetyGate { fun isVirtualDisplayEnabled() = true }
private object Display { const val DEFAULT_DISPLAY = 0 }
private object VirtualDisplayController { fun activeDisplayId() = 7 }
private object Intent { const val ACTION_MAIN = "main"; const val CATEGORY_LAUNCHER = "launcher"; const val ACTION_VIEW = "view" }
internal class ComponentName { fun flattenToShortString() = "fixture/.Fake" }
internal class Uri(val scheme: String)
internal data class ShellExecResult(
    val ok: Boolean, val exitCode: Int, val stdout: String, val stderr: String, val channel: String, val error: String?
)

private class Fixture(private val invalidate: String?) {
    val surface = VirtualDisplayFrameEpoch()
    var ownsTurn = true
    var calls = 0
    fun ready(owns: Boolean, epoch: Long) = owns && ownsTurn && epoch == surface.generation

    enum class Phase { BINDER, RISH, WIRELESS }
    sealed interface VirtualLaunchChannel {
        val label: String
        data object ShizukuBinder : VirtualLaunchChannel { override val label = "binder" }
        data object ShizukuRish : VirtualLaunchChannel { override val label = "rish" }
        data class Wireless(val serial: String) : VirtualLaunchChannel { override val label = "adb" }
    }
    val connectedAdbSerial = "fixture"
    fun ensureRuntime() = this
    fun isContainerAdbReady() = true
    fun isShizukuAuthorized(forceLiveCheck: Boolean) = true

    private fun submit(afterPrep: (() -> Boolean)?): ShellExecResult {
        // Deterministically revoke after adapter checks/auth/runtime setup, on
        // entering the fake transport's prepare->dispatch boundary.
        if (invalidate == "owner") ownsTurn = false
        if (invalidate == "producer") {
            surface.newSurface()
            surface.publish(10)
        }
        return try {
            MainHudPauseGeneration.dispatch(afterPrep) {
                calls++
                ShellExecResult(true, 0, "", "", "fixture", null)
            }
        } catch (_: MainHudPauseGeneration.TransportRevoked) {
            rejectedMainDispatch("fixture")
        }
    }
    private fun rejectedMainDispatch(channel: String) = ShellExecResult(
        false, MainHudPauseGeneration.FENCED_TRANSPORT_EXIT, "", "", channel, null
    )
    fun execSystemServiceShellCommandViaShizuku(
        name: String, args: Array<String>, timeoutMs: Long, beforeDispatch: (() -> Boolean)? = null
    ) = submit(beforeDispatch)
    fun execViaShizukuRishSync(
        cmd: String, timeoutMs: Long, skipAuthRecheck: Boolean, beforeDispatch: (() -> Boolean)? = null
    ) = submit(beforeDispatch)
    fun execContainerAdbCommandSync(
        adbArgs: List<String>, timeoutMs: Long, beforeDispatch: (() -> Boolean)? = null
    ) = submit(beforeDispatch)
""")
print(method.replace("android.content.ComponentName", "ComponentName")
            .replace("android.net.Uri", "Uri")
            .replace("android.view.Display", "Display"))
argument = ", beforeDispatch = canCommit" if guarded else ""
print(f"""
    fun launch(phase: Phase): ShellExecResult? {{
        val owner = ownsTurn
        val epoch = surface.generation
        val canCommit = {{ ready(owner, epoch) }}
        val path = when (phase) {{
            Phase.BINDER -> VirtualLaunchChannel.ShizukuBinder
            Phase.RISH -> VirtualLaunchChannel.ShizukuRish
            Phase.WIRELESS -> VirtualLaunchChannel.Wireless(connectedAdbSerial)
        }}
        return startOnAuthorizedVirtualDisplay(path, 7, ComponentName(), null{argument})
    }}
}}

fun main() {{
    val failures = mutableListOf<String>()
    for (phase in Fixture.Phase.entries) {{
        val allowed = Fixture(null)
        check(allowed.launch(phase)?.ok == true && allowed.calls == 1)
        for (mode in listOf("owner", "producer")) {{
            val dropped = Fixture(mode)
            val result = dropped.launch(phase)
            if (dropped.calls != 0 || result?.exitCode != MainHudPauseGeneration.FENCED_TRANSPORT_EXIT) {{
                failures += "$phase dropped $mode submitted " + dropped.calls
            }}
        }}
    }}
    check(failures.isEmpty()) {{ failures.joinToString() }}
    println("9 authorized virtual launch dispatch checks passed: unchanged commits once, revoked owner or regenerated same display commits zero")
}}
""")
