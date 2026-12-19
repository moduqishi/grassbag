package dev.grassbag.grassbag

import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.IOException
import java.nio.file.Files
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference
import java.util.zip.GZIPOutputStream

class SafetyGateAndTarExtractorTest {

    @Before
    fun setUp() {
        SafetyGate.resetEmergencyStop()
        SafetyGate.endAllTurns()
        SafetyGate.setPolicy(SafetyGate.PolicyTier.ASK)
        SafetyGate.setConfirmHighRisk(true)
        SafetyGate.setSyncedChatPermissionPreset("workspace-write")
    }

    @After
    fun tearDown() {
        SafetyGate.resetEmergencyStop()
        SafetyGate.endAllTurns()
    }

    @Test
    fun `SafetyGate blocks financial packages even with whitespace and redacts OTP notifications`() {
        assertTrue(SafetyGate.isPackageBlocked("com.eg.android.AlipayGphone"))
        assertTrue(SafetyGate.isPackageBlocked("  com.eg.android.AlipayGphone  "))
        assertTrue(SafetyGate.isPackageBlocked("com.example.mobilebank"))
        assertFalse(SafetyGate.isPackageBlocked("com.example.notes"))

        // Financial app notification is dropped completely.
        assertNull(SafetyGate.sanitizeNotificationText("com.eg.android.AlipayGphone", "收款 100 元"))
        // OTP code in SMS/notification is redacted.
        assertEquals(
            "您的验证码是[REDACTED_CODE]，5分钟内有效",
            SafetyGate.sanitizeNotificationText("com.android.mms", "您的验证码是849201，5分钟内有效")
        )
        assertEquals(
            "Your login OTP is [REDACTED_CODE]",
            SafetyGate.sanitizeNotificationText("com.example.mail", "Your login OTP is 492817")
        )
        // Non-OTP notification stays untouched.
        assertEquals(
            "会议室 1024 见",
            SafetyGate.sanitizeNotificationText("com.example.chat", "会议室 1024 见")
        )
    }

    @Test
    fun `SafetyGate trims session and turn keys consistently and isolates unrelated sessions`() {
        SafetyGate.beginTurn(turnId = " t-1 ", sessionId = " s-1 ")
        SafetyGate.beginTurn(turnId = " t-2 ", sessionId = " s-2 ")
        SafetyGate.grantTurnAllow(sessionId = " s-1 ", turnId = " t-1 ")

        assertTrue(SafetyGate.isTurnActiveForSession("s-1", "t-1"))
        assertTrue(SafetyGate.isTurnAllowed("s-1", "t-1"))
        assertFalse(SafetyGate.isTurnAllowed("s-2", "t-2"))

        // Ending s-1 must not end s-2.
        assertTrue(SafetyGate.endTurn(sessionId = " s-1 ", turnId = " t-1 "))
        assertFalse(SafetyGate.isTurnActiveForSession("s-1", "t-1"))
        assertTrue(SafetyGate.isTurnActiveForSession("s-2", "t-2"))

        // Emergency stop stops all active sessions and remembers stopped turn keys.
        val affected = SafetyGate.triggerEmergencyStop()
        assertEquals(listOf("s-2"), affected)
        assertTrue(SafetyGate.isEmergencyStopped())
        assertTrue(SafetyGate.isEmergencyStoppedForCall("t-2"))
        // Re-starting the exact stopped turn does NOT clear emergency stop.
        assertFalse(SafetyGate.onNewUserTurnStarted("s-2", "t-2"))
        // Starting a fresh user turn clears the latch cleanly.
        assertTrue(SafetyGate.onNewUserTurnStarted("s-3", "t-3"))
        assertFalse(SafetyGate.isEmergencyStopped())
    }

