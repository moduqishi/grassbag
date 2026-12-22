package dev.grassbag.grassbag

import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.nio.file.Files
import java.nio.file.LinkOption
import java.util.concurrent.atomic.AtomicInteger

class BridgePluginAndServiceHardeningR48Test {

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

    // -------------------------------------------------------------------------
    // Defect 1: adb.execShell SafetyGate enforcement
    // -------------------------------------------------------------------------

    @Test
    fun `executeGatedAdbShell blocks high-risk commands when emergency stop is active and audits`() {
        val execCalls = AtomicInteger(0)
        SafetyGate.triggerEmergencyStop()

        val highRiskCommands = listOf(
            "screencap -p /sdcard/out.png",
            "uiautomator dump /dev/tty",
            "input tap 540 960",
            "pm install /data/local/tmp/evil.apk",
            "sh -c 'input keyevent 4'",
        )
        for (cmd in highRiskCommands) {
            val res = GrassBagBridgePlugin.executeGatedAdbShell(
                command = cmd,
                timeoutMs = 10_000L,
                foregroundPackage = "com.example.safe",
                blockedVisibleWindow = null,
            ) { _, _ ->
                execCalls.incrementAndGet()
                AdbPrivilegeController.ShellExecResult(true, 0, "ok", "", "shizuku", null)
            }
            assertEquals("Expected blocked ok=false for $cmd", false, res["ok"])
            assertEquals("Expected exitCode=126 for $cmd", 126, res["exitCode"])
            assertEquals("", res["stdout"])
            assertTrue(
                "Expected emergency_stop_active stderr for $cmd",
                res["stderr"].toString().contains("emergency_stop_active")
            )
            assertEquals(res["stderr"], res["error"])
        }
        assertEquals("Executor must never run when emergency stop blocks command", 0, execCalls.get())
        assertTrue(
            SafetyGate.recentAudit(20).any {
                it["tool"] == "droid_adb_exec" &&
                    it["allowed"] == false &&
                    it["reason"] == "emergency_stop_active"
            }
        )
    }

    @Test
    fun `executeGatedAdbShell blocks high-risk commands over protected financial or visible blocked window`() {
        val execCalls = AtomicInteger(0)

        // 1. Protected financial foreground package
        val fgBlocked = GrassBagBridgePlugin.executeGatedAdbShell(
            command = "screencap -p",
            timeoutMs = 15_000L,
            foregroundPackage = "com.eg.android.AlipayGphone",
            blockedVisibleWindow = null,
        ) { _, _ ->
            execCalls.incrementAndGet()
            AdbPrivilegeController.ShellExecResult(true, 0, "leaked", "", "shizuku", null)
        }
        assertEquals(false, fgBlocked["ok"])
        assertEquals(126, fgBlocked["exitCode"])
        assertEquals("", fgBlocked["stdout"])
        assertTrue(fgBlocked["error"].toString().contains("protected financial/payment window"))
        assertEquals(fgBlocked["error"], fgBlocked["stderr"])

        // 2. Non-sensitive foreground, but protected banking/payment window visible in split-screen/overlay
        val winBlocked = GrassBagBridgePlugin.executeGatedAdbShell(
            command = "input text secret123",
            timeoutMs = 15_000L,
            foregroundPackage = "com.example.notes",
            blockedVisibleWindow = "com.icbc",
        ) { _, _ ->
            execCalls.incrementAndGet()
            AdbPrivilegeController.ShellExecResult(true, 0, "leaked", "", "wireless_adb", null)
        }
        assertEquals(false, winBlocked["ok"])
        assertEquals(126, winBlocked["exitCode"])
        assertEquals("", winBlocked["stdout"])
        assertTrue(winBlocked["error"].toString().contains("protected financial/payment window"))
        assertEquals(0, execCalls.get())
        assertTrue(
            SafetyGate.recentAudit(20).any {
                it["tool"] == "droid_adb_exec" &&
                    it["allowed"] == false &&
                    it["reason"] == "protected_financial_window_visible"
            }
        )

        // 3. Blank command rejected before touching privileged executor
        val blankRes = GrassBagBridgePlugin.executeGatedAdbShell(
            command = "   ",
            timeoutMs = 15_000L,
            foregroundPackage = "com.example.notes",
            blockedVisibleWindow = null,
        ) { _, _ ->
            execCalls.incrementAndGet()
            AdbPrivilegeController.ShellExecResult(true, 0, "", "", "shizuku", null)
        }
        assertEquals(false, blankRes["ok"])
        assertEquals(2, blankRes["exitCode"])
        assertEquals(0, execCalls.get())
    }

