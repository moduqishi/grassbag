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
import java.io.IOException
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference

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
}
