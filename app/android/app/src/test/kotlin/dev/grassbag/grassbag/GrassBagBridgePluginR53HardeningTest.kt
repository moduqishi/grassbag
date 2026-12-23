package dev.grassbag.grassbag

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.io.IOException
import java.nio.file.Files
import java.nio.file.LinkOption
import java.nio.file.attribute.PosixFilePermissions
import java.security.SecureRandom
import java.util.concurrent.Callable
import java.util.concurrent.Executors

class GrassBagBridgePluginR53HardeningTest {

    @get:Rule
    val tempFolder = TemporaryFolder()

    private fun assertOwnerOnlyPermissionsIfPosix(file: File) {
        val perms = runCatching { Files.getPosixFilePermissions(file.toPath(), LinkOption.NOFOLLOW_LINKS) }
            .getOrNull() ?: return
        assertEquals("rw-------", PosixFilePermissions.toString(perms))
    }

    // -------------------------------------------------------------------------
    // 1. readRegularFileBytesBoundedNoFollow / readSafeJsonCache / writeSafeJsonCache
    // -------------------------------------------------------------------------

    @Test
    fun `readRegularFileBytesBoundedNoFollow reads regular files within limit and rejects symlinks directories and oversized files`() {
        val sandbox = tempFolder.newFolder("bounded_read_sandbox")
        val outsideDir = tempFolder.newFolder("bounded_read_outside")
        val regular = File(sandbox, "exact.bin").apply { writeBytes(ByteArray(128) { it.toByte() }) }
        val empty = File(sandbox, "empty.bin").apply { writeBytes(ByteArray(0)) }
        val subdir = File(sandbox, "subdir").apply { mkdirs() }
        val outsideSecret = File(outsideDir, "secret.bin").apply { writeText("TOP_SECRET") }

        val liveLink = File(sandbox, "live_link.bin")
        Files.createSymbolicLink(liveLink.toPath(), outsideSecret.toPath())
        val danglingLink = File(sandbox, "dangling_link.bin")
        Files.createSymbolicLink(danglingLink.toPath(), File(outsideDir, "missing.bin").toPath())

        // Exact boundary and empty file pass
        assertArrayEquals(
            regular.readBytes(),
            GrassBagBridgePlugin.readRegularFileBytesBoundedNoFollow(regular, 128),
        )
        assertArrayEquals(
            ByteArray(0),
            GrassBagBridgePlugin.readRegularFileBytesBoundedNoFollow(empty, 0),
        )

        // Over limit (128 > 127) and negative maxBytes rejected
        assertNull(GrassBagBridgePlugin.readRegularFileBytesBoundedNoFollow(regular, 127))
        assertNull(GrassBagBridgePlugin.readRegularFileBytesBoundedNoFollow(regular, -1))

        // Live symlink, dangling symlink, directory, and missing file rejected
        assertNull(GrassBagBridgePlugin.readRegularFileBytesBoundedNoFollow(liveLink, 1024))
        assertNull(GrassBagBridgePlugin.readRegularFileBytesBoundedNoFollow(danglingLink, 1024))
        assertNull(GrassBagBridgePlugin.readRegularFileBytesBoundedNoFollow(subdir, 1024))
        assertNull(GrassBagBridgePlugin.readRegularFileBytesBoundedNoFollow(File(sandbox, "missing.bin"), 1024))
    }

