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
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.URL
import java.net.UnknownHostException
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import javax.net.ssl.HttpsURLConnection
import javax.net.ssl.SNIHostName
import javax.net.ssl.SSLSocket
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
        val publicDns: (String) -> Array<InetAddress> = { host ->
            arrayOf(InetAddress.getByAddress(host, byteArrayOf(185.toByte(), 199.toByte(), 108, 133.toByte())))
        }
        val publicOrigin = URL("https://github.com/moduqishi/grassbag/releases/download/v1/base.gbag")
        val resolvedAbs = RuntimeController.resolveValidatedRedirectUrl(
            publicOrigin,
            "https://objects.githubusercontent.com/github-production-release-asset/base.gbag?sig=abc",
            originIsLoopback = false,
            dnsLookup = publicDns,
        )
        assertEquals("objects.githubusercontent.com", resolvedAbs.host)

        val resolvedRel = RuntimeController.resolveValidatedRedirectUrl(
            publicOrigin,
            "/moduqishi/grassbag/releases/download/v2/base.gbag",
            originIsLoopback = false,
            dnsLookup = publicDns,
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
    fun `openHttpFollowingRedirectsCore allows loopback test redirect and blocks SSRF or hop 0 loopback override`() {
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

        // 2. originIsLoopbackOverride = false MUST reject loopback at hop 0 BEFORE contacting the server
        val hop0Hits = AtomicInteger(0)
        val (hop0Server, hop0Thread) = startOneShotHttpServer(
            responseRaw = "HTTP/1.1 200 OK\r\nContent-Length: 6\r\nConnection: close\r\n\r\nsecret",
            hitCounter = hop0Hits,
        )
        try {
            try {
                RuntimeController.openHttpFollowingRedirectsCore(
                    rawUrl = "http://127.0.0.1:${hop0Server.localPort}/public.gbag",
                    rangeStart = 0L,
                    originIsLoopbackOverride = false,
                )
                fail("Expected IOException at hop 0 when originIsLoopbackOverride = false for 127.0.0.1")
            } catch (_: IOException) {
                // expected
            }
            try {
                RuntimeController.openHttpFollowingRedirectsCore(
                    rawUrl = "http://localhost:${hop0Server.localPort}/public.gbag",
                    rangeStart = 0L,
                    originIsLoopbackOverride = false,
                )
                fail("Expected IOException at hop 0 when originIsLoopbackOverride = false for localhost")
            } catch (_: IOException) {
                // expected
            }
            assertEquals("Loopback server must never be contacted at hop 0 when override=false", 0, hop0Hits.get())
        } finally {
            runCatching { hop0Server.close() }
            hop0Thread.join(1000)
        }

        // 3. Loopback origin redirecting to metadata or private/reserved URL is blocked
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

    @Test
    fun `classifyHttpHost covers RFC1918 CGNAT IMDS ULA NAT64 6to4 Teredo SiteLocal and Reserved ranges`() {
        val metadataHosts = listOf(
            "169.254.169.254",
            "100.100.100.200",
            "[fd00:ec2::254]",
            "[::ffff:100.100.100.200]",
            "[64:ff9b::169.254.169.254]",
            "[64:ff9b:1::169.254.169.254]",
            "[2002:a9fe:a9fe::1]",
            // Teredo with bitwise-inverted 169.254.169.254 (0xa9fea9fe xor 0xffffffff = 0x56015601)
            "[2001:0000:4136:e378:8000:63bf:5601:5601]",
        )
        for (h in metadataHosts) {
            assertEquals(
                "Expected LINK_LOCAL_OR_METADATA for $h",
                RuntimeController.Companion.HostClassification.LINK_LOCAL_OR_METADATA,
                RuntimeController.classifyHttpHost(h),
            )
        }

        val privateOrReservedHosts = listOf(
            // RFC 1918
            "10.0.0.1",
            "10.255.255.254",
            "172.16.0.1",
            "172.31.255.254",
            "192.168.0.1",
            "192.168.1.100",
            "[::ffff:10.0.0.1]",
            "[::ffff:172.16.0.1]",
            "[::ffff:192.168.1.1]",
            // CGNAT 100.64.0.0/10
            "100.64.0.1",
            "100.127.255.254",
            // Documentation / Benchmarking / Multicast / Reserved / Broadcast
            "192.0.0.1",
            "192.0.2.1",
            "192.88.99.1",
            "198.18.0.1",
            "198.19.255.254",
            "198.51.100.1",
            "203.0.113.1",
            "224.0.0.1",
            "239.255.255.250",
            "240.0.0.1",
            "255.255.255.255",
            // IPv6 ULA fc00::/7
            "[fc00::1]",
            "[fd12:3456:789a::1]",
            // NAT64 64:ff9b::/96 and 64:ff9b:1::/96
            "[64:ff9b::10.0.0.1]",
            "[64:ff9b::8.8.8.8]",
            "[64:ff9b:1::10.0.0.1]",
            "[64:ff9b:1::8.8.8.8]",
            // 6to4 2002::/16
            "[2002:0a00:0001::1]",
            "[2002:0808:0808::1]",
            // Teredo 2001:0000::/32
            "[2001:0000:4136:e378:8000:63bf:3fff:fdd2]",
            "[2001:0::1]",
            // Site-Local fec0::/10
            "[fec0::1]",
            "[feff::1]",
            // Multicast / Discard / Documentation / Benchmarking / ORCHID / Reserved
            "[ff02::1]",
            "[ff00::1]",
            "[100::1]",
            "[2001:db8::1]",
            "[2001:2::1]",
            "[2001:10::1]",
            "[2001:20::1]",
            "[fe00::1]",
        )
        for (h in privateOrReservedHosts) {
            assertEquals(
                "Expected PRIVATE_OR_RESERVED for $h",
                RuntimeController.Companion.HostClassification.PRIVATE_OR_RESERVED,
                RuntimeController.classifyHttpHost(h),
            )
        }

        val publicHosts = listOf(
            "1.1.1.1",
            "8.8.8.8",
            "93.184.216.34",
            "100.63.255.255",
            "100.128.0.1",
            "172.15.255.255",
            "172.32.0.1",
            "223.255.255.255",
            "[2606:4700:4700::1111]",
            "[2001:4860:4860::8888]",
            "github.com",
        )
        for (h in publicHosts) {
            assertEquals(
                "Expected PUBLIC_OR_OTHER for $h",
                RuntimeController.Companion.HostClassification.PUBLIC_OR_OTHER,
                RuntimeController.classifyHttpHost(h),
            )
        }
    }

    @Test
    fun `validateRestoredRuntimeMirrorUrl allows only public HTTPS and rejects private reserved or metadata`() {
        assertEquals(
            "https://mirror.example.com/grassbag",
            RuntimeController.validateRestoredRuntimeMirrorUrl("https://mirror.example.com/grassbag/"),
        )
        val rejected = listOf(
            "http://mirror.example.com/grassbag",
            "https://127.0.0.1/grassbag",
            "https://localhost/grassbag",
            "https://10.0.0.1/grassbag",
            "https://172.16.0.1/grassbag",
            "https://192.168.1.1/grassbag",
            "https://100.64.0.1/grassbag",
            "https://100.100.100.200/latest/meta-data/",
            "https://169.254.169.254/latest/meta-data/",
            "https://[fc00::1]/grassbag",
            "https://[fd00:ec2::254]/latest/meta-data/",
            "https://[64:ff9b::10.0.0.1]/grassbag",
            "https://[64:ff9b:1::8.8.8.8]/grassbag",
            "https://[2002:0a00:0001::1]/grassbag",
            "https://[2001:0::1]/grassbag",
            "https://[fec0::1]/grassbag",
            "https://[ff02::1]/grassbag",
            "https://[100::1]/grassbag",
            "https://224.0.0.1/grassbag",
            "https://240.0.0.1/grassbag",
            "https://user:pass@mirror.example.com/grassbag",
        )
        for (url in rejected) {
            assertEquals("Expected null for unsafe restored mirror: $url", null, RuntimeController.validateRestoredRuntimeMirrorUrl(url))
        }
    }

    @Test
    fun `validateHttpDownloadTarget enforces caller private and loopback policy and fail-closed DNS checks`() {
        // Private IP blocked by default, allowed only when allowPrivate = true
        try {
            RuntimeController.validateHttpDownloadTarget(URL("https://10.0.0.5/pkg.gbag"), allowLoopback = false)
            fail("Expected private IP to be blocked by default")
        } catch (_: IOException) {
            // expected
        }
        assertEquals(
            RuntimeController.Companion.HostClassification.PRIVATE_OR_RESERVED,
            RuntimeController.validateHttpDownloadTarget(
                URL("https://10.0.0.5/pkg.gbag"),
                allowLoopback = false,
                allowPrivate = true,
            ),
        )
        // Cloud metadata remains blocked even when allowPrivate = true
        for (meta in listOf("https://169.254.169.254/meta", "https://100.100.100.200/meta", "https://[fd00:ec2::254]/meta")) {
            try {
                RuntimeController.validateHttpDownloadTarget(URL(meta), allowLoopback = true, allowPrivate = true)
                fail("Expected metadata $meta to remain blocked even with allowPrivate=true")
            } catch (_: IOException) {
                // expected
            }
        }

        // DNS fail-closed: lookup exception
        try {
            RuntimeController.validateHttpDownloadTarget(
                URL("https://broken.example.test/file.gbag"),
                allowLoopback = false,
                dnsLookup = { throw UnknownHostException("NXDOMAIN") },
            )
            fail("Expected IOException when DNS lookup throws")
        } catch (_: IOException) {
            // expected
        }

        // DNS fail-closed: empty answer
        try {
            RuntimeController.validateHttpDownloadTarget(
                URL("https://empty.example.test/file.gbag"),
                allowLoopback = false,
                dnsLookup = { emptyArray() },
            )
            fail("Expected IOException when DNS lookup returns empty array")
        } catch (_: IOException) {
            // expected
        }

        // DNS multi-record: ANY disallowed IP fails the whole target
        val badDnsSets = listOf(
            arrayOf(InetAddress.getByName("93.184.216.34"), InetAddress.getByName("10.0.0.1")),
            arrayOf(InetAddress.getByName("93.184.216.34"), InetAddress.getByName("100.100.100.200")),
            arrayOf(InetAddress.getByName("93.184.216.34"), InetAddress.getByName("169.254.169.254")),
            arrayOf(InetAddress.getByName("93.184.216.34"), InetAddress.getByName("127.0.0.1")),
            arrayOf(InetAddress.getByName("2606:4700:4700::1111"), InetAddress.getByName("fd00:ec2::254")),
            arrayOf(InetAddress.getByName("2606:4700:4700::1111"), InetAddress.getByName("64:ff9b::10.0.0.1")),
        )
        for (addrs in badDnsSets) {
            try {
                RuntimeController.validateHttpDownloadTarget(
                    URL("https://rebind.example.test/file.gbag"),
                    allowLoopback = false,
                    dnsLookup = { addrs },
                )
                fail("Expected IOException for mixed DNS answer containing ${addrs.last().hostAddress}")
            } catch (_: IOException) {
                // expected
            }
        }

        // All-public multi-record succeeds
        val okClass = RuntimeController.validateHttpDownloadTarget(
            URL("https://cdn.example.test/file.gbag"),
            allowLoopback = false,
            dnsLookup = {
                arrayOf(
                    InetAddress.getByName("93.184.216.34"),
                    InetAddress.getByName("2606:4700:4700::1111"),
                )
            },
        )
        assertEquals(RuntimeController.Companion.HostClassification.PUBLIC_OR_OTHER, okClass)
    }

    @Test
    fun `openHttpFollowingRedirectsCore pins direct connections to validated IP and blocks DNS rebinding redirects`() {
        val (server, worker) = startOneShotHttpServer(
            responseRaw = "HTTP/1.1 200 OK\r\nContent-Length: 6\r\nConnection: close\r\n\r\npinned",
        )
        val dnsCalls = AtomicInteger(0)
        try {
            // Hostname does not exist in real DNS; connection succeeds ONLY because it is pinned to dnsLookup's 127.0.0.1
            val conn = RuntimeController.openHttpFollowingRedirectsCore(
                rawUrl = "http://pinned-only.invalid:${server.localPort}/asset.gbag",
                originIsLoopbackOverride = true,
                dnsLookup = { host ->
                    dnsCalls.incrementAndGet()
                    assertEquals("pinned-only.invalid", host)
                    arrayOf(InetAddress.getByAddress(host, byteArrayOf(127, 0, 0, 1)))
                },
            )
            try {
                assertEquals(200, conn.responseCode)
                val body = conn.inputStream.bufferedReader(Charsets.UTF_8).use { it.readText() }
                assertEquals("pinned", body)
            } finally {
                conn.disconnect()
            }
            worker.join(2000)
            assertEquals("Expected exactly one DNS lookup for hop 0", 1, dnsCalls.get())
        } finally {
            runCatching { server.close() }
        }

        // Redirect to a hostname that DNS-resolves to private/IMDS IP is blocked before connecting
        val (redirServer, redirWorker) = startOneShotHttpServer(
            responseRaw = "HTTP/1.1 302 Found\r\nLocation: http://rebind-target.invalid/secret\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        )
        try {
            try {
                RuntimeController.openHttpFollowingRedirectsCore(
                    rawUrl = "http://127.0.0.1:${redirServer.localPort}/start.gbag",
                    dnsLookup = { host ->
                        if (host == "rebind-target.invalid") {
                            arrayOf(InetAddress.getByName("100.100.100.200"))
                        } else {
                            InetAddress.getAllByName(host)
                        }
                    },
                )
                fail("Expected IOException when redirect hostname resolves to Alibaba Cloud IMDS")
            } catch (_: IOException) {
                // expected
            }
            redirWorker.join(2000)
        } finally {
            runCatching { redirServer.close() }
        }
    }

    @Test
    fun `PinnedSocketFactory and PinnedSSLSocketFactory pin TCP peer and preserve TLS SNI`() {
        val (server, worker) = startOneShotHttpServer(
            responseRaw = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok",
        )
        try {
            val pinnedLoopback = InetAddress.getByName("127.0.0.1")
            val factory = RuntimeController.Companion.PinnedSocketFactory(listOf(pinnedLoopback))
            factory.createSocket("nonexistent-host.invalid", server.localPort).use { sock ->
                assertEquals(pinnedLoopback, sock.inetAddress)
                sock.getOutputStream().write("GET / HTTP/1.1\r\nHost: nonexistent-host.invalid\r\n\r\n".toByteArray())
                sock.getOutputStream().flush()
                val firstLine = BufferedReader(InputStreamReader(sock.getInputStream())).readLine()
                assertTrue("Expected HTTP 200 over pinned socket, got: $firstLine", firstLine?.contains("200") == true)
            }
            worker.join(2000)
        } finally {
            runCatching { server.close() }
        }

        // Verify PinnedSSLSocketFactory configures SNIHostName and HTTPS endpoint identification
        val defaultSsl = HttpsURLConnection.getDefaultSSLSocketFactory()
        val pinnedSslFactory = RuntimeController.Companion.PinnedSSLSocketFactory(
            delegate = defaultSsl,
            expectedHost = "releases.example.com",
            pinnedAddresses = listOf(InetAddress.getByName("93.184.216.34")),
        )
        val rawSsl = defaultSsl.createSocket() as SSLSocket
        try {
            pinnedSslFactory.configureSni(rawSsl)
            val sniNames = rawSsl.sslParameters.serverNames
            assertTrue(
                "Expected SNIHostName(releases.example.com), got: $sniNames",
                sniNames?.any { it is SNIHostName && it.asciiName == "releases.example.com" } == true,
            )
            assertEquals("HTTPS", rawSsl.sslParameters.endpointIdentificationAlgorithm)
        } finally {
            runCatching { rawSsl.close() }
        }

        // Verify deferred SSLSocket created by 0-arg createSocket() connects to pinned IP on connect()
        val (tcpServer, tcpWorker) = startOneShotHttpServer(
            responseRaw = "",
        )
        try {
            val pinnedLoopback = InetAddress.getByName("127.0.0.1")
            val deferredFactory = RuntimeController.Companion.PinnedSSLSocketFactory(
                delegate = defaultSsl,
                expectedHost = "tls-sni.example.com",
                pinnedAddresses = listOf(pinnedLoopback),
            )
            val deferred = deferredFactory.createSocket() as SSLSocket
            try {
                deferred.connect(InetSocketAddress.createUnresolved("rebound-attacker.invalid", tcpServer.localPort), 1500)
                assertEquals(pinnedLoopback, deferred.inetAddress)
                val sniNames = deferred.sslParameters.serverNames
                assertTrue(
                    "Expected SNIHostName(tls-sni.example.com) on deferred SSLSocket",
                    sniNames?.any { it is SNIHostName && it.asciiName == "tls-sni.example.com" } == true,
                )
            } finally {
                runCatching { deferred.close() }
            }
            tcpWorker.join(2000)
        } finally {
            runCatching { tcpServer.close() }
        }
    }

    @Test
    fun `normalizeSystemProxyUrl strips accidental schemes brackets IPv6 and rejects invalid hosts or ports`() {
        assertEquals(
            "http://127.0.0.1:7890",
            RuntimeController.normalizeSystemProxyUrl("127.0.0.1", 7890),
        )
        assertEquals(
            "http://127.0.0.1:7890",
            RuntimeController.normalizeSystemProxyUrl("https://127.0.0.1/", 7890),
        )
        assertEquals(
            "http://127.0.0.1:7890",
            RuntimeController.normalizeSystemProxyUrl("HTTP://127.0.0.1", 7890),
        )
        assertEquals(
            "http://[::1]:7890",
            RuntimeController.normalizeSystemProxyUrl("::1", 7890),
        )
        assertEquals(
            "http://[::1]:7890",
            RuntimeController.normalizeSystemProxyUrl("[::1]", 7890),
        )
        assertEquals(null, RuntimeController.normalizeSystemProxyUrl("127.0.0.1", 0))
        assertEquals(null, RuntimeController.normalizeSystemProxyUrl("127.0.0.1", -1))
        assertEquals(null, RuntimeController.normalizeSystemProxyUrl("127.0.0.1", 65536))
        assertEquals(null, RuntimeController.normalizeSystemProxyUrl("", 7890))
        assertEquals(null, RuntimeController.normalizeSystemProxyUrl("127.0.0.1/evil", 7890))
        assertEquals(null, RuntimeController.normalizeSystemProxyUrl("user@127.0.0.1", 7890))
        assertEquals(null, RuntimeController.normalizeSystemProxyUrl("127.0.0.1 8080", 7890))
    }
}