    @Test
    fun `executeGatedAdbShell allows benign read-only commands and permitted non-sensitive actions`() {
        val execCalls = AtomicInteger(0)
        var capturedCmd: String? = null
        var capturedTimeout: Long? = null

        // Benign read-only command remains allowed even under emergency stop or protected foreground.
        SafetyGate.triggerEmergencyStop()
        val benignRes = GrassBagBridgePlugin.executeGatedAdbShell(
            command = "getprop ro.build.version.release",
            timeoutMs = 12_345L,
            foregroundPackage = "com.eg.android.AlipayGphone",
            blockedVisibleWindow = "com.icbc",
        ) { cmd, timeout ->
            execCalls.incrementAndGet()
            capturedCmd = cmd
            capturedTimeout = timeout
            AdbPrivilegeController.ShellExecResult(
                ok = true,
                exitCode = 0,
                stdout = "15\n",
                stderr = "",
                channel = "shizuku",
                error = null,
            )
        }
        assertEquals(true, benignRes["ok"])
        assertEquals(0, benignRes["exitCode"])
        assertEquals("15\n", benignRes["stdout"])
        assertEquals("", benignRes["stderr"])
        assertEquals("shizuku", benignRes["channel"])
        assertNull(benignRes["error"])
        assertEquals(1, execCalls.get())
        assertEquals("getprop ro.build.version.release", capturedCmd)
        assertEquals(12_345L, capturedTimeout)

        // High-risk command allowed when emergency stop is off and foreground/windows are non-sensitive.
        SafetyGate.resetEmergencyStop()
        val normalRes = GrassBagBridgePlugin.executeGatedAdbShell(
            command = "input tap 200 400",
            timeoutMs = 20_000L,
            foregroundPackage = "com.example.safe",
            blockedVisibleWindow = null,
        ) { _, _ ->
            execCalls.incrementAndGet()
            AdbPrivilegeController.ShellExecResult(
                ok = true,
                exitCode = 0,
                stdout = "",
                stderr = "",
                channel = "wireless_adb",
                error = null,
            )
        }
        assertEquals(true, normalRes["ok"])
        assertEquals(0, normalRes["exitCode"])
        assertEquals("wireless_adb", normalRes["channel"])
        assertEquals(2, execCalls.get())
    }

    // -------------------------------------------------------------------------
    // Defect 2: Bridge file path validation, dangling symlink blocking, atomic writes, 64 MiB cap
    // -------------------------------------------------------------------------

