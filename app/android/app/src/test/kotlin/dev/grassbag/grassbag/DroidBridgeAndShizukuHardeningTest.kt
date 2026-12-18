package dev.grassbag.grassbag

import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.Closeable
import java.io.File
import java.nio.file.Files
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference

class DroidBridgeAndShizukuHardeningTest {

    @get:Rule
    val tempFolder = TemporaryFolder()

    @Before
    fun setUp() {
        SafetyGate.resetEmergencyStop()
    }

    @After
    fun tearDown() {
        SafetyGate.resetEmergencyStop()
    }

    @Test
    fun `resolveContainerHomeFile blocks sensitive secret directories under root`() {
        val home = tempFolder.newFolder("home")
        val workspace = File(home, "workspace").apply { mkdirs() }
        val normalFile = File(workspace, "notes.txt").apply { writeText("hello") }
        val rootNormalFile = File(home, "readme.md").apply { writeText("ok") }

        val secretPaths = listOf(
            ".dsh/credentials.json",
            ".android/adbkey",
            ".ssh/id_rsa",
            ".gnupg/private-keys-v1.d/key"
        )
        for (rel in secretPaths) {
            File(home, rel).apply {
                parentFile?.mkdirs()
                writeText("secret")
            }
            assertNull("Expected /root/$rel to be blocked", DroidBridgeDaemon.resolveContainerHomeFile(home, "/root/$rel"))
            assertNull("Expected ~/$rel to be blocked", DroidBridgeDaemon.resolveContainerHomeFile(home, "~/$rel"))
            assertNull("Expected ../$rel to be blocked", DroidBridgeDaemon.resolveContainerHomeFile(home, "../$rel"))
            assertNull(
                "Expected host path ${File(home, rel).absolutePath} to be blocked",
                DroidBridgeDaemon.resolveContainerHomeFile(home, File(home, rel).absolutePath)
            )
        }

        // Directories themselves, NUL bytes, and paths escaping home are also rejected.
        assertNull(DroidBridgeDaemon.resolveContainerHomeFile(home, "/root/.dsh"))
        assertNull(DroidBridgeDaemon.resolveContainerHomeFile(home, "/root/workspace/notes.txt\u0000"))
        assertNull(DroidBridgeDaemon.resolveContainerHomeFile(home, "/etc/passwd"))
        assertNull(DroidBridgeDaemon.resolveContainerHomeFile(home, "   "))

        // Regular files inside /root and /root/workspace remain accessible.
        assertEquals(normalFile.canonicalFile, DroidBridgeDaemon.resolveContainerHomeFile(home, "/root/workspace/notes.txt"))
        assertEquals(normalFile.canonicalFile, DroidBridgeDaemon.resolveContainerHomeFile(home, "~/workspace/notes.txt"))
        assertEquals(normalFile.canonicalFile, DroidBridgeDaemon.resolveContainerHomeFile(home, "notes.txt"))
        assertEquals(rootNormalFile.canonicalFile, DroidBridgeDaemon.resolveContainerHomeFile(home, "/root/readme.md"))
    }

    @Test
    fun `resolveContainerHomeFile blocks symlinks resolving into sensitive directories or outside home`() {
        val sandbox = tempFolder.newFolder("sandbox")
        val home = File(sandbox, "home").apply { mkdirs() }
        val workspace = File(home, "workspace").apply { mkdirs() }
        val adbKey = File(home, ".android/adbkey").apply {
            parentFile?.mkdirs()
            writeText("PRIVATE KEY")
        }
        val dshToken = File(home, ".dsh/token").apply {
            parentFile?.mkdirs()
            writeText("TOKEN")
        }
        val sshDir = File(home, ".ssh").apply { mkdirs() }
        val sshKey = File(sshDir, "id_ed25519").apply { writeText("SSH KEY") }
        val outsideSecret = File(sandbox, "outside.txt").apply { writeText("OUTSIDE") }
        val safeTarget = File(home, "shared/report.txt").apply {
            parentFile?.mkdirs()
            writeText("SAFE")
        }

        val linkToAdbKey = File(workspace, "adbkey.txt")
        val linkToDsh = File(workspace, "dsh-token")
        val linkToSshDir = File(workspace, "ssh-dir")
        val linkOutside = File(workspace, "escape.txt")
        val linkSafe = File(workspace, "report-link.txt")
        Files.createSymbolicLink(linkToAdbKey.toPath(), adbKey.toPath())
        Files.createSymbolicLink(linkToDsh.toPath(), dshToken.toPath())
        Files.createSymbolicLink(linkToSshDir.toPath(), sshDir.toPath())
        Files.createSymbolicLink(linkOutside.toPath(), outsideSecret.toPath())
        Files.createSymbolicLink(linkSafe.toPath(), safeTarget.toPath())

        assertNull(DroidBridgeDaemon.resolveContainerHomeFile(home, "/root/workspace/adbkey.txt"))
        assertNull(DroidBridgeDaemon.resolveContainerHomeFile(home, "dsh-token"))
        assertNull(DroidBridgeDaemon.resolveContainerHomeFile(home, "/root/workspace/ssh-dir/${sshKey.name}"))
        assertNull(DroidBridgeDaemon.resolveContainerHomeFile(home, "/root/workspace/escape.txt"))
        assertEquals(safeTarget.canonicalFile, DroidBridgeDaemon.resolveContainerHomeFile(home, "/root/workspace/report-link.txt"))
    }

