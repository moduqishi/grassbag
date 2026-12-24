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
import java.nio.file.LinkOption
import java.nio.file.Paths
import java.security.MessageDigest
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
    fun `SafetyGate handles CJK mixed OTP codes and short secret tokens without false positives`() {
        // Positive CJK/English mixed OTP redaction cases (JDK 17+ Unicode \b regression guard).
        assertEquals(
            "您的验证码是[REDACTED_CODE]，5分钟内有效",
            SafetyGate.sanitizeNotificationText("com.android.mms", "您的验证码是849201，5分钟内有效")
        )
        assertEquals(
            "验证码[REDACTED_CODE]",
            SafetyGate.sanitizeNotificationText("com.android.mms", "验证码492817")
        )
        assertEquals(
            "您的OTP是[REDACTED_CODE]",
            SafetyGate.sanitizeNotificationText("com.android.mms", "您的OTP是492817")
        )
        assertEquals(
            "请输入PIN码[REDACTED_CODE]",
            SafetyGate.sanitizeNotificationText("com.android.mms", "请输入PIN码1234")
        )
        assertEquals(
            "卡片CVV码[REDACTED_CODE]",
            SafetyGate.sanitizeNotificationText("com.android.mms", "卡片CVV码3892")
        )
        assertEquals(
            "安全CVC码[REDACTED_CODE]",
            SafetyGate.sanitizeNotificationText("com.android.mms", "安全CVC码4567")
        )

        // Positive CJK/English mixed sensitive input node detection cases.
        assertTrue(SafetyGate.isSensitiveNode(isPassword = false, text = null, hint = "请输入PIN码", viewId = null))
        assertTrue(SafetyGate.isSensitiveNode(isPassword = false, text = "您的OTP是492817", hint = null, viewId = null))
        assertTrue(SafetyGate.isSensitiveNode(isPassword = false, text = null, hint = "卡片CVV码", viewId = null))
        assertTrue(SafetyGate.isSensitiveNode(isPassword = false, text = null, hint = "安全CVC码", viewId = null))
        assertTrue(SafetyGate.isSensitiveNode(isPassword = false, text = null, hint = "验证码492817", viewId = null))

        // Negative anti-false-positive cases: normal English words containing "pin".
        assertFalse(SafetyGate.isSensitiveNode(isPassword = false, text = "opinion", hint = null, viewId = null))
        assertFalse(SafetyGate.isSensitiveNode(isPassword = false, text = null, hint = "spinning", viewId = null))
        assertEquals(
            "opinion",
            SafetyGate.sanitizeNotificationText("com.example.chat", "opinion")
        )
        assertEquals(
            "spinning",
            SafetyGate.sanitizeNotificationText("com.example.chat", "spinning")
        )
        assertEquals(
            "Share your opinion 1234",
            SafetyGate.sanitizeNotificationText("com.example.chat", "Share your opinion 1234")
        )
        assertEquals(
            "Wheel spinning 5678",
            SafetyGate.sanitizeNotificationText("com.example.chat", "Wheel spinning 5678")
        )

        // Negative anti-false-positive cases: alphanumeric tokens and 9+ digit sequences must not be partially redacted.
        assertEquals(
            "您的验证码是ab1234cd",
            SafetyGate.sanitizeNotificationText("com.android.mms", "您的验证码是ab1234cd")
        )
        assertEquals(
            "您的验证码是123456789",
            SafetyGate.sanitizeNotificationText("com.android.mms", "您的验证码是123456789")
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

    @Test
    fun `TarGzExtractor enforces uncompressed total single-file and entry-count quotas with cleanup`() {
        val sandboxRoot = Files.createTempDirectory("targz-quota-test").toFile()
        try {
            // 1. Total uncompressed bytes bomb across multiple files (freshDir = true cleans destDir).
            val destTotalFresh = File(sandboxRoot, "dest-total-fresh").apply { mkdirs() }
            val multiFileBomb = buildTarGz(
                listOf(
                    TarTestEntry(name = "a.bin", typeFlag = '0', content = ByteArray(600) { 'A'.code.toByte() }),
                    TarTestEntry(name = "b.bin", typeFlag = '0', content = ByteArray(600) { 'B'.code.toByte() })
                )
            )
            try {
                TarGzExtractor.extractStream(
                    compressedStream = ByteArrayInputStream(multiFileBomb),
                    destDir = destTotalFresh,
                    freshDir = true,
                    maxUncompressedBytes = 1000L
                )
                fail("Expected IOException when total uncompressed bytes exceed quota")
            } catch (e: IOException) {
                assertTrue("Unexpected message: ${e.message}", e.message?.contains("max uncompressed") == true)
            }
            assertFalse("freshDir should clean up on quota breach", File(destTotalFresh, "a.bin").exists())
            assertFalse(File(destTotalFresh, "b.bin").exists())

            // 1b. Non-fresh extraction breaching quota cleans up newly created files while preserving existing files.
            val destTotalOverlay = File(sandboxRoot, "dest-total-overlay").apply { mkdirs() }
            val existingKeep = File(destTotalOverlay, "keep.txt").apply { writeText("keep") }
            try {
                TarGzExtractor.extractStream(
                    compressedStream = ByteArrayInputStream(multiFileBomb),
                    destDir = destTotalOverlay,
                    freshDir = false,
                    maxUncompressedBytes = 1000L
                )
                fail("Expected IOException on non-fresh total quota breach")
            } catch (e: IOException) {
                assertTrue("Unexpected message: ${e.message}", e.message?.contains("max uncompressed") == true)
            }
            assertEquals("keep", existingKeep.readText(Charsets.UTF_8))
            assertFalse("Newly created partial file must be cleaned up", File(destTotalOverlay, "a.bin").exists())
            assertFalse(File(destTotalOverlay, "b.bin").exists())

            // 2. Single file size quota rejection.
            val destSingle = File(sandboxRoot, "dest-single").apply { mkdirs() }
            val oversizedSingle = buildTarGz(
                listOf(
                    TarTestEntry(name = "big.bin", typeFlag = '0', content = ByteArray(512) { 'X'.code.toByte() })
                )
            )
            try {
                TarGzExtractor.extractStream(
                    compressedStream = ByteArrayInputStream(oversizedSingle),
                    destDir = destSingle,
                    freshDir = true,
                    maxSingleFileBytes = 256L
                )
                fail("Expected IOException when single file exceeds maxSingleFileBytes")
            } catch (e: IOException) {
                assertTrue("Unexpected message: ${e.message}", e.message?.contains("max single file") == true)
            }
            assertFalse(File(destSingle, "big.bin").exists())

            // 3. Entry count quota rejection.
            val destEntries = File(sandboxRoot, "dest-entries").apply { mkdirs() }
            val manyEntries = buildTarGz(
                listOf(
                    TarTestEntry(name = "f1.txt", typeFlag = '0', content = "1".toByteArray()),
                    TarTestEntry(name = "f2.txt", typeFlag = '0', content = "2".toByteArray()),
                    TarTestEntry(name = "f3.txt", typeFlag = '0', content = "3".toByteArray()),
                    TarTestEntry(name = "f4.txt", typeFlag = '0', content = "4".toByteArray())
                )
            )
            try {
                TarGzExtractor.extractStream(
                    compressedStream = ByteArrayInputStream(manyEntries),
                    destDir = destEntries,
                    freshDir = true,
                    maxEntries = 3
                )
                fail("Expected IOException when entry count exceeds maxEntries")
            } catch (e: IOException) {
                assertTrue("Unexpected message: ${e.message}", e.message?.contains("max entry limit") == true)
            }
            assertFalse(File(destEntries, "f1.txt").exists())
        } finally {
            deleteRecursivelyNoFollow(sandboxRoot)
        }
    }

    @Test
    fun `TarGzExtractor blocks trailing gzip bomb via maxTrailingDrainBytes`() {
        val sandboxRoot = Files.createTempDirectory("targz-trailing-drain-test").toFile()
        try {
            val rawTar = ByteArrayOutputStream()
            writeTarEntry(
                rawTar,
                TarTestEntry(name = "ok.txt", typeFlag = '0', content = "ok".toByteArray(Charsets.UTF_8))
            )
            // Standard 512-byte zero EOF block followed by a large trailing zero stream inside gzip.
            rawTar.write(ByteArray(512))
            rawTar.write(ByteArray(8192))
            val trailingBomb = gzipBytes(rawTar.toByteArray())

            val destDir = File(sandboxRoot, "dest-trailing").apply { mkdirs() }
            try {
                TarGzExtractor.extractStream(
                    compressedStream = ByteArrayInputStream(trailingBomb),
                    destDir = destDir,
                    freshDir = true,
                    maxTrailingDrainBytes = 1024L
                )
                fail("Expected IOException when trailing gzip drain exceeds maxTrailingDrainBytes")
            } catch (e: IOException) {
                assertTrue("Unexpected message: ${e.message}", e.message?.contains("max drain limit") == true)
            }
            assertFalse("freshDir must be cleaned on trailing drain bomb", File(destDir, "ok.txt").exists())

            // Same archive succeeds when maxTrailingDrainBytes is large enough.
            val destOk = File(sandboxRoot, "dest-ok").apply { mkdirs() }
            TarGzExtractor.extractStream(
                compressedStream = ByteArrayInputStream(trailingBomb),
                destDir = destOk,
                freshDir = true,
                maxTrailingDrainBytes = 16 * 1024L
            )
            assertEquals("ok", File(destOk, "ok.txt").readText(Charsets.UTF_8))
        } finally {
            deleteRecursivelyNoFollow(sandboxRoot)
        }
    }

    @Test
    fun `TarGzExtractor counts linkOrCopy fallback copies toward uncompressed and single-file quotas`() {
        val sandboxRoot = Files.createTempDirectory("targz-linkorcopy-quota-test").toFile()
        try {
            // 1. Immediate hardlink fallback copy exceeds total uncompressed byte quota.
            val immediateArchive = buildTarGz(
                listOf(
                    TarTestEntry(name = "orig.bin", typeFlag = '0', content = ByteArray(600) { 'Z'.code.toByte() }),
                    TarTestEntry(name = "copy1.bin", typeFlag = '1', linkName = "orig.bin"),
                    TarTestEntry(name = "copy2.bin", typeFlag = '1', linkName = "orig.bin")
                )
            )
            val destImm = File(sandboxRoot, "dest-imm").apply { mkdirs() }
            try {
                TarGzExtractor.extractStreamWithOptions(
                    compressedStream = ByteArrayInputStream(immediateArchive),
                    destDir = destImm,
                    freshDir = true,
                    maxUncompressedBytes = 1000L,
                    allowHardlinks = false
                )
                fail("Expected IOException when linkOrCopy fallback copy exceeds maxUncompressedBytes")
            } catch (e: IOException) {
                assertTrue("Unexpected message: ${e.message}", e.message?.contains("max uncompressed") == true)
            }
            assertFalse(File(destImm, "orig.bin").exists())
            assertFalse(File(destImm, "copy1.bin").exists())

            // 2. Deferred hardlink fallback copy exceeds total uncompressed byte quota.
            val deferredArchive = buildTarGz(
                listOf(
                    TarTestEntry(name = "later_copy.bin", typeFlag = '1', linkName = "target.bin"),
                    TarTestEntry(name = "target.bin", typeFlag = '0', content = ByteArray(600) { 'Y'.code.toByte() })
                )
            )
            val destDef = File(sandboxRoot, "dest-def").apply { mkdirs() }
            try {
                TarGzExtractor.extractStreamWithOptions(
                    compressedStream = ByteArrayInputStream(deferredArchive),
                    destDir = destDef,
                    freshDir = true,
                    maxUncompressedBytes = 1000L,
                    allowHardlinks = false
                )
                fail("Expected IOException when deferred linkOrCopy fallback copy exceeds maxUncompressedBytes")
            } catch (e: IOException) {
                assertTrue("Unexpected message: ${e.message}", e.message?.contains("max uncompressed") == true)
            }
            assertFalse(File(destDef, "target.bin").exists())
            assertFalse(File(destDef, "later_copy.bin").exists())

            // 3. Within quota, fallback copy succeeds with exact content.
            val destOk = File(sandboxRoot, "dest-ok").apply { mkdirs() }
            TarGzExtractor.extractStreamWithOptions(
                compressedStream = ByteArrayInputStream(deferredArchive),
                destDir = destOk,
                freshDir = true,
                maxUncompressedBytes = 2000L,
                allowHardlinks = false
            )
            assertEquals(600, File(destOk, "target.bin").readBytes().size)
            assertEquals(600, File(destOk, "later_copy.bin").readBytes().size)
        } finally {
            deleteRecursivelyNoFollow(sandboxRoot)
        }
    }

    @Test
    fun `TarGzExtractor skipFully rejects premature EOF and parseOctal rejects invalid chars and overflow`() {
        // 1. Direct skipFully EOF check.
        try {
            TarGzExtractor.skipFully(ByteArrayInputStream(ByteArray(5)), 10L)
            fail("Expected IOException on premature EOF in skipFully")
        } catch (e: IOException) {
            assertTrue("Unexpected message: ${e.message}", e.message?.contains("Unexpected EOF") == true)
        }

        // 2. Truncated archive during skipFully (e.g., skipped entry declaring 1000 bytes with only 100 present).
        val sandboxRoot = Files.createTempDirectory("targz-eof-octal-test").toFile()
        try {
            val truncatedSkipTar = ByteArrayOutputStream()
            val skipHeader = buildRawTarHeader(name = "devnode", typeFlag = '3', sizeField = "00000001750\u0000") // 1000 bytes
            truncatedSkipTar.write(skipHeader)
            truncatedSkipTar.write(ByteArray(100)) // premature EOF!
            val truncatedSkipGz = gzipBytes(truncatedSkipTar.toByteArray())

            val destSkip = File(sandboxRoot, "dest-skip").apply { mkdirs() }
            try {
                TarGzExtractor.extractStream(ByteArrayInputStream(truncatedSkipGz), destSkip, freshDir = true)
                fail("Expected IOException on truncated skipped entry payload")
            } catch (e: IOException) {
                assertTrue("Unexpected message: ${e.message}", e.message?.contains("Unexpected EOF") == true)
            }

            // 3. parseOctal valid inputs (leading/trailing spaces, NUL padding, max Long, base-256).
            assertEquals(0x1A4L, TarGzExtractor.parseOctal("0000644\u0000".toByteArray(), 0, 8))
            assertEquals(0x1EDL, TarGzExtractor.parseOctal("  0755 \u0000".toByteArray(), 0, 8))
            assertEquals(0L, TarGzExtractor.parseOctal("\u0000\u0000\u0000\u0000\u0000\u0000\u0000\u0000".toByteArray(), 0, 8))
            assertEquals(0L, TarGzExtractor.parseOctal("        ".toByteArray(), 0, 8))
            assertEquals(Long.MAX_VALUE, TarGzExtractor.parseOctal("777777777777777777777".toByteArray(), 0, 21))
            val validBase256 = ByteArray(12).apply {
                this[0] = 0x80.toByte()
                this[11] = 0x2A
            }
            assertEquals(42L, TarGzExtractor.parseOctal(validBase256, 0, 12))

            // 4. parseOctal rejects non-octal characters.
            val invalidOctalSamples = listOf(
                "0000008\u0000",
                "00192\u0000\u0000\u0000",
                "-000001\u0000",
                "0000abc\u0000",
                "0064 4\u0000\u0000"
            )
            for (sample in invalidOctalSamples) {
                try {
                    val raw = sample.toByteArray(Charsets.UTF_8)
                    TarGzExtractor.parseOctal(raw, 0, raw.size)
                    fail("Expected IOException for invalid octal sample: $sample")
                } catch (_: IOException) {
                    // expected
                }
            }

            // 5. parseOctal rejects Long overflow (22 octal digits > Long.MAX_VALUE).
            val overflowOctal = "1000000000000000000000".toByteArray(Charsets.UTF_8)
            try {
                TarGzExtractor.parseOctal(overflowOctal, 0, overflowOctal.size)
                fail("Expected IOException on octal Long overflow")
            } catch (e: IOException) {
                assertTrue("Unexpected message: ${e.message}", e.message?.contains("overflow") == true)
            }

            // 6. End-to-end tar header with invalid octal digit '8' in size field is rejected.
            val badOctalTar = ByteArrayOutputStream()
            badOctalTar.write(buildRawTarHeader(name = "bad.txt", typeFlag = '0', sizeField = "00000000008\u0000"))
            badOctalTar.write(ByteArray(1024))
            val destBadOctal = File(sandboxRoot, "dest-bad-octal").apply { mkdirs() }
            try {
                TarGzExtractor.extractStream(ByteArrayInputStream(gzipBytes(badOctalTar.toByteArray())), destBadOctal)
                fail("Expected IOException for invalid octal size in tar header")
            } catch (_: IOException) {
                // expected
            }
        } finally {
            deleteRecursivelyNoFollow(sandboxRoot)
        }
    }

    @Test
    fun `TarGzExtractor rejects pre-existing symlinks and regular files blocking directories or overwrite targets`() {
        val sandboxRoot = Files.createTempDirectory("targz-nofollow-conflict-test").toFile()
        try {
            val outsideDir = File(sandboxRoot, "outside").apply { mkdirs() }
            val outsideSecret = File(outsideDir, "secret.txt").apply { writeText("untouched") }

            // 1. Pre-existing regular file blocking a directory entry and a nested file entry.
            val destFileBlock = File(sandboxRoot, "dest-file-block").apply { mkdirs() }
            val blocker = File(destFileBlock, "blocker").apply { writeText("i-am-a-file") }

            val dirOverFileArchive = buildTarGz(listOf(TarTestEntry(name = "blocker/", typeFlag = '5')))
            try {
                TarGzExtractor.extractStream(ByteArrayInputStream(dirOverFileArchive), destFileBlock, freshDir = false)
                fail("Expected IOException when directory entry collides with existing regular file")
            } catch (_: IOException) {
                // expected
            }
            assertTrue(blocker.isFile)
            assertEquals("i-am-a-file", blocker.readText(Charsets.UTF_8))

            val nestedOverFileArchive = buildTarGz(
                listOf(TarTestEntry(name = "blocker/child.txt", typeFlag = '0', content = "x".toByteArray()))
            )
            try {
                TarGzExtractor.extractStream(ByteArrayInputStream(nestedOverFileArchive), destFileBlock, freshDir = false)
                fail("Expected IOException when parent directory segment is an existing regular file")
            } catch (_: IOException) {
                // expected
            }
            assertTrue(blocker.isFile)

            // 2. Pre-existing internal symlink blocking directory creation/traversal.
            val destSymDir = File(sandboxRoot, "dest-sym-dir").apply { mkdirs() }
            val realSub = File(destSymDir, "real_sub").apply { mkdirs() }
            Files.createSymbolicLink(File(destSymDir, "sym_sub").toPath(), realSub.toPath())

            val fileThroughInternalSym = buildTarGz(
                listOf(TarTestEntry(name = "sym_sub/injected.txt", typeFlag = '0', content = "pwn".toByteArray()))
            )
            try {
                TarGzExtractor.extractStream(ByteArrayInputStream(fileThroughInternalSym), destSymDir, freshDir = false)
                fail("Expected IOException when traversing pre-existing symlink as directory")
            } catch (_: IOException) {
                // expected
            }
            assertFalse(File(realSub, "injected.txt").exists())

            // 3. Pre-existing symlink at regular-file target (both freshDir = false and freshDir = true) must be rejected.
            val overwriteArchive = buildTarGz(
                listOf(TarTestEntry(name = "victim.txt", typeFlag = '0', content = "OVERWRITTEN".toByteArray()))
            )
            val destSymTargetNonFresh = File(sandboxRoot, "dest-sym-target-nonfresh").apply { mkdirs() }
            Files.createSymbolicLink(File(destSymTargetNonFresh, "victim.txt").toPath(), outsideSecret.toPath())
            try {
                TarGzExtractor.extractStream(ByteArrayInputStream(overwriteArchive), destSymTargetNonFresh, freshDir = false)
                fail("Expected IOException when overwriting pre-existing symlink (freshDir=false)")
            } catch (_: IOException) {
                // expected
            }
            assertEquals("untouched", outsideSecret.readText(Charsets.UTF_8))

            val destSymTargetFresh = File(sandboxRoot, "dest-sym-target-fresh").apply { mkdirs() }
            Files.createSymbolicLink(File(destSymTargetFresh, "victim.txt").toPath(), outsideSecret.toPath())
            try {
                TarGzExtractor.extractStream(ByteArrayInputStream(overwriteArchive), destSymTargetFresh, freshDir = true)
                fail("Expected IOException when overwriting pre-existing symlink (freshDir=true)")
            } catch (_: IOException) {
                // expected
            }
            assertEquals("untouched", outsideSecret.readText(Charsets.UTF_8))
        } finally {
            deleteRecursivelyNoFollow(sandboxRoot)
        }
    }

    @Test
    fun `TarGzExtractor stages non-fresh verified overlays so SHA-256 mismatch leaves destination untouched`() {
        val sandboxRoot = Files.createTempDirectory("targz-overlay-sha-test").toFile()
        try {
            val destDir = File(sandboxRoot, "ubuntu-24.04.5").apply { mkdirs() }
            val existingFile = File(destDir, "usr/bin/existing.txt").apply {
                parentFile?.mkdirs()
                writeText("original-v1")
            }
            val keepFile = File(destDir, "usr/bin/keep.txt").apply {
                writeText("keep-me")
            }

            val overlayArchive = buildTarGz(
                listOf(
                    TarTestEntry(name = "usr/bin/existing.txt", typeFlag = '0', content = "updated-v2".toByteArray()),
                    TarTestEntry(name = "usr/lib/android-sdk/platform-tools/adb", typeFlag = '0', content = "adb-elf".toByteArray()),
                    TarTestEntry(name = "usr/bin/adb", typeFlag = '2', linkName = "../lib/android-sdk/platform-tools/adb")
                )
            )
            val goodSha = sha256Hex(overlayArchive)
            val badSha = "0".repeat(64)

            // 1. Mismatched SHA-256 on freshDir = false must fail with ZERO pollution of destDir.
            try {
                TarGzExtractor.extractStream(
                    compressedStream = ByteArrayInputStream(overlayArchive),
                    destDir = destDir,
                    expectedSha256 = badSha,
                    totalCompressedBytes = overlayArchive.size.toLong(),
                    freshDir = false
                )
                fail("Expected IOException on SHA-256 mismatch for non-fresh overlay")
            } catch (e: IOException) {
                assertTrue("Unexpected message: ${e.message}", e.message?.contains("SHA-256 mismatch") == true)
            }
            assertEquals("original-v1", existingFile.readText(Charsets.UTF_8))
            assertEquals("keep-me", keepFile.readText(Charsets.UTF_8))
            assertFalse(File(destDir, "usr/lib/android-sdk/platform-tools/adb").exists())
            assertFalse(Files.exists(File(destDir, "usr/bin/adb").toPath(), LinkOption.NOFOLLOW_LINKS))
            assertEquals(
                "No leftover staging directories should remain after SHA failure",
                emptyList<String>(),
                sandboxRoot.list()?.filter { it.contains(".stage-") } ?: emptyList<String>()
            )

            // 2. Staged overlay merge rejects pre-existing symlink target before mutating any file in destDir.
            val outsideSecret = File(sandboxRoot, "outside-secret.txt").apply { writeText("secret") }
            val conflictDest = File(sandboxRoot, "ubuntu-conflict").apply { mkdirs() }
            val conflictExisting = File(conflictDest, "usr/bin/existing.txt").apply {
                parentFile?.mkdirs()
                writeText("stay-v1")
            }
            val adbParent = File(conflictDest, "usr/lib/android-sdk/platform-tools").apply { mkdirs() }
            Files.createSymbolicLink(File(adbParent, "adb").toPath(), outsideSecret.toPath())
            try {
                TarGzExtractor.extractStream(
                    compressedStream = ByteArrayInputStream(overlayArchive),
                    destDir = conflictDest,
                    expectedSha256 = goodSha,
                    totalCompressedBytes = overlayArchive.size.toLong(),
                    freshDir = false
                )
                fail("Expected IOException when staged overlay targets a pre-existing symlink")
            } catch (_: IOException) {
                // expected
            }
            assertEquals("secret", outsideSecret.readText(Charsets.UTF_8))
            assertEquals("stay-v1", conflictExisting.readText(Charsets.UTF_8))
            assertEquals(
                "No leftover staging directories should remain after merge conflict",
                emptyList<String>(),
                sandboxRoot.list()?.filter { it.contains(".stage-") } ?: emptyList<String>()
            )

            // 3. Valid SHA-256 merges cleanly into destDir while preserving unrelated files and symlinks.
            TarGzExtractor.extractStream(
                compressedStream = ByteArrayInputStream(overlayArchive),
                destDir = destDir,
                expectedSha256 = goodSha,
                totalCompressedBytes = overlayArchive.size.toLong(),
                freshDir = false
            )
            assertEquals("updated-v2", existingFile.readText(Charsets.UTF_8))
            assertEquals("keep-me", keepFile.readText(Charsets.UTF_8))
            assertEquals("adb-elf", File(destDir, "usr/lib/android-sdk/platform-tools/adb").readText(Charsets.UTF_8))
            val adbLink = File(destDir, "usr/bin/adb").toPath()
            assertTrue(Files.isSymbolicLink(adbLink))
            assertEquals(Paths.get("../lib/android-sdk/platform-tools/adb"), Files.readSymbolicLink(adbLink))
            assertEquals(
                "No leftover staging directories should remain after successful merge",
                emptyList<String>(),
                sandboxRoot.list()?.filter { it.contains(".stage-") } ?: emptyList<String>()
            )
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

    private fun buildRawTarHeader(name: String, typeFlag: Char, sizeField: String): ByteArray {
        val header = ByteArray(512)
        writeAscii(header, 0, 100, name)
        writeAscii(header, 100, 8, "0000644\u0000")
        writeAscii(header, 108, 8, "0000000\u0000")
        writeAscii(header, 116, 8, "0000000\u0000")
        writeAscii(header, 124, 12, sizeField)
        writeAscii(header, 136, 12, "00000000000\u0000")
        for (i in 148 until 156) header[i] = ' '.code.toByte()
        header[156] = typeFlag.code.toByte()
        writeAscii(header, 257, 6, "ustar\u0000")
        writeAscii(header, 263, 2, "00")
        var checksum = 0
        for (b in header) checksum += (b.toInt() and 0xFF)
        val checksumStr = checksum.toString(8).padStart(6, '0') + "\u0000 "
        writeAscii(header, 148, 8, checksumStr)
        return header
    }

    private fun sha256Hex(bytes: ByteArray): String =
        MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }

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