    @Test
    fun `readSafeJsonCache and writeSafeJsonCache enforce size limits symlinks and owner-only permissions`() {
        assertEquals(16 * 1024 * 1024, GrassBagBridgePlugin.MAX_JSON_CACHE_BYTES)

        val sandbox = tempFolder.newFolder("json_cache_r53")
        val filesDir = File(sandbox, "files").apply { mkdirs() }
        val gbCache = File(filesDir, "gb_cache").apply { mkdirs() }
        val outsideDir = File(sandbox, "outside").apply { mkdirs() }
        val outsideSecret = File(outsideDir, "secret.json").apply { writeText("""{"secret":1}""") }

        // Normal read/write round-trip and exact byte limit boundary
        val exactPayload = """{"k":"123456"}""" // 14 UTF-8 bytes
        assertEquals(14, exactPayload.toByteArray(Charsets.UTF_8).size)
        assertTrue(GrassBagBridgePlugin.writeSafeJsonCache(filesDir, "state.json", exactPayload, maxBytes = 14))
        assertEquals(exactPayload, GrassBagBridgePlugin.readSafeJsonCache(filesDir, "state.json", maxBytes = 14))
        assertOwnerOnlyPermissionsIfPosix(File(gbCache, "state.json"))

        // Read rejects oversized existing cache file cleanly
        assertNull(GrassBagBridgePlugin.readSafeJsonCache(filesDir, "state.json", maxBytes = 13))

        // Write rejects ASCII payload over limit without corrupting previous valid cache
        assertFalse(GrassBagBridgePlugin.writeSafeJsonCache(filesDir, "state.json", """{"k":"1234567"}""", maxBytes = 14))
        assertEquals(exactPayload, GrassBagBridgePlugin.readSafeJsonCache(filesDir, "state.json", maxBytes = 64))

        // Write rejects multibyte UTF-8 payload whose char length <= maxBytes but UTF-8 byte length > maxBytes
        val cjkPayload = "\"你好世界\"" // 6 chars, 14 UTF-8 bytes
        assertEquals(6, cjkPayload.length)
        assertEquals(14, cjkPayload.toByteArray(Charsets.UTF_8).size)
        assertFalse(GrassBagBridgePlugin.writeSafeJsonCache(filesDir, "utf8.json", cjkPayload, maxBytes = 10))
        assertFalse(File(gbCache, "utf8.json").exists())
        assertTrue(GrassBagBridgePlugin.writeSafeJsonCache(filesDir, "utf8.json", cjkPayload, maxBytes = 14))
        assertEquals(cjkPayload, GrassBagBridgePlugin.readSafeJsonCache(filesDir, "utf8.json", maxBytes = 14))

        // Live & dangling symlinks rejected for both read and write
        val liveLink = File(gbCache, "live.json")
        Files.createSymbolicLink(liveLink.toPath(), outsideSecret.toPath())
        val danglingTarget = File(outsideDir, "dangling_out.json")
        val danglingLink = File(gbCache, "dangling.json")
        Files.createSymbolicLink(danglingLink.toPath(), danglingTarget.toPath())

        assertNull(GrassBagBridgePlugin.readSafeJsonCache(filesDir, "live.json", maxBytes = 1024))
        assertFalse(GrassBagBridgePlugin.writeSafeJsonCache(filesDir, "live.json", """{"pwn":true}""", maxBytes = 1024))
        assertEquals("""{"secret":1}""", outsideSecret.readText())
        assertNull(GrassBagBridgePlugin.readSafeJsonCache(filesDir, "dangling.json", maxBytes = 1024))
        assertFalse(GrassBagBridgePlugin.writeSafeJsonCache(filesDir, "dangling.json", """{"pwn":true}""", maxBytes = 1024))
        assertFalse(danglingTarget.exists())

        // No temporary files leaked in gb_cache
        assertTrue(gbCache.listFiles().orEmpty().none { it.name.endsWith(".tmp") })
    }

    // -------------------------------------------------------------------------
    // 2. copyFileAtomicallyToSafeChild
    // -------------------------------------------------------------------------