    @Test
    fun `evaluatePmInstallGate enforces emergency stop user confirmation and records audit`() {
        val confirmCalled = AtomicInteger(0)

        // 1. Emergency stop active -> immediately rejected without prompting.
        SafetyGate.triggerEmergencyStop()
        val stopped = DroidBridgeDaemon.evaluatePmInstallGate("evil.apk") {
            confirmCalled.incrementAndGet()
            PhoneOverlayController.ConfirmDecision.ALLOW_ONCE
        }
        assertFalse(stopped.allowed)
        assertTrue(stopped.reason.contains("emergency_stop_active"))
        assertEquals(0, confirmCalled.get())
        assertTrue(
            SafetyGate.recentAudit(10).any {
                it["tool"] == "droid_pm_install" && it["target"] == "evil.apk" && it["allowed"] == false
            }
        )

        SafetyGate.resetEmergencyStop()

        // 2. Denied / timed out / unavailable / stopped decisions are rejected and audited.
        val rejectedCases = mapOf(
            PhoneOverlayController.ConfirmDecision.DENY to "user_cancelled_install",
            PhoneOverlayController.ConfirmDecision.STOP to "emergency_stop_triggered",
            PhoneOverlayController.ConfirmDecision.TIMEOUT to "confirm_timeout",
            PhoneOverlayController.ConfirmDecision.UNAVAILABLE to "confirm_overlay_unavailable"
        )
        for ((decision, expectedReason) in rejectedCases) {
            val res = DroidBridgeDaemon.evaluatePmInstallGate("app-$expectedReason.apk") { decision }
            assertFalse(res.allowed)
            assertEquals(expectedReason, res.reason)
            assertTrue(
                SafetyGate.recentAudit(20).any {
                    it["tool"] == "droid_pm_install" &&
                        it["target"] == "app-$expectedReason.apk" &&
                        it["allowed"] == false &&
                        it["reason"] == expectedReason
                }
            )
        }

        // 3. Emergency stop triggered while confirmation dialog was open -> rejected.
        val racedStop = DroidBridgeDaemon.evaluatePmInstallGate("raced.apk") {
            SafetyGate.triggerEmergencyStop()
            PhoneOverlayController.ConfirmDecision.ALLOW_ONCE
        }
        assertFalse(racedStop.allowed)
        SafetyGate.resetEmergencyStop()

        // 4. Approved once -> allowed.
        val allowed = DroidBridgeDaemon.evaluatePmInstallGate("good.apk") {
            confirmCalled.incrementAndGet()
            PhoneOverlayController.ConfirmDecision.ALLOW_ONCE
        }
        assertTrue(allowed.allowed)
        assertEquals(1, confirmCalled.get())
    }

    @Test
    fun `validateExternalOpenUrl enforces strict http or https and blocks control chars backslashes and empty host`() {
        val allowed = listOf(
            "https://example.com",
            "https://example.com/path?a=1&b=2#frag",
            "HTTP://EXAMPLE.COM:8080/hello",
            "http://127.0.0.1:3080/status",
            "http://[::1]:8080/ping",
            "  https://example.com/trimmed  "
        )
        for (url in allowed) {
            assertNotNull("Expected URL to be allowed: $url", GrassBagBridgePlugin.validateExternalOpenUrl(url))
        }

        val blocked = listOf<String?>(
            null,
            "",
            "   ",
            "example.com/no-scheme",
            "://example.com",
            "file:///etc/passwd",
            "content://com.example/provider",
            "intent://scan/#Intent;scheme=zxing;end",
            "javascript:alert(1)",
            "data:text/html,<script>alert(1)</script>",
            "ftp://ftp.example.com/file.bin",
            "mailto:support@example.com",
            "tel:+8613800138000",
            "https://",
            "http://",
            "https:///only-path",
            "http://:8080/no-host",
            "https://?query=only",
            "https://evil.com\\@example.com",
            "https:\\\\example.com",
            "https://example.com\\path",
            "https://example.com/a\r\nb",
            "https://example.com/a\nb",
            "https://example.com/a\u0000b",
            "https://example.com/\u0007bell",
            "https://example.com/\u007Fdel",
            "https://example.com/\u0085nel",
            "\nhttps://example.com",
            "https://example.com\t"
        )
        for (url in blocked) {
            assertNull("Expected URL to be rejected: $url", GrassBagBridgePlugin.validateExternalOpenUrl(url))
        }
    }