    @Test
    fun `SafetyGate turn state machine stays race-free under concurrent threads`() {
        val pool = Executors.newFixedThreadPool(8)
        val failure = AtomicReference<Throwable?>(null)
        val latch = CountDownLatch(8)
        try {
            for (workerIdx in 0 until 8) {
                pool.execute {
                    try {
                        for (i in 0 until 50) {
                            val sid = "sess-$workerIdx-$i"
                            val tid = "turn-$workerIdx-$i"
                            SafetyGate.beginTurn(tid, sid)
                            SafetyGate.grantTurnAllow(sid, tid)
                            SafetyGate.isTurnAllowed(sid, tid)
                            SafetyGate.evaluateAction(
                                tool = "phone_tap",
                                targetPackage = "com.example.app",
                                sessionId = sid,
                                turnId = tid
                            )
                            SafetyGate.endTurn(sid, tid)
                            SafetyGate.scrubSessionTraces(listOf(sid))
                        }
                    } catch (t: Throwable) {
                        failure.compareAndSet(null, t)
                    } finally {
                        latch.countDown()
                    }
                }
            }
            assertTrue(latch.await(15, TimeUnit.SECONDS))
            failure.get()?.let { throw AssertionError("Concurrent SafetyGate failure", it) }
            assertFalse(SafetyGate.hasActiveTurn())
        } finally {
            pool.shutdownNow()
        }
    }

    @Test
    fun `TarGzExtractor sanitizeRelativePath parsePaxHeaders and readPayloadBytes reject malformed input`() {
        assertEquals("usr/bin/node", TarGzExtractor.sanitizeRelativePath("./usr/bin/node"))
        assertEquals("etc/hosts", TarGzExtractor.sanitizeRelativePath("///etc/hosts"))
        assertNull(TarGzExtractor.sanitizeRelativePath("."))
        assertNull(TarGzExtractor.sanitizeRelativePath(".."))
        assertNull(TarGzExtractor.sanitizeRelativePath("a/../../etc/passwd"))
        assertNull(TarGzExtractor.sanitizeRelativePath("usr/bin/\u0000sh"))
        assertNull(TarGzExtractor.sanitizeRelativePath("a\\b.txt"))
        assertNull(TarGzExtractor.sanitizeRelativePath("..\\etc\\passwd"))
        assertNull(TarGzExtractor.sanitizeRelativePath("\\etc\\passwd"))

        val paxRaw = "16 path=a/b.txt\n14 size=12345\n".toByteArray(Charsets.UTF_8)
        val pax = TarGzExtractor.parsePaxHeaders(paxRaw)
        assertEquals("a/b.txt", pax["path"])
        assertEquals("12345", pax["size"])

        // Truncated metadata stream must throw IOException instead of returning partial bytes.
        try {
            TarGzExtractor.readPayloadBytes(ByteArrayInputStream("abc".toByteArray()), 10L)
            fail("Expected IOException on truncated tar metadata payload")
        } catch (_: IOException) {
            // expected
        }

        // Oversized metadata payload (> 1 MiB) must be rejected immediately.
        try {
            TarGzExtractor.readPayloadBytes(ByteArrayInputStream(ByteArray(0)), 2L * 1024L * 1024L)
            fail("Expected IOException on oversized tar metadata payload")
        } catch (_: IOException) {
            // expected
        }
    }