    @Test
    fun `resolveSafeDirectChildFile blocks traversal symlinks dangling symlinks and symlinked base`() {
        val sandbox = tempFolder.newFolder("path_validation")
        val baseDir = File(sandbox, "base").apply { mkdirs() }
        val outsideDir = File(sandbox, "outside").apply { mkdirs() }
        val outsideExisting = File(outsideDir, "secret.txt").apply { writeText("SECRET") }
        val outsideMissing = File(outsideDir, "new_pwned.txt")

        val liveLink = File(baseDir, "live.txt")
        val danglingLink = File(baseDir, "dangling.txt")
        val nestedDir = File(baseDir, "subdir").apply { mkdirs() }
        Files.createSymbolicLink(liveLink.toPath(), outsideExisting.toPath())
        Files.createSymbolicLink(danglingLink.toPath(), outsideMissing.toPath())

        // Traversal / malformed names rejected
        assertNull(GrassBagBridgePlugin.resolveSafeDirectChildFile(baseDir, "../secret.txt"))
        assertNull(GrassBagBridgePlugin.resolveSafeDirectChildFile(baseDir, ".."))
        assertNull(GrassBagBridgePlugin.resolveSafeDirectChildFile(baseDir, "."))
        assertNull(GrassBagBridgePlugin.resolveSafeDirectChildFile(baseDir, "a/b.txt"))
        assertNull(GrassBagBridgePlugin.resolveSafeDirectChildFile(baseDir, "a\\b.txt"))
        assertNull(GrassBagBridgePlugin.resolveSafeDirectChildFile(baseDir, "bad\u0000name.txt"))
        assertNull(GrassBagBridgePlugin.resolveSafeDirectChildFile(baseDir, ""))

        // Live symlink, dangling symlink, and directory rejected
        assertNull(GrassBagBridgePlugin.resolveSafeDirectChildFile(baseDir, "live.txt"))
        assertNull(GrassBagBridgePlugin.resolveSafeDirectChildFile(baseDir, "dangling.txt"))
        assertNull(GrassBagBridgePlugin.resolveSafeDirectChildFile(baseDir, "subdir"))
        assertTrue(nestedDir.isDirectory)

        // Symlinked baseDir rejected
        val symlinkBase = File(sandbox, "base_link")
        Files.createSymbolicLink(symlinkBase.toPath(), outsideDir.toPath())
        assertNull(GrassBagBridgePlugin.resolveSafeDirectChildFile(symlinkBase, "safe.txt"))

        // Ordinary child file accepted
        val safeTarget = GrassBagBridgePlugin.resolveSafeDirectChildFile(baseDir, "safe.txt")
        assertNotNull(safeTarget)
        assertEquals(baseDir.canonicalFile, safeTarget!!.parentFile)
        assertEquals("safe.txt", safeTarget.name)
    }

    @Test
    fun `storage json cache blocks live symlinks dangling symlinks and symlinked gb_cache without writing outside`() {
        val sandbox = tempFolder.newFolder("json_cache_sandbox")
        val filesDir = File(sandbox, "files").apply { mkdirs() }
        val gbCache = File(filesDir, "gb_cache").apply { mkdirs() }
        val outsideDir = File(sandbox, "outside").apply { mkdirs() }
        val outsideSecret = File(outsideDir, "secret.json").apply { writeText("""{"secret":true}""") }
        val outsideNew = File(outsideDir, "created_via_dangling.json")

        // Normal lifecycle: write -> read -> atomic update -> delete -> read null
        assertTrue(GrassBagBridgePlugin.writeSafeJsonCache(filesDir, "state.json", """{"v":1}"""))
        assertEquals("""{"v":1}""", GrassBagBridgePlugin.readSafeJsonCache(filesDir, "state.json"))
        assertTrue(GrassBagBridgePlugin.writeSafeJsonCache(filesDir, "state.json", """{"v":2}"""))
        assertEquals("""{"v":2}""", GrassBagBridgePlugin.readSafeJsonCache(filesDir, "state.json"))
        assertTrue(GrassBagBridgePlugin.deleteSafeJsonCache(filesDir, "state.json"))
        assertNull(GrassBagBridgePlugin.readSafeJsonCache(filesDir, "state.json"))

        // Live symlink in gb_cache: read/write/delete all refused, external secret untouched
        val liveLink = File(gbCache, "live.json")
        Files.createSymbolicLink(liveLink.toPath(), outsideSecret.toPath())
        assertNull(GrassBagBridgePlugin.readSafeJsonCache(filesDir, "live.json"))
        assertFalse(GrassBagBridgePlugin.writeSafeJsonCache(filesDir, "live.json", """{"pwned":true}"""))
        assertEquals("""{"secret":true}""", outsideSecret.readText())
        assertFalse(GrassBagBridgePlugin.deleteSafeJsonCache(filesDir, "live.json"))
        assertTrue(outsideSecret.exists())
        assertTrue(Files.isSymbolicLink(liveLink.toPath()))

        // Dangling symlink in gb_cache: read/write/delete all refused, external file never created
        val danglingLink = File(gbCache, "dangling.json")
        Files.createSymbolicLink(danglingLink.toPath(), outsideNew.toPath())
        assertNull(GrassBagBridgePlugin.readSafeJsonCache(filesDir, "dangling.json"))
        assertFalse(GrassBagBridgePlugin.writeSafeJsonCache(filesDir, "dangling.json", """{"pwned":true}"""))
        assertFalse(outsideNew.exists())
        assertFalse(GrassBagBridgePlugin.deleteSafeJsonCache(filesDir, "dangling.json"))
        assertTrue(Files.isSymbolicLink(danglingLink.toPath()))

        // Parent traversal / invalid names rejected
        assertFalse(GrassBagBridgePlugin.writeSafeJsonCache(filesDir, "../escape.json", "{}"))
        assertNull(GrassBagBridgePlugin.readSafeJsonCache(filesDir, "../escape.json"))
        assertFalse(GrassBagBridgePlugin.deleteSafeJsonCache(filesDir, "../escape.json"))

        // Symlinked gb_cache directory itself rejected
        val filesDir2 = File(sandbox, "files2").apply { mkdirs() }
        Files.createSymbolicLink(File(filesDir2, "gb_cache").toPath(), outsideDir.toPath())
        assertNull(GrassBagBridgePlugin.readSafeJsonCache(filesDir2, "secret.json"))
        assertFalse(GrassBagBridgePlugin.writeSafeJsonCache(filesDir2, "new.json", "{}"))
        assertFalse(File(outsideDir, "new.json").exists())
        assertFalse(GrassBagBridgePlugin.deleteSafeJsonCache(filesDir2, "secret.json"))
        assertTrue(outsideSecret.exists())
    }

