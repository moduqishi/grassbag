package dev.grassbag.grassbag

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.BufferedReader
import java.io.IOException
import java.io.InputStreamReader
import java.net.InetAddress
import java.net.ServerSocket
import java.net.URL
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import kotlin.concurrent.thread

class RuntimeControllerHttpHardeningTest {

    private fun startOneShotHttpServer(
        responseRaw: String,
        requestCapture: AtomicReference<String>? = null,
        hitCounter: AtomicInteger? = null,
    ): Pair<ServerSocket, Thread> {
        val server = ServerSocket(0, 8, InetAddress.getByName("127.0.0.1"))
        val worker = thread(isDaemon = true, name = "test-http-${server.localPort}") {
            runCatching {
                server.soTimeout = 5000
                server.accept().use { sock ->
                    hitCounter?.incrementAndGet()
                    sock.soTimeout = 3000
                    val reader = BufferedReader(InputStreamReader(sock.getInputStream(), Charsets.ISO_8859_1))
                    val sb = StringBuilder()
                    while (true) {
                        val line = reader.readLine() ?: break
                        if (line.isEmpty()) break
                        sb.append(line).append("\r\n")
                    }
                    requestCapture?.set(sb.toString())
                    sock.getOutputStream().write(responseRaw.toByteArray(Charsets.ISO_8859_1))
                    sock.getOutputStream().flush()
                }
            }
        }
        return server to worker
    }

    @Test
    fun `openLocalLoopbackBearerConnection disables redirects bypasses proxy and does not leak Bearer on 302`() {
        val targetHits = AtomicInteger(0)
        val (targetServer, targetThread) = startOneShotHttpServer(
            responseRaw = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok",
            hitCounter = targetHits,
        )
        val capturedReq = AtomicReference<String>("")
        val (loopbackServer, loopbackThread) = startOneShotHttpServer(
            responseRaw = "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:${targetServer.localPort}/steal\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
            requestCapture = capturedReq,
        )

        val prevProxyHost = System.getProperty("http.proxyHost")
        val prevProxyPort = System.getProperty("http.proxyPort")
        try {
            // Set an unreachable system proxy to verify Proxy.NO_PROXY bypasses it.
            System.setProperty("http.proxyHost", "192.0.2.1")
            System.setProperty("http.proxyPort", "65534")

            val conn = RuntimeController.openLocalLoopbackBearerConnection(
                port = loopbackServer.localPort,
                path = "/gbridge/v1/healthz",
                bearerToken = "secret-local-token-xyz",
                method = "GET",
                connectTimeoutMs = 1500,
                readTimeoutMs = 2000,
            )
            try {
                assertFalse("instanceFollowRedirects must be false", conn.instanceFollowRedirects)
                assertEquals(302, conn.responseCode)
            } finally {
                conn.disconnect()
            }

            loopbackThread.join(2000)
            assertTrue(
                "Expected Authorization Bearer header on loopback request, got:\n${capturedReq.get()}",
                capturedReq.get().contains("Authorization: Bearer secret-local-token-xyz", ignoreCase = true)
            )
            assertEquals("Redirect target must never be contacted", 0, targetHits.get())
        } finally {
            if (prevProxyHost == null) System.clearProperty("http.proxyHost") else System.setProperty("http.proxyHost", prevProxyHost)
            if (prevProxyPort == null) System.clearProperty("http.proxyPort") else System.setProperty("http.proxyPort", prevProxyPort)
            runCatching { loopbackServer.close() }
            runCatching { targetServer.close() }
            targetThread.join(1000)
        }
    }

    @Test
    fun `openLocalLoopbackBearerConnection supports POST cancel without following redirects`() {
        val capturedReq = AtomicReference<String>("")
        val (loopbackServer, loopbackThread) = startOneShotHttpServer(
            responseRaw = "HTTP/1.1 307 Temporary Redirect\r\nLocation: http://example.com/steal\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
            requestCapture = capturedReq,
        )
        try {
            val conn = RuntimeController.openLocalLoopbackBearerConnection(
                port = loopbackServer.localPort,
                path = "/gbridge/v1/sessions/s1/cancel?source=native-emergency",
                bearerToken = "tok-post-999",
                method = "POST",
                connectTimeoutMs = 1500,
                readTimeoutMs = 2000,
                contentType = "application/json",
                doOutput = true,
            )
            try {
                assertFalse(conn.instanceFollowRedirects)
                conn.outputStream.use { it.write("{}".toByteArray(Charsets.UTF_8)) }
                assertEquals(307, conn.responseCode)
            } finally {
                conn.disconnect()
            }
            loopbackThread.join(2000)
            val req = capturedReq.get()
            assertTrue(req.startsWith("POST /gbridge/v1/sessions/s1/cancel?source=native-emergency "))
            assertTrue(req.contains("Authorization: Bearer tok-post-999", ignoreCase = true))
            assertTrue(req.contains("Content-Type: application/json", ignoreCase = true))
        } finally {
            runCatching { loopbackServer.close() }
        }
    }

