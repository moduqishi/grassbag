package dev.grassbag.grassbag

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.BufferedInputStream
import java.io.ByteArrayInputStream
import java.io.EOFException

class PhoneControlHttpAndShellTest {

    private fun streamOf(raw: String): BufferedInputStream =
        BufferedInputStream(ByteArrayInputStream(raw.toByteArray(Charsets.UTF_8)))

    @Test
    fun `readHttpRequest parses standard Content-Length request`() {
        val body = """{"tool":"phone_apps","args":{}}"""
        val raw = "POST /v1/tool?foo=1 HTTP/1.1\r\n" +
            "Host: localhost\r\n" +
            "Authorization: Bearer tok123\r\n" +
            "Content-Length: ${body.toByteArray(Charsets.UTF_8).size}\r\n\r\n$body"
        val req = PhoneControlDaemon.readHttpRequest(streamOf(raw))
        assertNotNull(req)
        assertEquals("POST", req!!.method)
        assertEquals("/v1/tool", req.path)
        assertEquals("Bearer tok123", req.headers["authorization"])
        assertEquals(body, req.body)
    }

    @Test
    fun `readHttpRequest parses chunked transfer encoding cleanly`() {
        val raw = "POST /v1/keepalive HTTP/1.1\r\n" +
            "Transfer-Encoding: chunked\r\n\r\n" +
            "5;ext=1\r\n{\"a\":\r\n" +
            "4\r\n123}\r\n" +
            "0\r\n\r\n"
        val req = PhoneControlDaemon.readHttpRequest(streamOf(raw))
        assertNotNull(req)
        assertEquals("""{"a":123}""", req!!.body)
    }

    @Test
    fun `readHttpRequest blocks Long MAX_VALUE chunked integer overflow attack`() {
        val raw = "POST /v1/tool HTTP/1.1\r\n" +
            "Transfer-Encoding: chunked\r\n\r\n" +
            "1\r\n{\r\n" +
            "7fffffffffffffff\r\n" +
            "0\r\n\r\n"
        try {
            PhoneControlDaemon.readHttpRequest(streamOf(raw))
            fail("Expected IllegalArgumentException for overflowing chunk size")
        } catch (e: IllegalArgumentException) {
            assertEquals("payload_too_large", e.message)
        }
    }

    @Test
    fun `readHttpRequest rejects oversized Content-Length and truncated bodies`() {
        val huge = "POST /v1/tool HTTP/1.1\r\nContent-Length: 99999999\r\n\r\n"
        try {
            PhoneControlDaemon.readHttpRequest(streamOf(huge))
            fail("Expected IllegalArgumentException for oversized Content-Length")
        } catch (e: IllegalArgumentException) {
            assertEquals("payload_too_large", e.message)
        }

        val neg = "POST /v1/tool HTTP/1.1\r\nContent-Length: -5\r\n\r\n"
        try {
            PhoneControlDaemon.readHttpRequest(streamOf(neg))
            fail("Expected IllegalArgumentException for negative Content-Length")
        } catch (e: IllegalArgumentException) {
            assertEquals("payload_too_large", e.message)
        }

        val truncated = "POST /v1/tool HTTP/1.1\r\nContent-Length: 20\r\n\r\nshort"
        try {
            PhoneControlDaemon.readHttpRequest(streamOf(truncated))
            fail("Expected EOFException for truncated body")
        } catch (_: EOFException) {
            // expected
        }
    }

    @Test
    fun `shellQuote preserves inner class dollar signs and neutralizes shell metacharacters`() {
        assertEquals(
            "'com.example/.MainActivity\$SubActivity'",
            PhoneControlDaemon.shellQuote("com.example/.MainActivity\$SubActivity")
        )
        assertEquals(
            "'a'\\''b; rm -rf /'",
            PhoneControlDaemon.shellQuote("a'b; rm -rf /")
        )
        assertTrue(PhoneControlDaemon.constantTimeEquals("Bearer secret", "Bearer secret"))
        assertFalse(PhoneControlDaemon.constantTimeEquals("Bearer secret", "Bearer SECRET"))
    }
}