    @Test
    fun `prepareSafeShareFile blocks symlinks dangling symlinks and enforces 64 MiB limit`() {
        assertEquals(64 * 1024 * 1024, GrassBagBridgePlugin.MAX_BRIDGE_FILE_BYTES)

        val sandbox = tempFolder.newFolder("share_file_sandbox")
        val cacheDir = File(sandbox, "cache").apply { mkdirs() }
        val shareDir = File(cacheDir, "share").apply { mkdirs() }
        val outsideDir = File(sandbox, "outside").apply { mkdirs() }
        val outsideExisting = File(outsideDir, "existing.txt").apply { writeText("ORIGINAL") }
        val outsideNew = File(outsideDir, "dangling_target.txt")

        // Live symlink destination blocked without modifying outside file
        Files.createSymbolicLink(File(shareDir, "live.txt").toPath(), outsideExisting.toPath())
        val liveRes = GrassBagBridgePlugin.prepareSafeShareFile(
            cacheDir = cacheDir,
            rawName = "live.txt",
            payload = "OVERWRITE".toByteArray(),
            temporary = false,
        )
        assertNull(liveRes.file)
        assertFalse(liveRes.rejectedTooLarge)
        assertEquals("ORIGINAL", outsideExisting.readText())

        // Dangling symlink destination blocked without creating outside file
        Files.createSymbolicLink(File(shareDir, "dangling.txt").toPath(), outsideNew.toPath())
        val danglingRes = GrassBagBridgePlugin.prepareSafeShareFile(
            cacheDir = cacheDir,
            rawName = "dangling.txt",
            payload = "CREATE".toByteArray(),
            temporary = false,
        )
        assertNull(danglingRes.file)
        assertFalse(danglingRes.rejectedTooLarge)
        assertFalse(outsideNew.exists())

        // Symlinked ephemeral_share directory blocked
        Files.createSymbolicLink(File(cacheDir, "ephemeral_share").toPath(), outsideDir.toPath())
        val symlinkDirRes = GrassBagBridgePlugin.prepareSafeShareFile(
            cacheDir = cacheDir,
            rawName = "escape.txt",
            payload = "DATA".toByteArray(),
            temporary = true,
        )
        assertNull(symlinkDirRes.file)
        assertFalse(File(outsideDir, "escape.txt").exists())

        // Over 64 MiB default limit rejected cleanly with error before writing anything
        val oversized = ByteArray(GrassBagBridgePlugin.MAX_BRIDGE_FILE_BYTES + 1)
        val tooLargeRes = GrassBagBridgePlugin.prepareSafeShareFile(
            cacheDir = cacheDir,
            rawName = "huge.bin",
            payload = oversized,
            temporary = false,
        )
        assertNull(tooLargeRes.file)
        assertTrue(tooLargeRes.rejectedTooLarge)
        assertTrue(tooLargeRes.error.orEmpty().contains("64 MiB"))
        assertFalse(File(shareDir, "huge.bin").exists())

        // Exact boundary passes, boundary + 1 fails
        val atLimit = GrassBagBridgePlugin.prepareSafeShareFile(
            cacheDir = cacheDir,
            rawName = "exact.bin",
            payload = ByteArray(1024) { 7 },
            temporary = false,
            maxBytes = 1024,
        )
        assertNotNull(atLimit.file)
        assertEquals(1024, atLimit.file!!.readBytes().size)
        val overLimit = GrassBagBridgePlugin.prepareSafeShareFile(
            cacheDir = cacheDir,
            rawName = "over.bin",
            payload = ByteArray(1025) { 7 },
            temporary = false,
            maxBytes = 1024,
        )
        assertNull(overLimit.file)
        assertTrue(overLimit.rejectedTooLarge)

        // Ensure no leftover temporary files remain in shareDir
        assertTrue(shareDir.listFiles().orEmpty().none { it.name.endsWith(".tmp") })
    }