    @Test
    fun `copyFileAtomicallyToSafeChild enforces no-follow source bounded size cap and atomic 0600 copy`() {
        assertEquals(50 * 1024 * 1024, GrassBagBridgePlugin.MAX_ATOMIC_COPY_BYTES)

        val sandbox = tempFolder.newFolder("atomic_copy_r53")
        val baseDir = File(sandbox, "dest").apply { mkdirs() }
        val srcDir = File(sandbox, "src").apply { mkdirs() }
        val outsideDir = File(sandbox, "outside").apply { mkdirs() }

        val validPayload = ByteArray(2048) { (it % 251).toByte() }
        val validSrc = File(srcDir, "backup.gbag.enc").apply { writeBytes(validPayload) }
        val oversizedSrc = File(srcDir, "oversized.gbag.enc").apply { writeBytes(ByteArray(2049) { 0x5A }) }
        val srcSubdir = File(srcDir, "dir_src").apply { mkdirs() }

        val symlinkSrc = File(srcDir, "symlink_src.gbag.enc")
        Files.createSymbolicLink(symlinkSrc.toPath(), validSrc.toPath())
        val danglingSrc = File(srcDir, "dangling_src.gbag.enc")
        Files.createSymbolicLink(danglingSrc.toPath(), File(outsideDir, "nope.bin").toPath())

        // Normal atomic copy at exact limit succeeds with 0600 permissions
        val okRes = GrassBagBridgePlugin.copyFileAtomicallyToSafeChild(
            baseDir = baseDir,
            childName = "copied.gbag.enc",
            sourceFile = validSrc,
            maxBytes = 2048,
        )
        assertNotNull(okRes.file)
        assertFalse(okRes.rejectedTooLarge)
        assertArrayEquals(validPayload, okRes.file!!.readBytes())
        assertOwnerOnlyPermissionsIfPosix(okRes.file!!)

        // Oversized source rejected with rejectedTooLarge=true and preserves existing destination
        val tooLargeRes = GrassBagBridgePlugin.copyFileAtomicallyToSafeChild(
            baseDir = baseDir,
            childName = "copied.gbag.enc",
            sourceFile = oversizedSrc,
            maxBytes = 2048,
        )
        assertNull(tooLargeRes.file)
        assertTrue(tooLargeRes.rejectedTooLarge)
        assertArrayEquals(validPayload, File(baseDir, "copied.gbag.enc").readBytes())

        // Symlink source, dangling symlink source, and directory source rejected
        val symSrcRes = GrassBagBridgePlugin.copyFileAtomicallyToSafeChild(
            baseDir = baseDir,
            childName = "from_sym.gbag.enc",
            sourceFile = symlinkSrc,
            maxBytes = 4096,
        )
        assertNull(symSrcRes.file)
        assertFalse(symSrcRes.rejectedTooLarge)
        assertFalse(File(baseDir, "from_sym.gbag.enc").exists())

        val danglingSrcRes = GrassBagBridgePlugin.copyFileAtomicallyToSafeChild(
            baseDir = baseDir,
            childName = "from_dangling.gbag.enc",
            sourceFile = danglingSrc,
            maxBytes = 4096,
        )
        assertNull(danglingSrcRes.file)
        assertFalse(File(baseDir, "from_dangling.gbag.enc").exists())

        val dirSrcRes = GrassBagBridgePlugin.copyFileAtomicallyToSafeChild(
            baseDir = baseDir,
            childName = "from_dir.gbag.enc",
            sourceFile = srcSubdir,
            maxBytes = 4096,
        )
        assertNull(dirSrcRes.file)
        assertFalse(File(baseDir, "from_dir.gbag.enc").exists())

        // Destination live symlink and dangling symlink rejected without touching outside targets
        val outsideVictim = File(outsideDir, "victim.bin").apply { writeText("DO_NOT_TOUCH") }
        val outsideNew = File(outsideDir, "should_not_exist.bin")
        Files.createSymbolicLink(File(baseDir, "dest_live.bin").toPath(), outsideVictim.toPath())
        Files.createSymbolicLink(File(baseDir, "dest_dangling.bin").toPath(), outsideNew.toPath())

        assertNull(
            GrassBagBridgePlugin.copyFileAtomicallyToSafeChild(baseDir, "dest_live.bin", validSrc, 4096).file,
        )
        assertEquals("DO_NOT_TOUCH", outsideVictim.readText())
        assertNull(
            GrassBagBridgePlugin.copyFileAtomicallyToSafeChild(baseDir, "dest_dangling.bin", validSrc, 4096).file,
        )
        assertFalse(outsideNew.exists())

        // Zero leftover temp files
        assertTrue(baseDir.listFiles().orEmpty().none { it.name.endsWith(".tmp") })
    }

    // -------------------------------------------------------------------------
    // 3. PDF page size & render size sanitization boundaries
    // -------------------------------------------------------------------------