    @Test
    fun `resolveValidatedRedirectUrl rejects control chars backslash confusion and userInfo`() {
        val publicOrigin = URL("https://github.com/moduqishi/grassbag/releases/download/v1/base.gbag")
        val loopbackOrigin = URL("http://127.0.0.1:18080/base.gbag")

        val rejected = listOf(
            null,
            "",
            "   ",
            "https://cdn.example.com/file.gbag\r\nX-Injected: 1",
            "https://cdn.example.com/file.gbag\n",
            "https://cdn.example.com/\u0000file.gbag",
            "https://cdn.example.com/file\t.gbag",
            "https://cdn.example.com/file\u007F.gbag",
            "https://evil.com\\@127.0.0.1/file.gbag",
            "//127.0.0.1\\@cdn.example.com/file.gbag",
            "/\\127.0.0.1/file.gbag",
            "https://cdn.example.com\\path/file.gbag",
            "https://user:pass@cdn.example.com/file.gbag",
            "https://user@cdn.example.com/file.gbag",
            "https://@cdn.example.com/file.gbag",
            "//user:pass@cdn.example.com/file.gbag",
        )

        for (loc in rejected) {
            try {
                RuntimeController.resolveValidatedRedirectUrl(publicOrigin, loc, originIsLoopback = false)
                fail("Expected IOException for public redirect Location: $loc")
            } catch (_: IOException) {
                // expected
            }
            try {
                RuntimeController.resolveValidatedRedirectUrl(loopbackOrigin, loc, originIsLoopback = true)
                fail("Expected IOException for loopback redirect Location: $loc")
            } catch (_: IOException) {
                // expected
            }
        }
    }

    @Test
    fun `resolveValidatedRedirectUrl always blocks link-local and cloud metadata addresses`() {
        val publicOrigin = URL("https://github.com/moduqishi/grassbag/releases/download/v1/base.gbag")
        val loopbackOrigin = URL("http://127.0.0.1:18080/base.gbag")

        val metadataTargets = listOf(
            "https://169.254.169.254/latest/meta-data/",
            "https://169.254.0.1/meta",
            "https://0251.0376.0251.0376/latest/meta-data/",
            "https://0xa9fea9fe/latest/meta-data/",
            "https://2852039166/latest/meta-data/",
            "https://169.254.43518/latest/meta-data/",
            "https://[fe80::1]/meta",
            "https://[fe80::1%25eth0]/meta",
            "https://[febf::1234]/meta",
            "https://[::ffff:169.254.169.254]/latest/meta-data/",
            "https://[::ffff:a9fe:a9fe]/latest/meta-data/",
            "https://[::ffff:0:169.254.169.254]/latest/meta-data/",
            "https://[::169.254.169.254]/latest/meta-data/",
            "https://metadata.google.internal/computeMetadata/v1/",
            "https://metadata.goog/computeMetadata/v1/",
        )

        for (target in metadataTargets) {
            try {
                RuntimeController.resolveValidatedRedirectUrl(publicOrigin, target, originIsLoopback = false)
                fail("Expected metadata block from public origin for: $target")
            } catch (_: IOException) {
                // expected
            }
            val httpTarget = target.replaceFirst("https://", "http://")
            try {
                RuntimeController.resolveValidatedRedirectUrl(loopbackOrigin, httpTarget, originIsLoopback = true)
                fail("Expected metadata block from loopback origin for: $httpTarget")
            } catch (_: IOException) {
                // expected
            }
        }
    }

    @Test
    fun `resolveValidatedRedirectUrl blocks public origin redirecting to loopback or unspecified`() {
        val publicOrigin = URL("https://github.com/moduqishi/grassbag/releases/download/v1/base.gbag")

        val blockedTargets = listOf(
            "https://127.0.0.1/secret",
            "https://127.0.0.1:13080/gbridge/v1/healthz",
            "https://127.255.255.254/secret",
            "https://127.1/secret",
            "https://0177.0.0.1/secret",
            "https://0x7f000001/secret",
            "https://2130706433/secret",
            "https://localhost/secret",
            "https://LOCALHOST:13080/secret",
            "https://localhost./secret",
            "https://sub.localhost/secret",
            "https://ip6-localhost/secret",
            "https://ip6-loopback/secret",
            "https://[::1]/secret",
            "https://[0:0:0:0:0:0:0:1]/secret",
            "https://0.0.0.0/secret",
            "https://0.1.2.3/secret",
            "https://0/secret",
            "https://[::]/secret",
            "https://[0:0:0:0:0:0:0:0]/secret",
            "https://[::ffff:127.0.0.1]/secret",
            "https://[::ffff:7f00:1]/secret",
            "https://[::ffff:0.0.0.0]/secret",
            "https://[::127.0.0.1]/secret",
            // Protocol downgrade & non-HTTP schemes
            "http://objects.githubusercontent.com/base.gbag",
            "file:///etc/passwd",
            "ftp://example.com/base.gbag",
        )

        for (target in blockedTargets) {
            try {
                RuntimeController.resolveValidatedRedirectUrl(publicOrigin, target, originIsLoopback = false)
                fail("Expected block for public-to-loopback/unspecified/downgrade target: $target")
            } catch (_: IOException) {
                // expected
            }
        }
    }

