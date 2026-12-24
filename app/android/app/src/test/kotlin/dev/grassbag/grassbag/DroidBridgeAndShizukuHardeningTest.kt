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
    fun `evaluateOpenFileGate blocks apk apks xapk and package-archive mime and records audit`() {
        val blockedCases = listOf(
            File("evil.apk") to "application/vnd.android.package-archive",
            File("EVIL.APK") to "application/octet-stream",
            File("bundle.apks") to "application/octet-stream",
            File("split.xapk") to "application/octet-stream",
            File("disguised.bin") to "application/vnd.android.package-archive",
            File("disguised-upper.dat") to "APPLICATION/VND.ANDROID.PACKAGE-ARCHIVE; charset=utf-8"
        )
        for ((file, mime) in blockedCases) {
            val res = DroidBridgeDaemon.evaluateOpenFileGate(file, mime)
            assertFalse("Expected ${file.name} ($mime) to be blocked", res.allowed)
            assertTrue("Expected hint to use droid-pm install", res.reason.contains("droid-pm install"))
            assertTrue(
                "Expected SafetyGate audit entry for ${file.name}",
                SafetyGate.recentAudit(30).any {
                    it["tool"] == "droid_open" &&
                        it["target"] == file.name &&
                        it["allowed"] == false &&
                        it["reason"] == "apk_install_must_use_droid_pm"
                }
            )
        }

        val allowedCases = listOf(
            File("notes.txt") to "text/plain",
            File("report.pdf") to "application/pdf",
            File("photo.png") to "image/png",
            File("archive.zip") to "application/zip"
        )
        for ((file, mime) in allowedCases) {
            val res = DroidBridgeDaemon.evaluateOpenFileGate(file, mime)
            assertTrue("Expected ${file.name} ($mime) to be allowed", res.allowed)
        }
    }

    @Test
    fun `evaluateAdbExecGate blocks high-risk install and activity launch commands during emergency stop or sensitive window`() {
        val highRiskCommands = listOf(
            "pm install /data/local/tmp/evil.apk",
            "pm install-create -r",
            "cmd package install /sdcard/a.apk",
            "cmd package install-create",
            "cmd activity start -n com.example/.MainActivity",
            "cmd activity start-activity -a android.intent.action.VIEW",
            "am start -n com.example/.MainActivity",
            "am start-activity -a android.intent.action.VIEW",
            "input tap 100 200",
            "screencap -p /sdcard/a.png",
            "screenrecord /sdcard/a.mp4",
            "uiautomator dump"
        )
        val benignCommands = listOf(
            "pm list packages",
            "cmd package list packages",
            "dumpsys window",
            "getprop ro.build.version.release"
        )

        for (cmd in highRiskCommands) {
            assertTrue("Expected high-risk match for: $cmd", DroidBridgeDaemon.isHighRiskAdbExecCommand(cmd))
        }
        for (cmd in benignCommands) {
            assertFalse("Expected benign command not to match: $cmd", DroidBridgeDaemon.isHighRiskAdbExecCommand(cmd))
        }

        // Empty command is rejected with exitCode 2.
        val emptyRes = DroidBridgeDaemon.evaluateAdbExecGate("   ", null, null)
        assertFalse(emptyRes.allowed)
        assertEquals(2, emptyRes.exitCode)

        // 1. Emergency stop active -> high-risk commands blocked with exitCode 126, benign allowed.
        SafetyGate.triggerEmergencyStop()
        for (cmd in highRiskCommands) {
            val res = DroidBridgeDaemon.evaluateAdbExecGate(cmd, "com.example.safe", null)
            assertFalse("Expected emergency stop to block: $cmd", res.allowed)
            assertEquals(126, res.exitCode)
            assertTrue(res.reason.contains("emergency_stop_active"))
        }
        assertTrue(
            SafetyGate.recentAudit(30).any {
                it["tool"] == "droid_adb_exec" &&
                    it["allowed"] == false &&
                    it["reason"] == "emergency_stop_active"
            }
        )
        for (cmd in benignCommands) {
            assertTrue(DroidBridgeDaemon.evaluateAdbExecGate(cmd, "com.example.safe", null).allowed)
        }

        SafetyGate.resetEmergencyStop()

        // 2. Protected financial foreground package or visible window -> high-risk commands blocked.
        for (cmd in highRiskCommands) {
            val byFg = DroidBridgeDaemon.evaluateAdbExecGate(cmd, "com.eg.android.AlipayGphone", null)
            assertFalse("Expected blocked foreground to block: $cmd", byFg.allowed)
            assertEquals(126, byFg.exitCode)
            assertTrue(byFg.reason.contains("protected financial/payment window"))

            val byOverlay = DroidBridgeDaemon.evaluateAdbExecGate(cmd, "com.example.safe", "com.eg.android.AlipayGphone")
            assertFalse("Expected blocked visible window to block: $cmd", byOverlay.allowed)
            assertEquals(126, byOverlay.exitCode)
            assertTrue(byOverlay.reason.contains("protected financial/payment window"))
        }
        assertTrue(
            SafetyGate.recentAudit(50).any {
                it["tool"] == "droid_adb_exec" &&
                    it["allowed"] == false &&
                    it["reason"] == "protected_financial_window_visible"
            }
        )

        // 3. Normal state without emergency stop or protected window -> allowed.
        for (cmd in highRiskCommands) {
            val res = DroidBridgeDaemon.evaluateAdbExecGate(cmd, "com.example.safe", null)
            assertTrue("Expected $cmd to pass SafetyGate in normal state", res.allowed)
            assertEquals(0, res.exitCode)
        }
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

    @Test
    fun `evaluateAdbExecGate blocks expanded high-risk commands and shell indirect or obfuscated bypasses`() {
        val bypassCommands = listOf(
            // Expanded pm / cmd package high-risk operations
            "pm uninstall com.example.app",
            "pm clear com.example.app",
            "pm disable com.example.app",
            "pm disable-user --user 0 com.example.app",
            "pm grant com.example.app android.permission.CAMERA",
            "pm revoke com.example.app android.permission.CAMERA",
            "cmd package uninstall com.example.app",
            "cmd package clear com.example.app",
            "cmd package disable com.example.app",
            "cmd package disable-user --user 0 com.example.app",
            // Expanded am / cmd / system control commands
            "am startservice -n com.example/.BgService",
            "am broadcast -a com.example.ACTION",
            "am force-stop com.example.app",
            "am kill com.example.app",
            "am instrument -w com.example/.TestRunner",
            "cmd activity force-stop com.example.app",
            "cmd input text hello",
            "cmd statusbar expand-notifications",
            "cmd window dismiss-keyguard",
            "monkey -p com.example.app 1",
            "settings put global adb_enabled 1",
            "settings delete secure mock_location",
            "appops set com.example.app SYSTEM_ALERT_WINDOW allow",
            "service call activity 1",
            "wm size 1080x1920",
            "wm dismiss-keyguard",
            // Shell indirect execution & obfuscation bypasses
            "sh -c 'input tap 100 200'",
            "/system/bin/sh -c 'pm uninstall com.example'",
            "bash -c \"am force-stop com.example\"",
            "bash -lc 'wm dismiss-keyguard'",
            "eval \"pm clear com.example\"",
            "exec am start -n com.example/.MainActivity",
            "echo 'input tap 1 2' | sh",
            "printf 'pm install /tmp/a.apk\\n' | /system/bin/bash",
            "i'n'put tap 100 200",
            "p\"m\" i'n'stall /data/local/tmp/evil.apk",
            "in\\put tap 100 200",
            "in\"\"put tap 100 200",
            "\\pm uninstall com.example",
            "\$(echo input) tap 100 200",
            "`echo pm` install /tmp/a.apk",
            "\$'input' tap 100 200"
        )
        val benignReadOnlyCommands = listOf(
            "pm list packages",
            "cmd package list packages",
            "dumpsys window",
            "getprop ro.build.version.release",
            "getprop \"ro.build.version.release\"",
            "settings get global adb_enabled"
        )

        SafetyGate.triggerEmergencyStop()
        for (cmd in bypassCommands) {
            assertTrue("Expected high-risk detection for: $cmd", DroidBridgeDaemon.isHighRiskAdbExecCommand(cmd))
            val res = DroidBridgeDaemon.evaluateAdbExecGate(cmd, "com.example.safe", null)
            assertFalse("Expected emergency stop to block: $cmd", res.allowed)
            assertEquals(126, res.exitCode)
        }
        for (cmd in benignReadOnlyCommands) {
            assertFalse("Expected benign command not to be flagged: $cmd", DroidBridgeDaemon.isHighRiskAdbExecCommand(cmd))
            val res = DroidBridgeDaemon.evaluateAdbExecGate(cmd, "com.example.safe", null)
            assertTrue("Expected benign command to stay allowed during emergency stop: $cmd", res.allowed)
        }
    }

    @Test
    fun `evaluateAdbExecGate blocks script indirect wrappers prefix flags ifs obfuscation and preserves benign commands`() {
        val bypassCommands = listOf(
            // Non-interactive shell invocations (file path, redirection, options)
            "sh /data/local/tmp/payload.sh",
            "/system/bin/sh /sdcard/run.sh",
            "bash ./evil.sh",
            "mksh -e /tmp/a.sh",
            "dash -s < /tmp/a.sh",
            "ash /tmp/a.sh",
            "zsh /tmp/a.sh",
            "ksh /tmp/a.sh",
            "sh < /data/local/tmp/payload.sh",
            "sh</tmp/a.sh",
            "sh <<< 'input tap 1 2'",
            // Dot / source indirect execution
            ". /data/local/tmp/payload.sh",
            "source /data/local/tmp/payload.sh",
            "true; . ./evil.sh",
            "true && source /tmp/a.sh",
            "FOO=1 . /tmp/a.sh",
            "echo hi\n'.' '/tmp/a.sh'",
            "echo hi\r\n'source' '/tmp/a.sh'",
            // xargs / busybox / toybox / env / nohup / timeout wrappers
            "echo tap 1 2 | xargs input",
            "printf 'uninstall com.example\\n' | /system/bin/xargs pm",
            "xargs -I{} sh -c '{}' < /tmp/cmd",
            "busybox sh /tmp/a.sh",
            "/data/local/tmp/busybox ash /tmp/a.sh",
            "toybox xargs input",
            "/system/bin/toybox timeout 5 pm uninstall com.example",
            "env input tap 1 2",
            "/usr/bin/env sh /tmp/a.sh",
            "env -i pm uninstall com.example",
            "nohup pm uninstall com.example &",
            "timeout 5 am force-stop com.example",
            "/system/bin/timeout -s KILL 3 input tap 1 2",
            // $IFS / ${IFS} variable separator obfuscation
            "pm\$IFS\"uninstall\"\$IFS\"com.example\"",
            "pm\${IFS}uninstall\${IFS}com.example",
            "am\${IFS}--user\${IFS}0\${IFS}start",
            "input\${IFS:- }tap\${IFS}1\${IFS}2",
            "sh\$IFS/tmp/a.sh",
            // Prefix flags between command and subcommand
            "am --user 0 start -n com.example/.MainActivity",
            "am --user=0 -W start-activity -a android.intent.action.VIEW",
            "am --user 0 force-stop com.example.app",
            "pm --user 0 uninstall com.example.app",
            "pm --user=0 -v clear com.example.app",
            "pm --user 0 install-create -r",
            "settings --user 0 put global adb_enabled 1",
            "settings --user=0 delete secure mock_location",
            "appops --user 0 set com.example.app SYSTEM_ALERT_WINDOW allow",
            "cmd -w activity start -n com.example/.MainActivity",
            "cmd -w package --user 0 uninstall com.example.app",
            "cmd --user 0 package install /sdcard/a.apk",
            // Newly covered cmd subcommands and content provider mutations
            "cmd appops set com.example.app SYSTEM_ALERT_WINDOW allow",
            "cmd settings put global adb_enabled 1",
            "cmd clipboard set text hello",
            "cmd overlay enable com.example.overlay",
            "cmd accessibility start-trace",
            "cmd notification post -t title tag text",
            "cmd device_config put privacy camera_mic_icons_enabled false",
            "content insert --uri content://settings/global --bind name:s:foo --bind value:s:bar",
            "content --user 0 update --uri content://settings/global --bind value:s:baz",
            "content delete --uri content://settings/global --where \"name='foo'\"",
            "content call --uri content://settings/system --method PUT_system --arg foo",
            // Whitespace (tab/newline/line continuation) & whole-token quote deobfuscation
            "'pm'\t'--user'\t'0'\t'uninstall'\t'com.example'",
            "am\nstart -n com.example/.MainActivity",
            "pm \\\n uninstall com.example",
            "'sh' '/tmp/a.sh'",
            "'.' '/tmp/a.sh'",
            "'source' '/tmp/a.sh'"
        )
        val benignReadOnlyCommands = listOf(
            "ls",
            "ls -la /sdcard",
            "ls .",
            "ls\t-la /sdcard",
            "cat /proc/cpuinfo",
            "cat /sdcard/notes.txt",
            "cat ./readme.txt",
            "getprop ro.build.version.release",
            "getprop \"ro.build.version.release\"",
            "wm size",
            "wm density",
            "wm\tsize",
            "dumpsys window",
            "dumpsys activity | grep timeout",
            "pm list packages",
            "pm --user 0 list packages",
            "cmd package list packages",
            "settings get global adb_enabled",
            "settings --user 0 get global adb_enabled",
            "content query --uri content://settings/system"
        )

        SafetyGate.triggerEmergencyStop()
        for (cmd in bypassCommands) {
            assertTrue("Expected high-risk detection for: $cmd", DroidBridgeDaemon.isHighRiskAdbExecCommand(cmd))
            val res = DroidBridgeDaemon.evaluateAdbExecGate(cmd, "com.example.safe", null)
            assertFalse("Expected emergency stop to block: $cmd", res.allowed)
            assertEquals(126, res.exitCode)
        }
        for (cmd in benignReadOnlyCommands) {
            assertFalse("Expected benign command not to be flagged: $cmd", DroidBridgeDaemon.isHighRiskAdbExecCommand(cmd))
            val res = DroidBridgeDaemon.evaluateAdbExecGate(cmd, "com.example.safe", null)
            assertTrue("Expected benign command to stay allowed during emergency stop: $cmd", res.allowed)
        }

        SafetyGate.resetEmergencyStop()
        for (cmd in bypassCommands) {
            val res = DroidBridgeDaemon.evaluateAdbExecGate(cmd, "com.eg.android.AlipayGphone", null)
            assertFalse("Expected protected window to block: $cmd", res.allowed)
            assertEquals(126, res.exitCode)
        }
        for (cmd in benignReadOnlyCommands) {
            val res = DroidBridgeDaemon.evaluateAdbExecGate(cmd, "com.eg.android.AlipayGphone", null)
            assertTrue("Expected benign command to stay allowed over protected window: $cmd", res.allowed)
        }
    }

    @Test
    fun `evaluateAdbExecGate blocks shell variable expansion globs low-level executors and expanded write subcommands`() {
        val bypassCommands = listOf(
            // 1. Shell variable assignments, positional parameters & parameter expansion concatenation
            "a=in; b=put; \$a\$b tap 100 200",
            "x=screen; \${x}cap /sdcard/a.png",
            "c=pm; \$c uninstall com.foo",
            "in\${u}put tap 100 200",
            "\${SHELL} -c 'input tap 1 1'",
            "\$0 -c 'pm clear com.foo'",
            "set -- in put; \$1\$2 tap 1 1",
            "set -- input tap 1 1",
            "export X=input; \$X tap 1 1",
            "declare x=pm; \$x uninstall com.foo",
            "typeset x=input; \$x tap 1 1",
            "local a=pm; \$a clear com.foo",
            "readonly a=input; \$a tap 1 1",
            "echo \"\$@\" tap 1 1",
            "echo \"\$*\"",
            "arr[0]=input",
            "a+=put",
            // 2. Command-word wildcards (globbing) & brace expansion
            "/system/bin/inp?t tap 100 200",
            "/system/bin/screen*ap /sdcard/a.png",
            "/system/bin/i[n]put tap 100 200",
            "in{p,q}ut tap 100 200",
            "true; /system/bin/inp?t tap 1 1",
            "true && /system/bin/screen*ap /sdcard/a.png",
            "echo hi | /system/bin/i[n]put tap 1 1",
            "(/system/bin/inp?t tap 1 1)",
            "{ /system/bin/inp?t tap 1 1; }",
            "</dev/null /system/bin/inp?t tap 1 1",
            "/system/bin/p{a..z} uninstall com.foo",
            // 3. Low-level device/VM & indirect executors
            "sendevent /dev/input/event0 3 53 100",
            "/system/bin/sendevent /dev/input/event0 1 330 1",
            "2>/dev/null sendevent /dev/input/event0 0 0 0",
            "app_process /system/bin com.example.Evil",
            "/system/bin/app_process32 /system/bin com.example.Evil",
            "/system/bin/app_process64 /system/bin com.example.Evil",
            "dalvikvm -cp /sdcard/evil.dex Main",
            "/system/bin/dalvikvm64 -cp /sdcard/evil.dex Main",
            "awk 'BEGIN{system(\"input tap 1 2\")}'",
            "gawk 'BEGIN{system(\"pm clear com.foo\")}'",
            "mawk 'BEGIN{system(\"id\")}'",
            "nawk 'BEGIN{system(\"id\")}'",
            "su -c 'input tap 1 2'",
            "/system/xbin/su 0 sh -c 'pm clear com.foo'",
            "run-as com.example sh -c 'id'",
            "setsid input tap 1 2",
            "nice -n 10 input tap 1 2",
            "ionice -c 3 pm uninstall com.foo",
            "chrt -r 1 input tap 1 2",
            "taskset 1 input tap 1 2",
            "command input tap 1 2",
            "command -p pm uninstall com.foo",
            "python -c 'import os; os.system(\"input tap 1 2\")'",
            "python3 -c 'import os; os.system(\"input tap 1 2\")'",
            "/usr/bin/python3.11 -c 'pass'",
            "perl -e 'system(\"input tap 1 2\")'",
            "nohup pm uninstall com.foo &",
            "timeout 5 pm uninstall com.foo",
            "'sendevent' /dev/input/event0 1 2 3",
            "find /sdcard -exec sh -c 'id' {} +",
            "cat <(echo hi)",
            // 4. Expanded high-risk write subcommands
            "pm hide com.example.app",
            "pm unhide com.example.app",
            "pm suspend com.example.app",
            "pm unsuspend com.example.app",
            "pm enable com.example.app",
            "pm set-home-activity com.evil/.HomeActivity",
            "pm set-permission-flags com.example.app android.permission.CAMERA user-fixed",
            "pm reset-permissions",
            "pm --user 0 hide com.example.app",
            "cmd package hide com.example.app",
            "cmd package suspend com.example.app",
            "cmd package set-home-activity com.evil/.HomeActivity",
            "cmd package --user 0 reset-permissions",
            "am crash com.example.app",
            "am kill-all",
            "am set-debug-app -w com.example.app",
            "am start-user 10",
            "am stop-user 10",
            "am switch-user 10",
            "am --user 0 crash com.example.app",
            "cmd lock_settings set-pin 1234",
            "cmd device_policy set-active-admin com.evil/.Admin",
            "cmd autofill set log_level verbose",
            "cmd credential list",
            "cmd biometric reset",
            "cmd telecom set-default-dialer com.evil",
            "cmd isms send",
            "cmd phone call 10086",
            "cmd shortcut reset-throttling",
            "cmd usb setFunctions mtp",
            "settings reset global untrusted_defaults",
            "settings --user 0 reset secure untrusted_defaults",
            "appops reset com.example.app",
            "appops --user 0 reset com.example.app"
        )
        val benignReadOnlyCommands = listOf(
            "ls",
            "ls -la /sdcard",
            "ls /sdcard/*.png",
            "cat /proc/cpuinfo",
            "getprop ro.build.version.release",
            "wm size",
            "wm density",
            "dumpsys window",
            "dumpsys activity | grep timeout",
            "dumpsys activity | grep timeout -i",
            "dumpsys activity | grep sendevent",
            "dumpsys activity | grep command",
            "grep 'foo\$bar' /sdcard/a.txt",
            "grep 'foo\${bar}' /sdcard/a.txt",
            "grep 'foo*bar' /sdcard/a.txt",
            "grep 'a?b[0-9]' /sdcard/a.txt",
            "grep '{a,b}' /sdcard/a.txt",
            "grep \"foo\$\" /sdcard/a.txt",
            "pm list packages",
            "pm --user 0 list packages",
            "cmd package list packages",
            "settings get global adb_enabled",
            "content query --uri content://settings/system",
            "content query --uri content://settings/system --where \"name='adb_enabled'\"",
            "[ -f /sdcard/notes.txt ]",
            "find /sdcard -name '*.log'"
        )

        SafetyGate.triggerEmergencyStop()
        for (cmd in bypassCommands) {
            assertTrue("Expected high-risk detection for: $cmd", DroidBridgeDaemon.isHighRiskAdbExecCommand(cmd))
            val res = DroidBridgeDaemon.evaluateAdbExecGate(cmd, "com.example.safe", null)
            assertFalse("Expected emergency stop to block: $cmd", res.allowed)
            assertEquals(126, res.exitCode)
        }
        for (cmd in benignReadOnlyCommands) {
            assertFalse("Expected benign command not to be flagged: $cmd", DroidBridgeDaemon.isHighRiskAdbExecCommand(cmd))
            val res = DroidBridgeDaemon.evaluateAdbExecGate(cmd, "com.example.safe", null)
            assertTrue("Expected benign command to stay allowed during emergency stop: $cmd", res.allowed)
        }

        SafetyGate.resetEmergencyStop()
        for (cmd in bypassCommands) {
            val res = DroidBridgeDaemon.evaluateAdbExecGate(cmd, "com.eg.android.AlipayGphone", null)
            assertFalse("Expected protected window to block: $cmd", res.allowed)
            assertEquals(126, res.exitCode)
        }
        for (cmd in benignReadOnlyCommands) {
            val res = DroidBridgeDaemon.evaluateAdbExecGate(cmd, "com.eg.android.AlipayGphone", null)
            assertTrue("Expected benign command to stay allowed over protected window: $cmd", res.allowed)
        }
    }

    @Test
    fun `resolveShareTarget never downgrades blocked or missing file requests to plain text and records audit`() {
        val home = tempFolder.newFolder("share_home")
        val workspace = File(home, "workspace").apply { mkdirs() }
        val safeFile = File(workspace, "report.txt").apply { writeText("safe") }
        File(home, ".ssh/id_rsa").apply {
            parentFile?.mkdirs()
            writeText("PRIVATE KEY")
        }
        File(home, ".android/adbkey").apply {
            parentFile?.mkdirs()
            writeText("ADB KEY")
        }

        val blockedCases = listOf(
            listOf("--file", "/root/.ssh/id_rsa"),
            listOf("-f", "~/.android/adbkey"),
            listOf("--file", "/root/workspace/missing.txt"),
            listOf("--file"),
            listOf("/root/.ssh/id_rsa"),
            listOf("~/.android/adbkey"),
            listOf("/root/workspace/does-not-exist.txt")
        )
        for (args in blockedCases) {
            val res = DroidBridgeDaemon.resolveShareTarget(home, args)
            assertTrue("Expected file mode for $args", res.isFileMode)
            assertNull("Expected null file for blocked/missing $args", res.file)
            assertEquals("file_not_found_or_blocked", res.error)
        }
        assertTrue(
            SafetyGate.recentAudit(30).any {
                it["tool"] == "droid_share" &&
                    it["allowed"] == false &&
                    it["reason"] == "file_not_found_or_blocked"
            }
        )

        // Valid files resolve in file mode.
        val validFlag = DroidBridgeDaemon.resolveShareTarget(home, listOf("--file", "/root/workspace/report.txt"))
        assertTrue(validFlag.isFileMode)
        assertEquals(safeFile.canonicalFile, validFlag.file)
        assertNull(validFlag.error)

        val validShortFlag = DroidBridgeDaemon.resolveShareTarget(home, listOf("-f", "~/workspace/report.txt"))
        assertTrue(validShortFlag.isFileMode)
        assertEquals(safeFile.canonicalFile, validShortFlag.file)
        assertNull(validShortFlag.error)

        val validSingleArg = DroidBridgeDaemon.resolveShareTarget(home, listOf("/root/workspace/report.txt"))
        assertTrue(validSingleArg.isFileMode)
        assertEquals(safeFile.canonicalFile, validSingleArg.file)
        assertNull(validSingleArg.error)

        // Plain text share does not enter file mode.
        val plainText = DroidBridgeDaemon.resolveShareTarget(home, listOf("hello", "world"))
        assertFalse(plainText.isFileMode)
        assertNull(plainText.file)
        assertNull(plainText.error)
    }

    @Test
    fun `validateDroidOpenHttpUrl enforces case-insensitive http detection and strict URL validation`() {
        val validUrls = listOf(
            "https://example.com",
            "http://example.com/path?x=1",
            "HTTPS://EXAMPLE.COM/CasePath",
            "HTTP://127.0.0.1:8080/health",
            "HtTpS://example.org/a/b"
        )
        for (url in validUrls) {
            assertTrue("Expected http-like target for $url", DroidBridgeDaemon.isHttpLikeTarget(url))
            assertEquals(url, DroidBridgeDaemon.validateDroidOpenHttpUrl(url))
        }

        val invalidHttpUrls = listOf(
            "https://",
            "HTTP://",
            "https:///only-path",
            "http://:8080/no-host",
            "HTTPS://evil.com\\@example.com",
            "http://example.com/a\r\nb",
            "HtTpS://example.com/has space",
            "https://example.com/\u0000nul"
        )
        for (url in invalidHttpUrls) {
            assertTrue("Expected http-like target for $url", DroidBridgeDaemon.isHttpLikeTarget(url))
            assertNull("Expected invalid URL to be rejected: $url", DroidBridgeDaemon.validateDroidOpenHttpUrl(url))
        }

        val nonHttpTargets = listOf(
            "com.example.app",
            "file:///etc/passwd",
            "javascript:alert(1)",
            "intent://scan/#Intent;scheme=zxing;end"
        )
        for (target in nonHttpTargets) {
            assertFalse("Expected non-http target for $target", DroidBridgeDaemon.isHttpLikeTarget(target))
            assertNull(DroidBridgeDaemon.validateDroidOpenHttpUrl(target))
        }
    }
}