    @Test
    fun `TarGzExtractor verifies directory containment before creating directories through escaping symlinks`() {
        val sandboxRoot = Files.createTempDirectory("targz-escape-test").toFile()
        try {
            val destDir = File(sandboxRoot, "dest").apply { mkdirs() }
            val outsideDir = File(sandboxRoot, "outside").apply { mkdirs() }

            // Pre-existing symlink pointing to an external directory.
            Files.createSymbolicLink(File(destDir, "escape").toPath(), outsideDir.toPath())
            // Pre-existing dangling symlink pointing to a non-existent external path.
            val outsideDanglingTarget = File(outsideDir, "dangling_target")
            Files.createSymbolicLink(File(destDir, "dangling").toPath(), outsideDanglingTarget.toPath())

            // 1. Directory entry under escaping symlink must throw without creating outside/sub.
            val dirEscapeArchive = buildTarGz(
                listOf(TarTestEntry(name = "escape/sub/", typeFlag = '5'))
            )
            try {
                TarGzExtractor.extractStream(ByteArrayInputStream(dirEscapeArchive), destDir)
                fail("Expected IOException for directory entry under escaping symlink")
            } catch (_: IOException) {
                // expected
            }
            assertFalse(
                "Escaping directory entry must not create directory outside destDir",
                File(outsideDir, "sub").exists()
            )

            // 2. Regular file entry nested under escaping symlink must throw without creating outside/nested.
            val fileEscapeArchive = buildTarGz(
                listOf(
                    TarTestEntry(
                        name = "escape/nested/pwn.txt",
                        typeFlag = '0',
                        content = "escaped".toByteArray(Charsets.UTF_8)
                    )
                )
            )
            try {
                TarGzExtractor.extractStream(ByteArrayInputStream(fileEscapeArchive), destDir)
                fail("Expected IOException for file entry under escaping symlink")
            } catch (_: IOException) {
                // expected
            }
            assertFalse(
                "Escaping file entry must not create parent directory outside destDir",
                File(outsideDir, "nested").exists()
            )
            assertFalse(File(outsideDir, "nested/pwn.txt").exists())

            // 3. Directory entry targeting dangling escaping symlink directly or below it must not create target.
            val danglingDirectArchive = buildTarGz(
                listOf(TarTestEntry(name = "dangling", typeFlag = '5'))
            )
            try {
                TarGzExtractor.extractStream(ByteArrayInputStream(danglingDirectArchive), destDir)
                fail("Expected IOException for directory entry matching escaping symlink")
            } catch (_: IOException) {
                // expected
            }
            assertFalse(outsideDanglingTarget.exists())

            val danglingChildArchive = buildTarGz(
                listOf(TarTestEntry(name = "dangling/child/", typeFlag = '5'))
            )
            try {
                TarGzExtractor.extractStream(ByteArrayInputStream(danglingChildArchive), destDir)
                fail("Expected IOException for directory entry under dangling escaping symlink")
            } catch (_: IOException) {
                // expected
            }
            assertFalse(outsideDanglingTarget.exists())

            // 4. Legitimate nested directory and regular file inside destDir extract normally.
            val safeArchive = buildTarGz(
                listOf(
                    TarTestEntry(name = "safe/dir/", typeFlag = '5'),
                    TarTestEntry(
                        name = "safe/dir/ok.txt",
                        typeFlag = '0',
                        content = "ok".toByteArray(Charsets.UTF_8)
                    )
                )
            )
            TarGzExtractor.extractStream(ByteArrayInputStream(safeArchive), destDir)
            val extracted = File(destDir, "safe/dir/ok.txt")
            assertTrue(extracted.isFile)
            assertEquals("ok", extracted.readText(Charsets.UTF_8))
        } finally {
            deleteRecursivelyNoFollow(sandboxRoot)
        }
    }

    @Test
    fun `TarGzExtractor rejects truncated tar headers between 1 and 511 bytes`() {
        val sandboxRoot = Files.createTempDirectory("targz-truncated-header-test").toFile()
        try {
            val destDir1 = File(sandboxRoot, "dest1").apply { mkdirs() }
            // 1. Archive with only 100 bytes (truncated first header).
            val truncatedFirst = gzipBytes(ByteArray(100) { 'a'.code.toByte() })
            try {
                TarGzExtractor.extractStream(ByteArrayInputStream(truncatedFirst), destDir1)
                fail("Expected IOException for truncated first tar header")
            } catch (e: IOException) {
                assertTrue(
                    "Expected Truncated tar header message, got: ${e.message}",
                    e.message?.contains("Truncated tar header") == true
                )
            }

            // 2. Valid entry followed by 200 trailing bytes (truncated second header).
            val destDir2 = File(sandboxRoot, "dest2").apply { mkdirs() }
            val rawTar = ByteArrayOutputStream()
            writeTarEntry(
                rawTar,
                TarTestEntry(
                    name = "ok.txt",
                    typeFlag = '0',
                    content = "hello".toByteArray(Charsets.UTF_8)
                )
            )
            rawTar.write(ByteArray(200) { 'x'.code.toByte() })
            val truncatedSecond = gzipBytes(rawTar.toByteArray())
            try {
                TarGzExtractor.extractStream(ByteArrayInputStream(truncatedSecond), destDir2)
                fail("Expected IOException for truncated subsequent tar header")
            } catch (e: IOException) {
                assertTrue(
                    "Expected Truncated tar header message, got: ${e.message}",
                    e.message?.contains("Truncated tar header") == true
                )
            }
        } finally {
            deleteRecursivelyNoFollow(sandboxRoot)
        }
    }