    @Test
    fun `prepareSafeBackupShareFile blocks dangling symlinks live symlinks and symlink sources`() {
        val sandbox = tempFolder.newFolder("backup_share_sandbox")
        val cacheDir = File(sandbox, "cache").apply { mkdirs() }
        val shareDir = File(cacheDir, "share").apply { mkdirs() }
        val backupSrcDir = File(sandbox, "backups").apply { mkdirs() }
        val outsideDir = File(sandbox, "outside").apply { mkdirs() }

        val srcBackup = File(backupSrcDir, "real.gbag.enc").apply { writeBytes(byteArrayOf(1, 2, 3, 4)) }
        val outsideExisting = File(outsideDir, "victim.gbag.enc").apply { writeText("VICTIM") }
        val outsideNew = File(outsideDir, "new_backup_escape.gbag.enc")

        // Dangling symlink destination blocked
        Files.createSymbolicLink(File(shareDir, "dangling.gbag.enc").toPath(), outsideNew.toPath())
        val danglingRes = GrassBagBridgePlugin.prepareSafeBackupShareFile(cacheDir, srcBackup, "dangling.gbag.enc")
        assertNull(danglingRes.file)
        assertFalse(outsideNew.exists())

        // Live symlink destination blocked
        Files.createSymbolicLink(File(shareDir, "live.gbag.enc").toPath(), outsideExisting.toPath())
        val liveRes = GrassBagBridgePlugin.prepareSafeBackupShareFile(cacheDir, srcBackup, "live.gbag.enc")
        assertNull(liveRes.file)
        assertEquals("VICTIM", outsideExisting.readText())

        // Symlink source file blocked
        val symlinkSrc = File(backupSrcDir, "symlink_src.gbag.enc")
        Files.createSymbolicLink(symlinkSrc.toPath(), srcBackup.toPath())
        val srcLinkRes = GrassBagBridgePlugin.prepareSafeBackupShareFile(cacheDir, symlinkSrc, "ok.gbag.enc")
        assertNull(srcLinkRes.file)
        assertFalse(File(shareDir, "ok.gbag.enc").exists())

        // Valid copy succeeds atomically
        val okRes = GrassBagBridgePlugin.prepareSafeBackupShareFile(cacheDir, srcBackup, "my-backup")
        assertNotNull(okRes.file)
        assertEquals("my-backup.gbag.enc", okRes.file!!.name)
        assertArrayEquals(byteArrayOf(1, 2, 3, 4), okRes.file!!.readBytes())
        assertTrue(shareDir.listFiles().orEmpty().none { it.name.endsWith(".tmp") })
    }