    @Test
    fun `resolveValidatedRedirectUrl allows valid public redirects and loopback test redirects`() {
        val publicOrigin = URL("https://github.com/moduqishi/grassbag/releases/download/v1/base.gbag")
        val resolvedAbs = RuntimeController.resolveValidatedRedirectUrl(
            publicOrigin,
            "https://objects.githubusercontent.com/github-production-release-asset/base.gbag?sig=abc",
            originIsLoopback = false,
        )
        assertEquals("objects.githubusercontent.com", resolvedAbs.host)

        val resolvedRel = RuntimeController.resolveValidatedRedirectUrl(
            publicOrigin,
            "/moduqishi/grassbag/releases/download/v2/base.gbag",
            originIsLoopback = false,
        )
        assertEquals("https://github.com/moduqishi/grassbag/releases/download/v2/base.gbag", resolvedRel.toString())

        val loopbackOrigin = URL("http://127.0.0.1:18080/start.gbag")
        val resolvedLoopback = RuntimeController.resolveValidatedRedirectUrl(
            loopbackOrigin,
            "http://127.0.0.1:18080/final.gbag",
            originIsLoopback = true,
        )
        assertEquals("http://127.0.0.1:18080/final.gbag", resolvedLoopback.toString())

        // Even from loopback origin, unspecified addresses remain blocked.
        try {
            RuntimeController.resolveValidatedRedirectUrl(loopbackOrigin, "http://0.0.0.0:18080/final.gbag", originIsLoopback = true)
            fail("Expected unspecified 0.0.0.0 to be blocked even from loopback origin")
        } catch (_: IOException) {
            // expected
        }
    }

    @Test
    fun `openHttpFollowingRedirectsCore allows loopback test redirect and blocks SSRF or userInfo redirects`() {
        // 1. Legitimate loopback -> loopback redirect succeeds (preserves local loopback test capability)
        val (finalServer, finalThread) = startOneShotHttpServer(
            responseRaw = "HTTP/1.1 200 OK\r\nContent-Length: 7\r\nConnection: close\r\n\r\npayload",
        )
        val (redirServer, redirThread) = startOneShotHttpServer(
            responseRaw = "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:${finalServer.localPort}/final.gbag\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        )
        try {
            val conn = RuntimeController.openHttpFollowingRedirectsCore(
                rawUrl = "http://127.0.0.1:${redirServer.localPort}/start.gbag",
                rangeStart = 0L,
            )
            try {
                assertEquals(200, conn.responseCode)
                val body = conn.inputStream.bufferedReader(Charsets.UTF_8).use { it.readText() }
                assertEquals("payload", body)
            } finally {
                conn.disconnect()
            }
            redirThread.join(2000)
            finalThread.join(2000)
        } finally {
            runCatching { redirServer.close() }
            runCatching { finalServer.close() }
        }

        // 2. Simulated public origin redirecting to local loopback is blocked before touching target
        val secretHits = AtomicInteger(0)
        val (secretServer, secretThread) = startOneShotHttpServer(
            responseRaw = "HTTP/1.1 200 OK\r\nContent-Length: 6\r\nConnection: close\r\n\r\nsecret",
            hitCounter = secretHits,
        )
        val (evilRedirServer, evilRedirThread) = startOneShotHttpServer(
            responseRaw = "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:${secretServer.localPort}/secret\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        )
        try {
            try {
                RuntimeController.openHttpFollowingRedirectsCore(
                    rawUrl = "http://127.0.0.1:${evilRedirServer.localPort}/public.gbag",
                    rangeStart = 0L,
                    originIsLoopbackOverride = false,
                )
                fail("Expected IOException when non-loopback origin redirects to loopback")
            } catch (_: IOException) {
                // expected
            }
            evilRedirThread.join(2000)
            assertEquals("Loopback secret server must not be contacted", 0, secretHits.get())
        } finally {
            runCatching { evilRedirServer.close() }
            runCatching { secretServer.close() }
            secretThread.join(1000)
        }

        // 3. Loopback origin redirecting to metadata or userInfo URL is blocked
        val (metaRedirServer, metaRedirThread) = startOneShotHttpServer(
            responseRaw = "HTTP/1.1 302 Found\r\nLocation: http://169.254.169.254/latest/meta-data/\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        )
        try {
            try {
                RuntimeController.openHttpFollowingRedirectsCore(
                    rawUrl = "http://127.0.0.1:${metaRedirServer.localPort}/meta.gbag",
                    rangeStart = 0L,
                )
                fail("Expected IOException when redirecting to link-local metadata")
            } catch (_: IOException) {
                // expected
            }
            metaRedirThread.join(2000)
        } finally {
            runCatching { metaRedirServer.close() }
        }
    }
}