    @Test
    fun `sanitizePdfPageSize clamps zero negative and extreme dimensions safely`() {
        assertEquals(595 to 842, GrassBagBridgePlugin.sanitizePdfPageSize(595, 842))
        assertEquals(1 to 1, GrassBagBridgePlugin.sanitizePdfPageSize(0, 0))
        assertEquals(1 to 1, GrassBagBridgePlugin.sanitizePdfPageSize(-100, -50))
        assertEquals(1 to 800, GrassBagBridgePlugin.sanitizePdfPageSize(0, 800))
        assertEquals(600 to 1, GrassBagBridgePlugin.sanitizePdfPageSize(600, -1))
        assertEquals(
            1 to GrassBagBridgePlugin.MAX_PDF_PAGE_DIM,
            GrassBagBridgePlugin.sanitizePdfPageSize(Int.MIN_VALUE, Int.MAX_VALUE),
        )
        assertEquals(
            GrassBagBridgePlugin.MAX_PDF_PAGE_DIM to GrassBagBridgePlugin.MAX_PDF_PAGE_DIM,
            GrassBagBridgePlugin.sanitizePdfPageSize(999_999, 999_999),
        )
    }

    @Test
    fun `computeSafePdfRenderSize protects against zero negative extreme aspect ratios and huge target widths`() {
        // Normal A4 portrait and landscape preserve aspect ratio
        val (a4W, a4H) = GrassBagBridgePlugin.computeSafePdfRenderSize(595, 842, 1080)
        assertEquals(1080, a4W)
        assertEquals(1528, a4H)

        val (landW, landH) = GrassBagBridgePlugin.computeSafePdfRenderSize(842, 595, 1080)
        assertEquals(1080, landW)
        assertEquals(763, landH)

        // Zero / negative page dimensions never divide by zero or return <= 0
        val invalidPages = listOf(
            0 to 0,
            -100 to -200,
            0 to 1000,
            1000 to 0,
            Int.MIN_VALUE to Int.MIN_VALUE,
            Int.MIN_VALUE to Int.MAX_VALUE,
            Int.MAX_VALUE to Int.MIN_VALUE,
            Int.MAX_VALUE to Int.MAX_VALUE,
        )
        val targetWidths = listOf(Int.MIN_VALUE, -500, 0, 100, 240, 1080, 2400, 50_000, Int.MAX_VALUE)
        for ((pw, ph) in invalidPages) {
            for (tw in targetWidths) {
                val (outW, outH) = GrassBagBridgePlugin.computeSafePdfRenderSize(pw, ph, tw)
                assertTrue("outW must be in 1..2400 for ($pw,$ph,$tw), got $outW", outW in 1..GrassBagBridgePlugin.MAX_PDF_RENDER_WIDTH)
                assertTrue("outH must be in 1..3600 for ($pw,$ph,$tw), got $outH", outH in 1..GrassBagBridgePlugin.MAX_PDF_RENDER_HEIGHT)
                assertTrue(
                    "pixel count bounded for ($pw,$ph,$tw)",
                    outW.toLong() * outH.toLong() <= GrassBagBridgePlugin.MAX_PDF_RENDER_WIDTH.toLong() * GrassBagBridgePlugin.MAX_PDF_RENDER_HEIGHT.toLong(),
                )
            }
        }

        // Ultra-tall banner scales down width proportionally when height hits 3600 ceiling
        val (tallW, tallH) = GrassBagBridgePlugin.computeSafePdfRenderSize(100, 10_000, 1080)
        assertEquals(36, tallW)
        assertEquals(3600, tallH)

        // Extreme tall (1 x 16384) and extreme wide (16384 x 1) stay >= 1 and within ceilings
        val (extTallW, extTallH) = GrassBagBridgePlugin.computeSafePdfRenderSize(1, 16_384, 2400)
        assertEquals(1, extTallW)
        assertEquals(3600, extTallH)

        val (extWideW, extWideH) = GrassBagBridgePlugin.computeSafePdfRenderSize(16_384, 1, 2400)
        assertEquals(2400, extWideW)
        assertEquals(1, extWideH)

        // Target width clamping: below 240 -> 240, above 2400 -> 2400
        val (minTW, minTH) = GrassBagBridgePlugin.computeSafePdfRenderSize(1000, 1000, 10)
        assertEquals(240, minTW)
        assertEquals(240, minTH)

        val (maxTW, maxTH) = GrassBagBridgePlugin.computeSafePdfRenderSize(1000, 1000, 99_999)
        assertEquals(2400, maxTW)
        assertEquals(2400, maxTH)
    }