    @Test
    fun `prepareSafePdfPreviewFile blocks symlinks dangling symlinks traversal and enforces 64 MiB limit`() {
        val sandbox = tempFolder.newFolder("pdf_preview_sandbox")
        val cacheDir = File(sandbox, "cache").apply { mkdirs() }
        val pdfDir = File(cacheDir, "pdf_preview").apply { mkdirs() }
        val outsideDir = File(sandbox, "outside").apply { mkdirs() }
        val outsideExisting = File(outsideDir, "victim.pdf").apply { writeText("KEEP") }
        val outsideNew = File(outsideDir, "dangling_pdf.pdf")

        // Empty / null rejected
        assertNull(GrassBagBridgePlugin.prepareSafePdfPreviewFile(cacheDir, "pdf-1", null).file)
        assertNull(GrassBagBridgePlugin.prepareSafePdfPreviewFile(cacheDir, "pdf-1", ByteArray(0)).file)

        // Over 64 MiB default limit rejected cleanly
        val hugePdf = ByteArray(GrassBagBridgePlugin.MAX_BRIDGE_FILE_BYTES + 1)
        val hugeRes = GrassBagBridgePlugin.prepareSafePdfPreviewFile(cacheDir, "pdf-huge", hugePdf)
        assertNull(hugeRes.file)
        assertTrue(hugeRes.rejectedTooLarge)
        assertTrue(hugeRes.error.orEmpty().contains("64 MiB"))
        assertFalse(File(pdfDir, "pdf-huge.pdf").exists())

        // Live symlink destination rejected without modifying victim
        Files.createSymbolicLink(File(pdfDir, "pdf-live.pdf").toPath(), outsideExisting.toPath())
        val liveRes = GrassBagBridgePlugin.prepareSafePdfPreviewFile(cacheDir, "pdf-live", "%PDF-1.7".toByteArray())
        assertNull(liveRes.file)
        assertEquals("KEEP", outsideExisting.readText())

        // Dangling symlink destination rejected without creating outside file
        Files.createSymbolicLink(File(pdfDir, "pdf-dangling.pdf").toPath(), outsideNew.toPath())
        val danglingRes = GrassBagBridgePlugin.prepareSafePdfPreviewFile(cacheDir, "pdf-dangling", "%PDF-1.7".toByteArray())
        assertNull(danglingRes.file)
        assertFalse(outsideNew.exists())

        // Path traversal docId rejected
        val traversalRes = GrassBagBridgePlugin.prepareSafePdfPreviewFile(cacheDir, "../escape", "%PDF-1.7".toByteArray())
        assertNull(traversalRes.file)
        assertFalse(File(cacheDir, "escape.pdf").exists())

        // Valid write succeeds atomically
        val pdfBytes = "%PDF-1.7\n%%EOF\n".toByteArray()
        val okRes = GrassBagBridgePlugin.prepareSafePdfPreviewFile(cacheDir, "pdf-ok-1", pdfBytes)
        assertNotNull(okRes.file)
        assertEquals("pdf-ok-1.pdf", okRes.file!!.name)
        assertArrayEquals(pdfBytes, okRes.file!!.readBytes())
        assertTrue(pdfDir.listFiles().orEmpty().none { it.name.endsWith(".tmp") })
    }

    // -------------------------------------------------------------------------
    // Defect 3: GrassBagEngineService onTaskRemoved cache sweep no-follow symlink safety
    // -------------------------------------------------------------------------

