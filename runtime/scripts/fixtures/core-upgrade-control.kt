package dev.grassbag.grassbag

import java.nio.file.Files
import java.util.concurrent.TimeUnit

fun main() {
    val root = Files.createTempDirectory("gb-upgrade-").toFile()
    var passed = 0
    fun test(name: String, body: () -> Unit) {
        body()
        passed++
        println("PASS $name")
    }
    try {
        test("silent install has true elapsed feedback and is never killed just for silence") {
            var time = 0L
            val events = mutableListOf<Long>()
            val status = awaitCoreInstall(
                waitForExit = { wait -> time += wait; time >= 49_000 },
                isCancelled = { false },
                onWaiting = { events.add(it) },
                timeoutMs = 60_000,
                monotonicMillis = { time },
            )
            check(status == CoreInstallWait.EXITED)
            check(events == (5_000L..45_000L step 5_000L).toList())
        }
        test("mirror wait times out at its bounded deadline, then next source may succeed") {
            var tick = 0L
            val sourceOrder = mutableListOf<String>()
            val control = CoreUpgradeControl()
            installCoreWithSourceFallback(listOf("mirror", "official"), control) { _, source ->
                sourceOrder += source
                val began = tick
                val wait = awaitCoreInstall(
                    waitForExit = { ms -> tick += ms; source == "official" && tick - began >= 25 },
                    isCancelled = control::isCancelled,
                    onWaiting = {},
                    timeoutMs = 100, pollMs = 10, heartbeatMs = 25, monotonicMillis = { tick },
                )
                if (source == "mirror") {
                    check(wait == CoreInstallWait.DEADLINE)
                    "mirror timed out"
                } else {
                    check(wait == CoreInstallWait.EXITED)
                    null
                }
            }
            check(sourceOrder == listOf("mirror", "official"))
        }
        test("cancellation kills staging, never tries official, never activates") {
            var time = 0L
            val control = CoreUpgradeControl()
            val sources = mutableListOf<String>()
            val result = runCatching {
                installCoreWithSourceFallback(listOf("mirror", "official"), control) { _, source ->
                    sources += source
                    val outcome = awaitCoreInstall(
                        waitForExit = { time += it; if (time >= 410) control.cancel(); false },
                        isCancelled = control::isCancelled, onWaiting = {},
                        timeoutMs = 1_500, monotonicMillis = { time },
                    )
                    check(outcome == CoreInstallWait.CANCELLED)
                    control.requireStaging()
                    error("cancel did not abort")
                }
            }
            check(result.exceptionOrNull() is CoreUpgradeCancelled)
            check(sources == listOf("mirror"))
            check(runCatching { control.beginActivation() }.exceptionOrNull() is CoreUpgradeCancelled)
        }
        test("activation wins over a late cancel") {
            val control = CoreUpgradeControl()
            control.beginActivation()
            check(!control.cancel())
        }
        test("real quiet process feedback completes without killing a successful install") {
            val process = ProcessBuilder("/bin/sh", "-c", "sleep 0.55").start()
            val feedback = mutableListOf<Long>()
            try {
                val result = awaitCoreInstall(
                    waitForExit = { process.waitFor(it, TimeUnit.MILLISECONDS) },
                    isCancelled = { false }, onWaiting = { feedback.add(it) },
                    timeoutMs = 2000, heartbeatMs = 100, pollMs = 30,
                )
                check(result == CoreInstallWait.EXITED && process.exitValue() == 0)
                check(feedback.size >= 3)
            } finally {
                if (process.isAlive) process.destroyForcibly()
            }
        }
        test("cancelling or failing before activation keeps active and previous standby byte-for-byte") {
            val area = root.resolve("before").apply { mkdir() }
            val active = area.resolve("slot-a").apply { mkdir() }
            val standby = area.resolve("slot-b").apply { mkdir() }
            active.resolve("core").writeText("active-a")
            standby.resolve("core").writeText("previous-b")
            val candidate = area.resolve("candidate").apply { mkdir() }
            candidate.resolve("core").writeText("partially installed")
            val txn = CoreUpgradeFiles(candidate, standby, area.resolve("backup")) { it.deleteRecursively() }
            txn.discard("slot-a")
            check(active.resolve("core").readText() == "active-a")
            check(standby.resolve("core").readText() == "previous-b")
            check(!candidate.exists())
        }
        test("failed startup restores old standby, and an active slot is never deleted") {
            val area = root.resolve("failed-start").apply { mkdir() }
            val active = area.resolve("slot-a").apply { mkdir() }
            val standby = area.resolve("slot-b").apply { mkdir() }
            active.resolve("core").writeText("active-a")
            standby.resolve("core").writeText("previous-b")
            val candidate = area.resolve("candidate").apply { mkdir() }
            candidate.resolve("core").writeText("candidate-b")
            val prior = area.resolve("backup")
            val txn = CoreUpgradeFiles(candidate, standby, prior) { it.deleteRecursively() }
            txn.promote()
            txn.discard("slot-b")
            check(standby.resolve("core").readText() == "candidate-b")
            txn.discard("slot-a")
            check(active.resolve("core").readText() == "active-a")
            check(standby.resolve("core").readText() == "previous-b")
            check(!prior.exists())
        }
        test("successful health check discards only the superseded standby backup") {
            val area = root.resolve("healthy").apply { mkdir() }
            val standby = area.resolve("slot-b").apply { mkdir() }
            standby.resolve("core").writeText("previous")
            val candidate = area.resolve("candidate").apply { mkdir() }
            candidate.resolve("core").writeText("new")
            val backup = area.resolve("backup")
            val txn = CoreUpgradeFiles(candidate, standby, backup) { it.deleteRecursively() }
            txn.promote()
            txn.accept()
            check(!backup.exists())
            check(standby.resolve("core").readText() == "new")
        }
        println("Core upgrade recovery: $passed passed")
    } finally {
        root.deleteRecursively()
    }
}
