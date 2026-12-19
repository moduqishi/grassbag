package dev.grassbag.grassbag

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class WebViewCookieBridgePolicyTest {

    @Test
    fun `allows valid http and https urls with multiple cookie pairs`() {
        val cases = listOf(
            Triple("https://example.com/app", "example.com", true),
            Triple("http://127.0.0.1:8080/preview", "127.0.0.1", false),
            Triple("HTTPS://SSO.EXAMPLE.COM/callback?code=1", "SSO.EXAMPLE.COM", true),
            Triple("  http://localhost:3000/  ", "localhost", false),
        )

        val header = "session=abc123; token=base64==; cleared=; \t theme = dark "
        val expectedPairs = listOf(
            GrassBagBridgePlugin.Companion.WebViewCookiePair("session", "abc123"),
            GrassBagBridgePlugin.Companion.WebViewCookiePair("token", "base64=="),
            GrassBagBridgePlugin.Companion.WebViewCookiePair("cleared", ""),
            GrassBagBridgePlugin.Companion.WebViewCookiePair("theme", "dark"),
        )

        for ((rawUrl, expectedHost, expectedSecure) in cases) {
            val validatedUrl = GrassBagBridgePlugin.validateWebViewCookieUrl(rawUrl)
            assertNotNull("Expected valid cookie URL: $rawUrl", validatedUrl)
            assertEquals(expectedHost, validatedUrl!!.host)
            assertEquals(expectedSecure, validatedUrl.isSecure)

            val request = GrassBagBridgePlugin.validateWebViewCookieSetRequest(rawUrl, header)
            assertNotNull("Expected valid cookie set request for: $rawUrl", request)
            assertEquals(rawUrl.trim(), request!!.url)
            assertEquals(expectedHost, request.host)
            assertEquals(expectedSecure, request.isSecure)
            assertEquals(expectedPairs, request.pairs)
        }
    }

    @Test
    fun `filters RFC 6265 Set-Cookie attributes case-insensitively and empty cookie names`() {
        val header = listOf(
            "sid=real_value",
            "Path=/admin",
            "path=/",
            "Domain=.evil.example",
            "DOMAIN=example.com",
            "Expires=Wed, 21 Oct 2026 07:28:00 GMT",
            "Max-Age=3600",
            "SameSite=None",
            "Priority=High",
            "HttpOnly",
            "HttpOnly=true",
            "Secure",
            "secure=1",
            "Partitioned",
            "PARTITIONED=true",
            "=empty_name_1",
            "   =empty_name_2",
            "malformed_no_equals",
            "prefs=compact",
        ).joinToString("; ")

        val pairs = GrassBagBridgePlugin.parseWebViewCookieHeader(header)
        assertEquals(
            listOf(
                GrassBagBridgePlugin.Companion.WebViewCookiePair("sid", "real_value"),
                GrassBagBridgePlugin.Companion.WebViewCookiePair("prefs", "compact"),
            ),
            pairs,
        )

        val request = GrassBagBridgePlugin.validateWebViewCookieSetRequest("https://example.com/", header)
        assertNotNull(request)
        assertTrue(request!!.isSecure)
        assertEquals(pairs, request.pairs)
    }

    @Test
    fun `rejects non-http schemes and empty or malformed hosts`() {
        val blockedUrls = listOf(
            null,
            "",
            "   ",
            "file:///etc/passwd",
            "javascript:alert(1)",
            "data:text/html,<h1>x</h1>",
            "ftp://example.com/file",
            "mailto:test@example.com",
            "ws://example.com/socket",
            "wss://example.com/socket",
            "about:blank",
            "https:///missing-host",
            "http://",
            "https://:8443/path",
            "https://example.com/a b",
            "https://example.com/a\\b",
        )

        for (rawUrl in blockedUrls) {
            assertNull("Expected URL rejection: $rawUrl", GrassBagBridgePlugin.validateWebViewCookieUrl(rawUrl))
            assertNull(
                "Expected setCookies request rejection for URL: $rawUrl",
                GrassBagBridgePlugin.validateWebViewCookieSetRequest(rawUrl, "session=ok"),
            )
        }
    }

    @Test
    fun `rejects control characters in url and cookieHeader`() {
        val controlUrls = listOf(
            "https://example.com/\r\nSet-Cookie: evil=1",
            "https://example.com/\nfoo",
            "https://example.com/\rfoo",
            "https://example.com/\u0000null",
            "https://example.com/\u007Fdel",
        )
        for (url in controlUrls) {
            assertNull("Expected control-char URL rejection: $url", GrassBagBridgePlugin.validateWebViewCookieUrl(url))
            assertNull(
                "Expected control-char request rejection: $url",
                GrassBagBridgePlugin.validateWebViewCookieSetRequest(url, "session=ok"),
            )
        }

        val controlHeaders = listOf(
            "session=ok\r\nSet-Cookie: admin=1",
            "session=ok\nadmin=1",
            "session=ok\radmin=1",
            "session=ok\u0000admin=1",
            "session=ok\u007Fbad",
        )
        for (header in controlHeaders) {
            assertTrue(
                "Expected empty pairs for control-char header",
                GrassBagBridgePlugin.parseWebViewCookieHeader(header).isEmpty(),
            )
            assertNull(
                "Expected null request for control-char header",
                GrassBagBridgePlugin.validateWebViewCookieSetRequest("https://example.com/", header),
            )
        }
    }

    @Test
    fun `returns null request when no effective cookie pairs remain`() {
        val emptyEffectiveHeaders = listOf(
            null,
            "",
            "   ",
            "Path=/; Domain=example.com; Expires=Wed, 21 Oct 2026 07:28:00 GMT; Max-Age=60; SameSite=Lax; Priority=Medium; HttpOnly=true; Secure=true; Partitioned=1",
            "HttpOnly; Secure; Partitioned",
            "=missing_name;   =another_missing",
            ";;;   ;;",
            "no_equals_token",
        )

        for (header in emptyEffectiveHeaders) {
            assertTrue(
                "Expected empty pairs for header: $header",
                GrassBagBridgePlugin.parseWebViewCookieHeader(header).isEmpty(),
            )
            assertNull(
                "Expected null request (so bridge returns false) for header: $header",
                GrassBagBridgePlugin.validateWebViewCookieSetRequest("https://example.com/", header),
            )
        }

        val httpRequest = GrassBagBridgePlugin.validateWebViewCookieSetRequest("http://example.com/", "a=1")
        assertNotNull(httpRequest)
        assertFalse(httpRequest!!.isSecure)
    }
}