    @Test
    fun `TarGzExtractor rejects immediate and deferred hardlinks to directories or symlinks`() {
        val sandboxRoot = Files.createTempDirectory("targz-hardlink-type-test").toFile()
        try {
            val destDir = File(sandboxRoot, "dest").apply { mkdirs() }
            val archive = buildTarGz(
                listOf(
                    // Deferred hardlinks whose targets appear later.
                    TarTestEntry(name = "deferred_dir_link", typeFlag = '1', linkName = "later_dir"),
                    TarTestEntry(name = "deferred_sym_link", typeFlag = '1', linkName = "later_sym"),
                    TarTestEntry(name = "deferred_reg_link", typeFlag = '1', linkName = "later_reg.txt"),
                    // Targets created after deferred entries.
                    TarTestEntry(name = "later_dir/", typeFlag = '5'),
                    TarTestEntry(name = "later_reg.txt", typeFlag = '0', content = "regular".toByteArray(Charsets.UTF_8)),
                    TarTestEntry(name = "later_sym", typeFlag = '2', linkName = "later_reg.txt"),
                    // Immediate hardlinks to already-created directory, symlink, and regular file.
                    TarTestEntry(name = "imm_dir_link", typeFlag = '1', linkName = "later_dir"),
                    TarTestEntry(name = "imm_sym_link", typeFlag = '1', linkName = "later_sym"),
                    TarTestEntry(name = "imm_reg_link", typeFlag = '1', linkName = "later_reg.txt")
                )
            )

            TarGzExtractor.extractStream(ByteArrayInputStream(archive), destDir, freshDir = true)

            assertFalse(Files.exists(File(destDir, "deferred_dir_link").toPath(), java.nio.file.LinkOption.NOFOLLOW_LINKS))
            assertFalse(Files.exists(File(destDir, "deferred_sym_link").toPath(), java.nio.file.LinkOption.NOFOLLOW_LINKS))
            assertFalse(Files.exists(File(destDir, "imm_dir_link").toPath(), java.nio.file.LinkOption.NOFOLLOW_LINKS))
            assertFalse(Files.exists(File(destDir, "imm_sym_link").toPath(), java.nio.file.LinkOption.NOFOLLOW_LINKS))

            val deferredReg = File(destDir, "deferred_reg_link")
            val immReg = File(destDir, "imm_reg_link")
            assertTrue(deferredReg.isFile)
            assertTrue(immReg.isFile)
            assertEquals("regular", deferredReg.readText(Charsets.UTF_8))
            assertEquals("regular", immReg.readText(Charsets.UTF_8))
        } finally {
            deleteRecursivelyNoFollow(sandboxRoot)
        }
    }