    // -------------------------------------------------------------------------
    // 4. KeystoreVault fallback key atomic no-follow read/write & corrupted-length checks
    // -------------------------------------------------------------------------

    @Test
    fun `KeystoreVault fallback key creates 0600 32-byte key atomically persists and survives fixed tmp symlink squat`() {
        val sandbox = tempFolder.newFolder("vault_fallback_ok")
        val vaultDir = File(sandbox, "no_backup").apply { mkdirs() }
        val outsideDir = File(sandbox, "outside").apply { mkdirs() }
        val squatVictim = File(outsideDir, "squat_victim.txt").apply { writeText("UNTOUCHED_VICTIM") }

        // Pre-plant a symlink at the old predictable fixed temp name `.gb_vault_key_v1.tmp`
        val oldFixedTmpSymlink = File(vaultDir, ".gb_vault_key_v1.tmp")
        Files.createSymbolicLink(oldFixedTmpSymlink.toPath(), squatVictim.toPath())

        val k1 = KeystoreVault.loadOrCreateFallbackKeyInDir(vaultDir, SecureRandom())
        assertEquals("AES", k1.algorithm)
        assertEquals(KeystoreVault.FALLBACK_KEY_BYTES, k1.encoded.size)

        val keyFile = File(vaultDir, KeystoreVault.FALLBACK_KEY_FILE_NAME)
        assertTrue(KeystoreVault.hasRegularFallbackKeyFileNoFollow(vaultDir))
        assertArrayEquals(k1.encoded, KeystoreVault.readFallbackKeyBytesNoFollow(keyFile))
        assertOwnerOnlyPermissionsIfPosix(keyFile)

        // Subsequent load returns identical key
        val k2 = KeystoreVault.loadOrCreateFallbackKeyInDir(vaultDir, SecureRandom())
        assertArrayEquals(k1.encoded, k2.encoded)

        // Old predictable tmp symlink target was never overwritten or followed!
        assertEquals("UNTOUCHED_VICTIM", squatVictim.readText())

        // No newly created randomized .tmp files remain
        assertTrue(
            vaultDir.listFiles().orEmpty()
                .filter { it.name != ".gb_vault_key_v1.tmp" }
                .none { it.name.endsWith(".tmp") },
        )
    }