    @Test
    fun `normalizeUpgradeAbVersion has no stale fallback default`() {
        assertNull(GrassBagBridgePlugin.normalizeUpgradeAbVersion(null))
        assertNull(GrassBagBridgePlugin.normalizeUpgradeAbVersion(""))
        assertNull(GrassBagBridgePlugin.normalizeUpgradeAbVersion("   "))
        assertEquals("0.3.1", GrassBagBridgePlugin.normalizeUpgradeAbVersion(" 0.3.1 "))
    }

    @Test
    fun `OwnedCloseablesGuard defers FD close until in-flight worker finishes after timeout`() {
        val closeCount = AtomicInteger(0)
        val closedByThread = AtomicReference<String?>(null)
        val entered = CountDownLatch(1)
        val releaseWorker = CountDownLatch(1)
        val workerFinished = CountDownLatch(1)
        val sawClosedDuringTransact = AtomicBoolean(false)

        val closeables = List(3) {
            Closeable {
                closeCount.incrementAndGet()
                closedByThread.compareAndSet(null, Thread.currentThread().name)
            }
        }
        val guard = AdbPrivilegeController.OwnedCloseablesGuard(closeables)
        val pool = Executors.newSingleThreadExecutor { r -> Thread(r, "test-shizuku-worker") }
        try {
            val future = pool.submit {
                if (!guard.claimForUse()) return@submit
                try {
                    entered.countDown()
                    // Simulate blocked Binder.transact() ignoring interruption until server responds.
                    while (!releaseWorker.await(10, TimeUnit.MILLISECONDS)) {
                        // wait for release even after interrupt
                    }
                    sawClosedDuringTransact.set(guard.isClosed() || closeCount.get() > 0)
                } catch (_: InterruptedException) {
                    // Binder.transact() is uninterruptible in kernel; keep waiting until released.
                    while (releaseWorker.count > 0) {
                        try {
                            releaseWorker.await(10, TimeUnit.MILLISECONDS)
                        } catch (_: InterruptedException) {
                            // continue waiting
                        }
                    }
                    sawClosedDuringTransact.set(guard.isClosed() || closeCount.get() > 0)
                } finally {
                    guard.closeAfterUse()
                    workerFinished.countDown()
                }
            }

            assertTrue("Worker should have entered transact", entered.await(2, TimeUnit.SECONDS))

            // Simulate caller timeout & cancellation while worker is still inside Binder.transact().
            var timedOut = false
            try {
                future.get(50, TimeUnit.MILLISECONDS)
            } catch (_: TimeoutException) {
                timedOut = true
                future.cancel(true)
            } finally {
                // Caller must NOT close FDs while worker holds ownership.
                assertFalse(guard.closeIfNeverStarted())
            }
            assertTrue(timedOut)
            assertFalse(guard.isClosed())
            assertEquals(0, closeCount.get())

            // Now let Binder.transact() return; worker's finally block closes every FD exactly once.
            releaseWorker.countDown()
            assertTrue(workerFinished.await(2, TimeUnit.SECONDS))
            assertFalse("FDs were closed while transact was still in flight", sawClosedDuringTransact.get())
            assertTrue(guard.isClosed())
            assertEquals(3, closeCount.get())
            assertEquals("test-shizuku-worker", closedByThread.get())
        } finally {
            releaseWorker.countDown()
            pool.shutdownNow()
        }
    }

    @Test
    fun `OwnedCloseablesGuard closes immediately if worker never started and rejects late claim`() {
        val closeCount = AtomicInteger(0)
        val guard = AdbPrivilegeController.OwnedCloseablesGuard(List(3) { Closeable { closeCount.incrementAndGet() } })

        assertTrue(guard.closeIfNeverStarted())
        assertTrue(guard.isClosed())
        assertEquals(3, closeCount.get())

        // Subsequent calls are idempotent and a late-starting worker cannot claim closed FDs.
        assertFalse(guard.closeIfNeverStarted())
        assertFalse(guard.claimForUse())
        guard.closeAfterUse()
        assertEquals(3, closeCount.get())
    }
}