    @Test
    fun `TarGzExtractor enforces deferred hardlink parent containment and safety cap`() {
        val sandboxRoot = Files.createTempDirectory("targz-deferred-hardlink-boundary-test").toFile()
        try {
            val outsideDir = File(sandboxRoot, "outside").apply { mkdirs() }

            // 1. Deferred hardlink parent replaced by an escaping symlink before deferred resolution.
            val destDir1 = File(sandboxRoot, "dest1").apply { mkdirs() }
            val escapeArchive = buildTarGz(
                listOf(
                    TarTestEntry(name = "sub/escaped.txt", typeFlag = '1', linkName = "real.txt"),
                    TarTestEntry(name = "sub", typeFlag = '2', linkName = outsideDir.absolutePath),
                    TarTestEntry(name = "real.txt", typeFlag = '0', content = "secret".toByteArray(Charsets.UTF_8))
                )
            )
            try {
                TarGzExtractor.extractStream(ByteArrayInputStream(escapeArchive), destDir1)
                fail("Expected IOException when deferred hardlink parent escapes via symlink")
            } catch (_: IOException) {
                // expected
            }
            assertFalse(
                "Deferred hardlink must not create file outside destDir",
                File(outsideDir, "escaped.txt").exists()
            )

            // 2. Deferred hardlink nested parent replaced by a dangling escaping symlink.
            val destDir2 = File(sandboxRoot, "dest2").apply { mkdirs() }
            val outsideDangling = File(outsideDir, "dangling_sub")
            val danglingEscapeArchive = buildTarGz(
                listOf(
                    TarTestEntry(name = "sub/nested/escaped.txt", typeFlag = '1', linkName = "real.txt"),
                    TarTestEntry(name = "sub", typeFlag = '2', linkName = outsideDangling.absolutePath),
                    TarTestEntry(name = "real.txt", typeFlag = '0', content = "secret".toByteArray(Charsets.UTF_8))
                )
            )
            try {
                TarGzExtractor.extractStream(ByteArrayInputStream(danglingEscapeArchive), destDir2)
                fail("Expected IOException when deferred hardlink parent escapes via dangling symlink")
            } catch (_: IOException) {
                // expected
            }
            assertFalse(
                "Deferred hardlink must not create directories through dangling escaping symlink",
                outsideDangling.exists()
            )

            // 3. Deferred hardlink count exceeding MAX_DEFERRED_HARDLINKS must throw IOException.
            val destDir3 = File(sandboxRoot, "dest3").apply { mkdirs() }
            val excessiveEntries = ArrayList<TarTestEntry>(TarGzExtractor.MAX_DEFERRED_HARDLINKS + 1)
            for (i in 0..TarGzExtractor.MAX_DEFERRED_HARDLINKS) {
                excessiveEntries.add(
                    TarTestEntry(name = "h$i.txt", typeFlag = '1', linkName = "missing_target.txt")
                )
            }
            val excessiveArchive = buildTarGz(excessiveEntries)
            try {
                TarGzExtractor.extractStream(ByteArrayInputStream(excessiveArchive), destDir3)
                fail("Expected IOException when deferred hardlinks exceed safety limit")
            } catch (e: IOException) {
                assertTrue(
                    "Expected deferred hardlink limit message, got: ${e.message}",
                    e.message?.contains("Too many deferred hardlinks") == true
                )
            }
        } finally {
            deleteRecursivelyNoFollow(sandboxRoot)
        }
    }