    @Test
    fun `KeystoreVault fallback key rejects pre-planted live symlink dangling symlink and symlinked directory`() {
        val sandbox = tempFolder.newFolder("vault_fallback_symlinks")
        val outsideDir = File(sandbox, "outside").apply { mkdirs() }
        val outsideKey32 = File(outsideDir, "attacker_32.key").apply { writeBytes(ByteArray(32) { 0x42 }) }
        val outsideMissing = File(outsideDir, "dangling_target.key")

        // 1. Live symlink at .gb_vault_key_v1
        val dirLive = File(sandbox, "dir_live").apply { mkdirs() }
        val liveLink = File(dirLive, KeystoreVault.FALLBACK_KEY_FILE_NAME)
        Files.createSymbolicLink(liveLink.toPath(), outsideKey32.toPath())

        assertFalse(KeystoreVault.hasRegularFallbackKeyFileNoFollow(dirLive))
        assertNull(KeystoreVault.readFallbackKeyBytesNoFollow(liveLink))
        try {
            KeystoreVault.loadOrCreateFallbackKeyInDir(dirLive, SecureRandom())
            fail("Expected IOException when .gb_vault_key_v1 is a live symlink")
        } catch (_: IOException) {
            // expected
        }
        assertTrue(Files.isSymbolicLink(liveLink.toPath()))
        assertArrayEquals(ByteArray(32) { 0x42 }, outsideKey32.readBytes())
        assertTrue(dirLive.listFiles().orEmpty().none { it.name.endsWith(".tmp") })

        // 2. Dangling symlink at .gb_vault_key_v1
        val dirDangling = File(sandbox, "dir_dangling").apply { mkdirs() }
        val danglingLink = File(dirDangling, KeystoreVault.FALLBACK_KEY_FILE_NAME)
        Files.createSymbolicLink(danglingLink.toPath(), outsideMissing.toPath())

        assertFalse(KeystoreVault.hasRegularFallbackKeyFileNoFollow(dirDangling))
        assertNull(KeystoreVault.readFallbackKeyBytesNoFollow(danglingLink))
        try {
            KeystoreVault.loadOrCreateFallbackKeyInDir(dirDangling, SecureRandom())
            fail("Expected IOException when .gb_vault_key_v1 is a dangling symlink")
        } catch (_: IOException) {
            // expected
        }
        assertFalse(outsideMissing.exists())
        assertTrue(Files.isSymbolicLink(danglingLink.toPath()))
        assertTrue(dirDangling.listFiles().orEmpty().none { it.name.endsWith(".tmp") })

        // 3. Symlinked vault directory itself
        val symlinkDir = File(sandbox, "symlink_dir")
        Files.createSymbolicLink(symlinkDir.toPath(), outsideDir.toPath())
        assertFalse(KeystoreVault.hasRegularFallbackKeyFileNoFollow(symlinkDir))
        try {
            KeystoreVault.loadOrCreateFallbackKeyInDir(symlinkDir, SecureRandom())
            fail("Expected IOException when vault directory is a symlink")
        } catch (_: IOException) {
            // expected
        }
        assertFalse(File(outsideDir, KeystoreVault.FALLBACK_KEY_FILE_NAME).exists())
    }

    @Test
    fun `KeystoreVault fallback key rejects corrupted lengths on read and regenerates atomically`() {
        val sandbox = tempFolder.newFolder("vault_fallback_corrupt")
        val corruptLengths = listOf(0, 1, 16, 31, 33, 64, 1024)

        for (len in corruptLengths) {
            val dir = File(sandbox, "case_$len").apply { mkdirs() }
            val keyFile = File(dir, KeystoreVault.FALLBACK_KEY_FILE_NAME).apply {
                writeBytes(ByteArray(len) { 0x7F })
            }
            // Corrupted length must never be accepted by readFallbackKeyBytesNoFollow
            assertNull("Expected null for corrupted key length $len", KeystoreVault.readFallbackKeyBytesNoFollow(keyFile))

            // loadOrCreateFallbackKeyInDir atomically replaces corrupted regular file with a valid 32-byte key
            val regenerated = KeystoreVault.loadOrCreateFallbackKeyInDir(dir, SecureRandom())
            assertEquals(KeystoreVault.FALLBACK_KEY_BYTES, regenerated.encoded.size)
            assertArrayEquals(regenerated.encoded, KeystoreVault.readFallbackKeyBytesNoFollow(keyFile))
            assertOwnerOnlyPermissionsIfPosix(keyFile)
            assertTrue(dir.listFiles().orEmpty().none { it.name.endsWith(".tmp") })
        }
    }

    @Test
    fun `KeystoreVault fallback key concurrent loadOrCreate returns identical key without temp leaks`() {
        val vaultDir = tempFolder.newFolder("vault_fallback_concurrent")
        val pool = Executors.newFixedThreadPool(8)
        try {
            val tasks = (0 until 16).map {
                Callable { KeystoreVault.loadOrCreateFallbackKeyInDir(vaultDir, SecureRandom()).encoded }
            }
            val results = pool.invokeAll(tasks).map { it.get() }
            val expected = results.first()
            assertEquals(KeystoreVault.FALLBACK_KEY_BYTES, expected.size)
            for (actual in results) {
                assertArrayEquals(expected, actual)
            }
            assertTrue(vaultDir.listFiles().orEmpty().none { it.name.endsWith(".tmp") })
        } finally {
            pool.shutdownNow()
        }
    }
}