    @Test
    fun `sweepTransientCacheDirsNoFollow removes only symlinks and never deletes external targets`() {
        val sandbox = tempFolder.newFolder("engine_service_sweep")
        val cacheDir = File(sandbox, "cache").apply { mkdirs() }
        val outsideTargetDir = File(sandbox, "outside_target").apply { mkdirs() }
        val outsideKeepFile = File(outsideTargetDir, "precious.txt").apply { writeText("DO NOT DELETE") }
        val outsideSubdirVictim = File(sandbox, "outside_subdir_victim").apply { mkdirs() }
        val outsideSubdirKeep = File(outsideSubdirVictim, "keep.txt").apply { writeText("INTACT") }
        val outsideRootVictim = File(sandbox, "outside_root_victim").apply { mkdirs() }
        val outsideRootShare = File(outsideRootVictim, "share").apply { mkdirs() }
        val outsideRootFile = File(outsideRootShare, "root_keep.txt").apply { writeText("ROOT INTACT") }

        // 1. Ordinary transient files + symlink to external dir inside cache/share
        val shareDir = File(cacheDir, "share").apply { mkdirs() }
        val regularTemp = File(shareDir, "temp.txt").apply { writeText("delete me") }
        val dirSymlinkInsideShare = File(shareDir, "external_link")
        Files.createSymbolicLink(dirSymlinkInsideShare.toPath(), outsideTargetDir.toPath())

        // 2. Nested real subdir containing a symlink to external dir inside cache/pdf_preview
        val pdfDir = File(cacheDir, "pdf_preview").apply { mkdirs() }
        val nestedDir = File(pdfDir, "nested").apply { mkdirs() }
        val nestedFile = File(nestedDir, "page.pdf").apply { writeText("pdf") }
        val nestedSymlink = File(nestedDir, "escape_link")
        Files.createSymbolicLink(nestedSymlink.toPath(), outsideTargetDir.toPath())

        // 3. Dangling symlink inside cache/camera
        val cameraDir = File(cacheDir, "camera").apply { mkdirs() }
        val danglingLink = File(cameraDir, "dangling.jpg")
        Files.createSymbolicLink(danglingLink.toPath(), File(sandbox, "nonexistent_target").toPath())

        // 4. Whole transient subdir (cache/attachments) replaced by a symlink to an external directory
        val symlinkedSubdir = File(cacheDir, "attachments")
        Files.createSymbolicLink(symlinkedSubdir.toPath(), outsideSubdirVictim.toPath())

        // 5. Symlinked root passed in roots list
        val symlinkedRoot = File(sandbox, "ext_cache_link")
        Files.createSymbolicLink(symlinkedRoot.toPath(), outsideRootVictim.toPath())

        GrassBagEngineService.sweepTransientCacheDirsNoFollow(listOf(cacheDir, symlinkedRoot, null))

        // Ordinary temp files and symlinks inside cacheDir were removed
        assertFalse(regularTemp.exists())
        assertFalse(Files.exists(dirSymlinkInsideShare.toPath(), LinkOption.NOFOLLOW_LINKS))
        assertFalse(nestedFile.exists())
        assertFalse(nestedDir.exists())
        assertFalse(Files.exists(nestedSymlink.toPath(), LinkOption.NOFOLLOW_LINKS))
        assertFalse(Files.exists(danglingLink.toPath(), LinkOption.NOFOLLOW_LINKS))
        assertFalse(Files.exists(symlinkedSubdir.toPath(), LinkOption.NOFOLLOW_LINKS))

        // All external directories and their contents remain completely intact!
        assertTrue(outsideTargetDir.isDirectory)
        assertTrue(outsideKeepFile.isFile)
        assertEquals("DO NOT DELETE", outsideKeepFile.readText())

        assertTrue(outsideSubdirVictim.isDirectory)
        assertTrue(outsideSubdirKeep.isFile)
        assertEquals("INTACT", outsideSubdirKeep.readText())

        assertTrue(outsideRootFile.isFile)
        assertEquals("ROOT INTACT", outsideRootFile.readText())
    }
}