    @Test
    fun `TarGzExtractor unlinks created hardlinks before overwriting regular files on freshDir`() {
        val sandboxRoot = Files.createTempDirectory("targz-hardlink-overwrite-test").toFile()
        try {
            val destDir = File(sandboxRoot, "dest").apply { mkdirs() }
            val archive = buildTarGz(
                listOf(
                    // Case 1: overwrite the hardlink alias; original file must stay untouched.
                    TarTestEntry(name = "orig.txt", typeFlag = '0', content = "original".toByteArray(Charsets.UTF_8)),
                    TarTestEntry(name = "alias.txt", typeFlag = '1', linkName = "orig.txt"),
                    TarTestEntry(name = "alias.txt", typeFlag = '0', content = "overwritten-alias".toByteArray(Charsets.UTF_8)),
                    // Case 2: overwrite the original file; hardlink alias must stay untouched.
                    TarTestEntry(name = "src.txt", typeFlag = '0', content = "source-v1".toByteArray(Charsets.UTF_8)),
                    TarTestEntry(name = "peer.txt", typeFlag = '1', linkName = "src.txt"),
                    TarTestEntry(name = "src.txt", typeFlag = '0', content = "source-v2".toByteArray(Charsets.UTF_8))
                )
            )

            TarGzExtractor.extractStream(ByteArrayInputStream(archive), destDir, freshDir = true)

            assertEquals("original", File(destDir, "orig.txt").readText(Charsets.UTF_8))
            assertEquals("overwritten-alias", File(destDir, "alias.txt").readText(Charsets.UTF_8))
            assertEquals("source-v2", File(destDir, "src.txt").readText(Charsets.UTF_8))
            assertEquals("source-v1", File(destDir, "peer.txt").readText(Charsets.UTF_8))
        } finally {
            deleteRecursivelyNoFollow(sandboxRoot)
        }
    }

    private data class TarTestEntry(
        val name: String,
        val typeFlag: Char,
        val content: ByteArray = ByteArray(0),
        val linkName: String = ""
    )

    private fun buildTarGz(entries: List<TarTestEntry>): ByteArray {
        val tarOut = ByteArrayOutputStream()
        for (entry in entries) {
            writeTarEntry(tarOut, entry)
        }
        // Two 512-byte zero blocks mark end-of-archive.
        tarOut.write(ByteArray(1024))

        return gzipBytes(tarOut.toByteArray())
    }

    private fun writeTarEntry(tarOut: ByteArrayOutputStream, entry: TarTestEntry) {
        val header = ByteArray(512)
        writeAscii(header, 0, 100, entry.name)
        writeAscii(header, 100, 8, if (entry.typeFlag == '5') "0000755\u0000" else "0000644\u0000")
        writeAscii(header, 108, 8, "0000000\u0000")
        writeAscii(header, 116, 8, "0000000\u0000")
        val sizeOctal = entry.content.size.toLong().toString(8).padStart(11, '0') + "\u0000"
        writeAscii(header, 124, 12, sizeOctal)
        writeAscii(header, 136, 12, "00000000000\u0000")
        for (i in 148 until 156) header[i] = ' '.code.toByte()
        header[156] = entry.typeFlag.code.toByte()
        if (entry.linkName.isNotEmpty()) {
            writeAscii(header, 157, 100, entry.linkName)
        }
        writeAscii(header, 257, 6, "ustar\u0000")
        writeAscii(header, 263, 2, "00")

        var checksum = 0
        for (b in header) checksum += (b.toInt() and 0xFF)
        val checksumStr = checksum.toString(8).padStart(6, '0') + "\u0000 "
        writeAscii(header, 148, 8, checksumStr)

        tarOut.write(header)
        if (entry.content.isNotEmpty()) {
            tarOut.write(entry.content)
            val rem = entry.content.size % 512
            if (rem != 0) {
                tarOut.write(ByteArray(512 - rem))
            }
        }
    }

    private fun gzipBytes(raw: ByteArray): ByteArray {
        val gzOut = ByteArrayOutputStream()
        GZIPOutputStream(gzOut).use { it.write(raw) }
        return gzOut.toByteArray()
    }

    private fun writeAscii(buf: ByteArray, off: Int, maxLen: Int, value: String) {
        val bytes = value.toByteArray(Charsets.UTF_8)
        val count = minOf(bytes.size, maxLen)
        System.arraycopy(bytes, 0, buf, off, count)
    }

    private fun deleteRecursivelyNoFollow(file: File) {
        val path = file.toPath()
        if (!Files.exists(path, java.nio.file.LinkOption.NOFOLLOW_LINKS)) return
        if (!Files.isSymbolicLink(path) && Files.isDirectory(path)) {
            file.listFiles()?.forEach { deleteRecursivelyNoFollow(it) }
        }
        Files.deleteIfExists(path)
    }
}
