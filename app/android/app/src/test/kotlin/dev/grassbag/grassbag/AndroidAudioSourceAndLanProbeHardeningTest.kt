package dev.grassbag.grassbag

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.BufferedReader
import java.io.ByteArrayInputStream
import java.io.Closeable
import java.io.File
import java.io.InputStreamReader
import java.net.HttpURLConnection
import java.net.InetAddress
import java.net.Proxy
import java.net.ServerSocket
import java.net.URL
import java.net.UnknownHostException
import java.nio.file.Files
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import javax.net.ssl.HttpsURLConnection
import javax.net.ssl.SNIHostName
import javax.net.ssl.SSLSocket
import javax.net.ssl.SSLSocketFactory
import kotlin.concurrent.thread

class AndroidAudioSourceAndLanProbeHardeningTest {

    @get:Rule
    val tempFolder = TemporaryFolder()

    @Test
    fun `validateAndroidAudioSource rejects blank control chars NUL and disallowed schemes`() {
        val cacheDir = tempFolder.newFolder("cache")
        val roots = listOf(cacheDir)

        val rejected = listOf(
            null,
            "",
            "   ",
            "https://example.com/a.mp3\u0000",
            "https://example.com/a\r\n.mp3",
            "https://example.com/a\t.mp3",
            "https://example.com/a\u007F.mp3",
            "https://example.com/a\\b.mp3",
            "https://example.com/a b.mp3",
            "content://media/external/audio/media/1",
            "rtsp://stream.example.com/live.sdp",
            "ftp://example.com/a.mp3",
            "data:audio/mpeg;base64,SUQz",
            "javascript:alert(1)",
            "android.resource://dev.grassbag.grassbag/raw/beep",
            "relative/audio.mp3",
        )
        for (src in rejected) {
            assertNull("Expected rejection for: $src", GrassBagBridgePlugin.validateAndroidAudioSource(src, roots))
        }
    }

    @Test
    fun `validateAndroidAudioSource blocks loopback unspecified link-local and IPv4-mapped IPv6`() {
        val cacheDir = tempFolder.newFolder("cache_remote_block")
        val roots = listOf(cacheDir)

        val blockedUrls = listOf(
            "http://localhost/a.mp3",
            "https://LOCALHOST:8443/a.mp3",
            "http://localhost./a.mp3",
            "http://sub.localhost/a.mp3",
            "http://a.b.localhost./a.mp3",
            "http://127.0.0.1/a.mp3",
            "http://127.0.0.1:8080/a.mp3",
            "http://127.255.255.254/a.mp3",
            "http://127.1/a.mp3",
            "http://0177.0.0.1/a.mp3",
            "http://0x7f000001/a.mp3",
            "http://2130706433/a.mp3",
            "http://0.0.0.0/a.mp3",
            "http://0.1.2.3/a.mp3",
            "http://0/a.mp3",
            "http://169.254.169.254/latest/meta-data",
            "http://169.254.0.1/a.mp3",
            "http://[::1]/a.mp3",
            "http://[::1]:8080/a.mp3",
            "http://[::]/a.mp3",
            "http://[0:0:0:0:0:0:0:1]/a.mp3",
            "http://[0:0:0:0:0:0:0:0]/a.mp3",
            "http://[fe80::1]/a.mp3",
            "http://[fe80::1%25eth0]/a.mp3",
            "http://[febf::1234]/a.mp3",
            "http://[::ffff:127.0.0.1]/a.mp3",
            "http://[::ffff:7f00:1]/a.mp3",
            "http://[0:0:0:0:0:ffff:127.0.0.1]/a.mp3",
            "http://[::ffff:0.0.0.0]/a.mp3",
            "http://[::ffff:169.254.169.254]/a.mp3",
            "http://[::127.0.0.1]/a.mp3",
            "http://999.999.999.999/a.mp3",
        )
        for (url in blockedUrls) {
            assertNull("Expected SSRF/loopback block for: $url", GrassBagBridgePlugin.validateAndroidAudioSource(url, roots))
        }
    }

    @Test
    fun `validateAndroidAudioSource allows legitimate http and https audio URLs`() {
        val cacheDir = tempFolder.newFolder("cache_remote_allow")
        val roots = listOf(cacheDir)
        val publicAddr = InetAddress.getByAddress(byteArrayOf(93, 184.toByte(), 216.toByte(), 34))
        val dnsCalls = AtomicInteger(0)
        val offlineResolver: (String) -> Array<InetAddress> = { _ ->
            dnsCalls.incrementAndGet()
            arrayOf(publicAddr)
        }

        val allowedDomainUrls = listOf(
            "https://cdn.example.com/audio/track.mp3",
            "http://media.example.org:8080/sound.wav?v=1",
        )
        for (url in allowedDomainUrls) {
            val validated = GrassBagBridgePlugin.validateAndroidAudioSource(url, roots, hostResolver = offlineResolver)
            assertNotNull("Expected allow for: $url", validated)
            assertTrue(validated!!.isRemote)
            assertEquals(url, validated.dataSource)
        }
        assertEquals(allowedDomainUrls.size, dnsCalls.get())

        val literalDnsCalls = AtomicInteger(0)
        val literalGuardResolver: (String) -> Array<InetAddress> = { host ->
            literalDnsCalls.incrementAndGet()
            throw AssertionError("IP literal should not invoke hostResolver: $host")
        }
        val allowedIpLiteralUrls = listOf(
            "http://93.184.216.34:8080/audio.mp3",
            "http://172.15.0.1/audio.mp3",
            "http://172.32.0.1/audio.mp3",
            "http://100.63.0.1/audio.mp3",
            "http://100.128.0.1/audio.mp3",
            "http://198.17.0.1/audio.mp3",
            "http://198.20.0.1/audio.mp3",
            "https://[2001:4860:4860::8888]/audio.mp3",
            "http://[::ffff:93.184.216.34]/audio.mp3",
        )
        for (url in allowedIpLiteralUrls) {
            val validated = GrassBagBridgePlugin.validateAndroidAudioSource(url, roots, hostResolver = literalGuardResolver)
            assertNotNull("Expected allow for: $url", validated)
            assertTrue(validated!!.isRemote)
            assertEquals(url, validated.dataSource)
        }
        assertEquals(0, literalDnsCalls.get())
    }

    @Test
    fun `validateAndroidAudioSource blocks userInfo cloud metadata local hostnames and IPv6 transition prefixes`() {
        val cacheDir = tempFolder.newFolder("cache_ssrf_policy")
        val roots = listOf(cacheDir)
        val dnsCalls = AtomicInteger(0)
        val shouldNotResolve: (String) -> Array<InetAddress> = { host ->
            dnsCalls.incrementAndGet()
            throw AssertionError("Blocked URL should be rejected before DNS resolution: $host")
        }

        val blockedUrls = listOf(
            // Authority userInfo credentials
            "https://user:pass@cdn.example.com/a.mp3",
            "http://user@cdn.example.com/a.mp3",
            "https://@cdn.example.com/a.mp3",
            "http://127.0.0.1@cdn.example.com/a.mp3",
            "http://cdn.example.com@127.0.0.1/a.mp3",
            // Cloud metadata & local hostnames
            "http://metadata.google.internal/computeMetadata/v1/",
            "https://METADATA.GOOGLE.INTERNAL./a.mp3",
            "http://sub.metadata.google.internal/a.mp3",
            "http://metadata.goog/a.mp3",
            "http://sub.metadata.goog/a.mp3",
            "http://metadata.azure.internal/a.mp3",
            "http://instance-data/latest/meta-data",
            "http://instance-data.ec2.internal/latest/meta-data",
            "http://metadata.tencentyun.com/latest/meta-data",
            "http://myhost.local/a.mp3",
            "http://printer.lan.local./a.mp3",
            "http://local/a.mp3",
            "http://LOCAL./a.mp3",
            "http://ip6-localhost/a.mp3",
            "http://IP6-LOOPBACK:8080/a.mp3",
            // Empty labels & malformed hex/octal/numeric trailing labels
            "http://example..com/a.mp3",
            "http://.example.com/a.mp3",
            "http://example.com../a.mp3",
            "http://1.2.3.0xdeadbeef/a.mp3",
            "http://foo.0xdeadbeef/a.mp3",
            "http://1.2.3.08/a.mp3",
            "http://0177.0.0.08/a.mp3",
            "http://0x100000000/a.mp3",
            "http://1.2.3.4.5/a.mp3",
            "http://example.0177/a.mp3",
            // Private RFC1918, CGNAT, documentation/benchmarking, multicast, reserved/broadcast IPv4
            "http://10.0.0.1/a.mp3",
            "http://10.255.255.254/a.mp3",
            "http://172.16.0.1/a.mp3",
            "http://172.31.255.254/a.mp3",
            "http://192.168.0.1/a.mp3",
            "http://192.168.1.50:8080/audio.mp3",
            "http://100.64.0.1/a.mp3",
            "http://100.127.255.254/a.mp3",
            "http://192.0.0.1/a.mp3",
            "http://192.0.2.1/a.mp3",
            "http://192.88.99.1/a.mp3",
            "http://198.18.0.1/a.mp3",
            "http://198.19.255.254/a.mp3",
            "http://198.51.100.1/a.mp3",
            "http://203.0.113.1/a.mp3",
            "http://224.0.0.1/a.mp3",
            "http://239.255.255.255/a.mp3",
            "http://240.0.0.1/a.mp3",
            "http://255.255.255.255/a.mp3",
            // IPv4-mapped IPv6 for private/CGNAT/multicast/reserved
            "http://[::ffff:10.0.0.1]/a.mp3",
            "http://[::ffff:172.16.0.1]/a.mp3",
            "http://[::ffff:192.168.1.50]/a.mp3",
            "http://[::ffff:100.64.0.1]/a.mp3",
            "http://[::ffff:224.0.0.1]/a.mp3",
            "http://[::ffff:240.0.0.1]/a.mp3",
            // Alibaba Cloud IMDS (100.100.100.200) & legacy / IPv6-embedded forms
            "http://100.100.100.200/latest/meta-data",
            "http://0x646464c8/a.mp3",
            "http://[::ffff:100.100.100.200]/a.mp3",
            "http://[::ffff:0:100.100.100.200]/a.mp3",
            "http://[::100.100.100.200]/a.mp3",
            // AWS IPv6 IMDS & ULA fc00::/7
            "http://[fd00:ec2::254]/latest/meta-data",
            "http://[fc00::1]/a.mp3",
            "http://[fd12:3456:789a::1]/a.mp3",
            // IPv6 multicast, discard, documentation, benchmarking, ORCHID/ORCHIDv2
            "http://[ff00::1]/a.mp3",
            "http://[ff02::1]/a.mp3",
            "http://[100::1]/a.mp3",
            "http://[2001:db8::1]/a.mp3",
            "http://[2001:2::1]/a.mp3",
            "http://[2001:10::1]/a.mp3",
            "http://[2001:20::1]/a.mp3",
            // Deprecated site-local fec0::/10
            "http://[fec0::1]/a.mp3",
            "http://[feff::1]/a.mp3",
            // NAT64 well-known 64:ff9b::/96 & local-use 64:ff9b:1::/48
            "http://[64:ff9b::169.254.169.254]/a.mp3",
            "http://[64:ff9b::127.0.0.1]/a.mp3",
            "http://[64:ff9b::93.184.216.34]/a.mp3",
            "http://[64:ff9b:1::169.254.169.254]/a.mp3",
            "http://[64:ff9b:1:2::1]/a.mp3",
            // 6to4 2002::/16
            "http://[2002:7f00:0001::1]/a.mp3",
            "http://[2002:a9fe:a9fe::1]/a.mp3",
            "http://[2002:5db8:d822::1]/a.mp3",
            // Teredo 2001:0000::/32
            "http://[2001:0000:4136:e378:8000:63bf:3fff:fdd2]/a.mp3",
            "http://[2001::1]/a.mp3",
        )
        for (url in blockedUrls) {
            assertNull(
                "Expected SSRF policy block for: $url",
                GrassBagBridgePlugin.validateAndroidAudioSource(url, roots, hostResolver = shouldNotResolve),
            )
        }
        assertEquals(0, dnsCalls.get())
    }

    @Test
    fun `validateAndroidAudioSource enforces fail-closed DNS resolution via injectable hostResolver`() {
        val cacheDir = tempFolder.newFolder("cache_dns_policy")
        val roots = listOf(cacheDir)

        fun ipv4(a: Int, b: Int, c: Int, d: Int): InetAddress =
            InetAddress.getByAddress(byteArrayOf(a.toByte(), b.toByte(), c.toByte(), d.toByte()))

        fun ipv6(vararg bytes: Int): InetAddress {
            assertEquals(16, bytes.size)
            return InetAddress.getByAddress(ByteArray(16) { bytes[it].toByte() })
        }

        val publicV4 = ipv4(93, 184, 216, 34)
        val lanV4 = ipv4(192, 168, 1, 50)
        val publicV6 = ipv6(0x20, 0x01, 0x48, 0x60, 0x48, 0x60, 0, 0, 0, 0, 0, 0, 0, 0, 0x88, 0x88)

        // Normalizes host before DNS lookup and allows public IPv4 / public IPv6 resolutions only
        var lastQueriedHost: String? = null
        val okRes = GrassBagBridgePlugin.validateAndroidAudioSource(
            "https://CDN.Example.COM./track.mp3",
            roots,
            hostResolver = { host ->
                lastQueriedHost = host
                arrayOf(publicV4, publicV6)
            },
        )
        assertNotNull(okRes)
        assertEquals("cdn.example.com", lastQueriedHost)

        // Private LAN IPv4 (192.168.1.50) must be rejected both alone and when mixed with public IP
        assertNull(
            GrassBagBridgePlugin.validateAndroidAudioSource(
                "https://lan.example.com/track.mp3",
                roots,
                hostResolver = { arrayOf(lanV4) },
            ),
        )
        assertNull(
            GrassBagBridgePlugin.validateAndroidAudioSource(
                "https://mixed-lan.example.com/track.mp3",
                roots,
                hostResolver = { arrayOf(publicV4, lanV4, publicV6) },
            ),
        )

        // Any blocked IP in DNS resolution (single or mixed with public IP) is rejected
        val blockedResolvedIps = listOf(
            "loopback-v4" to ipv4(127, 0, 0, 1),
            "unspecified-v4" to ipv4(0, 0, 0, 0),
            "private-10-v4" to ipv4(10, 0, 0, 1),
            "private-172-v4" to ipv4(172, 16, 0, 1),
            "private-192-168-v4" to lanV4,
            "cgnat-v4" to ipv4(100, 64, 0, 1),
            "imds-v4" to ipv4(169, 254, 169, 254),
            "alibaba-imds-v4" to ipv4(100, 100, 100, 200),
            "ietf-192-0-0-v4" to ipv4(192, 0, 0, 1),
            "test-net-1-v4" to ipv4(192, 0, 2, 1),
            "relay-6to4-v4" to ipv4(192, 88, 99, 1),
            "benchmark-v4" to ipv4(198, 18, 0, 1),
            "test-net-2-v4" to ipv4(198, 51, 100, 1),
            "test-net-3-v4" to ipv4(203, 0, 113, 1),
            "multicast-v4" to ipv4(224, 0, 0, 1),
            "reserved-v4" to ipv4(240, 0, 0, 1),
            "broadcast-v4" to ipv4(255, 255, 255, 255),
            "loopback-v6" to ipv6(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1),
            "unspecified-v6" to ipv6(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0),
            "link-local-v6" to ipv6(0xFE, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1),
            "site-local-v6" to ipv6(0xFE, 0xC0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1),
            "ula-v6" to ipv6(0xFC, 0x00, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1),
            "aws-imds-v6" to ipv6(0xFD, 0x00, 0x0E, 0xC2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x02, 0x54),
            "multicast-v6" to ipv6(0xFF, 0x02, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1),
            "discard-v6" to ipv6(0x01, 0x00, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1),
            "doc-v6" to ipv6(0x20, 0x01, 0x0D, 0xB8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1),
            "benchmark-v6" to ipv6(0x20, 0x01, 0x00, 0x02, 0x00, 0x00, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1),
            "orchid-v6" to ipv6(0x20, 0x01, 0x00, 0x10, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1),
            "orchidv2-v6" to ipv6(0x20, 0x01, 0x00, 0x20, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1),
            "nat64-well-known" to ipv6(0x00, 0x64, 0xFF, 0x9B, 0, 0, 0, 0, 0, 0, 0, 0, 169, 254, 169, 254),
            "nat64-local-use" to ipv6(0x00, 0x64, 0xFF, 0x9B, 0x00, 0x01, 0, 0, 0, 0, 0, 0, 93, 184, 216, 34),
            "6to4" to ipv6(0x20, 0x02, 127, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1),
            "teredo" to ipv6(0x20, 0x01, 0x00, 0x00, 0x41, 0x36, 0xE3, 0x78, 0x80, 0x00, 0x63, 0xBF, 0x3F, 0xFF, 0xFD, 0xD2),
            "ipv4-mapped-loopback" to ipv6(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0xFF, 127, 0, 0, 1),
            "ipv4-mapped-private" to ipv6(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0xFF, 192, 168, 1, 50),
            "ipv4-mapped-alibaba" to ipv6(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0xFF, 100, 100, 100, 200),
        )
        for ((label, badIp) in blockedResolvedIps) {
            assertNull(
                "Expected DNS block for single $label",
                GrassBagBridgePlugin.validateAndroidAudioSource(
                    "https://rebind.example.com/a.mp3",
                    roots,
                    hostResolver = { arrayOf(badIp) },
                ),
            )
            assertNull(
                "Expected DNS block for mixed public + $label",
                GrassBagBridgePlugin.validateAndroidAudioSource(
                    "https://dualstack.example.com/a.mp3",
                    roots,
                    hostResolver = { arrayOf(publicV4, badIp) },
                ),
            )
        }

        // Empty DNS result -> fail-closed
        assertNull(
            GrassBagBridgePlugin.validateAndroidAudioSource(
                "https://empty.example.com/a.mp3",
                roots,
                hostResolver = { emptyArray() },
            ),
        )

        // DNS resolver throws UnknownHostException or RuntimeException -> fail-closed
        assertNull(
            GrassBagBridgePlugin.validateAndroidAudioSource(
                "https://nxdomain.example.com/a.mp3",
                roots,
                hostResolver = { throw UnknownHostException("NXDOMAIN") },
            ),
        )
        assertNull(
            GrassBagBridgePlugin.validateAndroidAudioSource(
                "https://error.example.com/a.mp3",
                roots,
                hostResolver = { throw SecurityException("DNS denied") },
            ),
        )

        // Null hostResolver for a non-literal domain -> fail-closed
        assertNull(
            GrassBagBridgePlugin.validateAndroidAudioSource(
                "https://null-resolver.example.com/a.mp3",
                roots,
                hostResolver = null,
            ),
        )
    }

    @Test
    fun `validateAndroidAudioSource enforces allowedLocalRoots blocks traversal and symlink escapes`() {
        val appRoot = tempFolder.newFolder("app_sandbox")
        val cacheDir = File(appRoot, "cache").apply { mkdirs() }
        val audioDir = File(appRoot, "files/audio").apply { mkdirs() }
        val secretsDir = File(appRoot, "shared_prefs").apply { mkdirs() }

        val validCacheFile = File(cacheDir, "clip.mp3").apply { writeBytes(byteArrayOf(1, 2, 3)) }
        val validSpaceFile = File(audioDir, "my song.mp3").apply { writeBytes(byteArrayOf(4, 5, 6)) }
        val secretFile = File(secretsDir, "vault.xml").apply { writeText("secret") }

        val escapeLink = File(cacheDir, "escape.mp3")
        Files.createSymbolicLink(escapeLink.toPath(), secretFile.toPath())

        val internalLink = File(cacheDir, "alias.mp3")
        Files.createSymbolicLink(internalLink.toPath(), validCacheFile.toPath())

        val roots = listOf(cacheDir, audioDir)

        // Valid absolute path inside cacheDir
        val resAbs = GrassBagBridgePlugin.validateAndroidAudioSource(validCacheFile.absolutePath, roots)
        assertNotNull(resAbs)
        assertFalse(resAbs!!.isRemote)
        assertEquals(validCacheFile.canonicalPath, resAbs.dataSource)

        // Valid file:// URI with percent-encoded space inside audioDir
        val resUri = GrassBagBridgePlugin.validateAndroidAudioSource(validSpaceFile.toURI().toString(), roots)
        assertNotNull(resUri)
        assertFalse(resUri!!.isRemote)
        assertEquals(validSpaceFile.canonicalPath, resUri.dataSource)

        // Valid internal symlink stays inside allowed root
        val resInternalLink = GrassBagBridgePlugin.validateAndroidAudioSource(internalLink.absolutePath, roots)
        assertNotNull(resInternalLink)
        assertEquals(validCacheFile.canonicalPath, resInternalLink!!.dataSource)

        // Blocked local paths
        val blockedLocal = listOf(
            secretFile.absolutePath,
            secretFile.toURI().toString(),
            escapeLink.absolutePath,
            escapeLink.toURI().toString(),
            "${cacheDir.absolutePath}/../shared_prefs/vault.xml",
            "file://${cacheDir.absolutePath}/../shared_prefs/vault.xml",
            "file://${cacheDir.absolutePath}/%2e%2e/shared_prefs/vault.xml",
            "file://localhost${validCacheFile.absolutePath}",
            "file://evil.com${validCacheFile.absolutePath}",
            "${validCacheFile.toURI()}?foo=bar",
            "${validCacheFile.toURI()}#frag",
            "file://${validCacheFile.absolutePath}%00.mp3",
            cacheDir.absolutePath,
            audioDir.absolutePath,
        )
        for (bad in blockedLocal) {
            assertNull("Expected local block for: $bad", GrassBagBridgePlugin.validateAndroidAudioSource(bad, roots))
        }

        // Empty allowed roots rejects local files
        assertNull(GrassBagBridgePlugin.validateAndroidAudioSource(validCacheFile.absolutePath, emptyList()))
    }

    @Test
    fun `readBoundedSseEventText preserves multi-byte UTF-8 across 4096B chunk boundaries and enforces 24KiB cap`() {
        // Place 3-byte CJK char ('中') and 4-byte emoji ('🎵') right across the 4096-byte boundary
        val prefix = "a".repeat(4094)
        val payload = "data: {\"note\":\"${prefix}中文测试🎵完成\",\"version\":\"2.5.0\"}\n\ndata: {\"ignored\":true}\n\n"
        val decoded = GrassBagBridgePlugin.readBoundedSseEventText(
            ByteArrayInputStream(payload.toByteArray(Charsets.UTF_8)),
            maxBytes = 24 * 1024,
            chunkSize = 4096,
        )
        assertFalse("Decoded SSE must not contain UTF-8 replacement char", decoded.contains('\uFFFD'))
        assertTrue(decoded.contains("中文测试🎵完成"))
        assertTrue(decoded.contains("\"version\":\"2.5.0\""))
        assertFalse("Should stop after first SSE event boundary", decoded.contains("ignored"))

        // Event boundary split across chunk boundary (\n at byte 4095, \n at byte 4096)
        val splitBoundaryPayload = "b".repeat(4095) + "\n\ntrailing_should_not_be_read"
        val decodedSplit = GrassBagBridgePlugin.readBoundedSseEventText(
            ByteArrayInputStream(splitBoundaryPayload.toByteArray(Charsets.UTF_8)),
            maxBytes = 24 * 1024,
            chunkSize = 4096,
        )
        assertEquals("b".repeat(4095) + "\n\n", decodedSplit)

        // Hard 24 KiB cap when no event boundary is present
        val oversized = ByteArray(30 * 1024) { 'x'.code.toByte() }
        val capped = GrassBagBridgePlugin.readBoundedSseEventText(
            ByteArrayInputStream(oversized),
            maxBytes = 24 * 1024,
            chunkSize = 4096,
        )
        assertEquals(24 * 1024, capped.toByteArray(Charsets.UTF_8).size)
    }

    private class MiniHttpServer(
        private val handler: (path: String) -> Pair<String, ByteArray>,
    ) : Closeable {
        private val server = ServerSocket(0, 16, InetAddress.getByName("127.0.0.1"))
        val port: Int get() = server.localPort
        @Volatile
        private var closed = false
        private val worker = thread(isDaemon = true, name = "mini-http-${server.localPort}") {
            while (!closed) {
                val sock = runCatching { server.accept() }.getOrNull() ?: break
                runCatching {
                    sock.use { s ->
                        s.soTimeout = 2000
                        val reader = BufferedReader(InputStreamReader(s.getInputStream(), Charsets.ISO_8859_1))
                        val requestLine = reader.readLine() ?: return@use
                        val path = requestLine.split(' ').getOrNull(1) ?: "/"
                        var contentLength = 0
                        while (true) {
                            val line = reader.readLine() ?: break
                            if (line.isEmpty()) break
                            if (line.startsWith("Content-Length:", ignoreCase = true)) {
                                contentLength = line.substringAfter(':').trim().toIntOrNull() ?: 0
                            }
                        }
                        if (contentLength > 0) {
                            val skipBuf = CharArray(minOf(contentLength, 4096))
                            var remaining = contentLength
                            while (remaining > 0) {
                                val n = reader.read(skipBuf, 0, minOf(skipBuf.size, remaining))
                                if (n <= 0) break
                                remaining -= n
                            }
                        }
                        val (headers, body) = handler(path)
                        val out = s.getOutputStream()
                        out.write(headers.toByteArray(Charsets.ISO_8859_1))
                        if (body.isNotEmpty()) out.write(body)
                        out.flush()
                    }
                }
            }
        }

        override fun close() {
            closed = true
            runCatching { server.close() }
            runCatching { worker.join(1000) }
        }
    }

    @Test
    fun `probeLanDshHost does not follow 302 redirects on any endpoint and decodes cross-chunk SSE UTF-8`() {
        val trapHits = AtomicInteger(0)
        MiniHttpServer { _ ->
            trapHits.incrementAndGet()
            val body = "{\"dshVersion\":\"9.9.9\",\"hasGbridge\":true}".toByteArray(Charsets.UTF_8)
            val headers = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: ${body.size}\r\nConnection: close\r\n\r\n"
            headers to body
        }.use { trapServer ->
            val trapUrl = "http://127.0.0.1:${trapServer.port}/trap"

            MiniHttpServer { _ ->
                val headers = "HTTP/1.1 302 Found\r\nLocation: $trapUrl\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                headers to ByteArray(0)
            }.use { redirectServer ->
                val redirectMeta = GrassBagBridgePlugin.probeLanDshHost("http://127.0.0.1:${redirectServer.port}")
                assertFalse(redirectMeta.isDsh)
                assertFalse(redirectMeta.hasGbridge)
                assertNull(redirectMeta.dshVersion)
                assertEquals("Redirect on /plugins/events or /gbridge/v1/capabilities must not hit trap", 0, trapHits.get())
            }

            // Also test a valid SSE server with UTF-8 split across 4096B + 302 on /api/session/list
            MiniHttpServer { path ->
                when (path) {
                    "/plugins/events" -> {
                        val pad = "p".repeat(4094)
                        val sse = "data: {\"pad\":\"${pad}中文🎵\",\"release\":{\"version\":\"1.2.3\"},\"surface\":\"desktop\"}\n\n"
                        val body = sse.toByteArray(Charsets.UTF_8)
                        val headers = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream; charset=utf-8\r\nContent-Length: ${body.size}\r\nConnection: close\r\n\r\n"
                        headers to body
                    }
                    "/gbridge/v1/capabilities" -> {
                        val headers = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                        headers to ByteArray(0)
                    }
                    "/api/session/list" -> {
                        val headers = "HTTP/1.1 302 Found\r\nLocation: $trapUrl\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                        headers to ByteArray(0)
                    }
                    else -> {
                        val headers = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                        headers to ByteArray(0)
                    }
                }
            }.use { sseServer ->
                val sseMeta = GrassBagBridgePlugin.probeLanDshHost("http://127.0.0.1:${sseServer.port}")
                assertTrue(sseMeta.isDsh)
                assertEquals("1.2.3", sseMeta.dshVersion)
                assertEquals("desktop", sseMeta.surface)
                assertFalse(sseMeta.hasGbridge)
                assertFalse(sseMeta.requiresAuth)
                assertEquals("Redirect on /api/session/list must not hit trap", 0, trapHits.get())
            }
        }
    }

    private fun testLocalConnectionOpener(portMap: Map<String, Int>): (
        GrassBagBridgePlugin.Companion.ValidatedRemoteAudioTarget,
        InetAddress,
        Int,
    ) -> HttpURLConnection = { target, pinnedAddr, _ ->
        val expectedPublicIp = byteArrayOf(93, 184.toByte(), 216.toByte(), 34)
        assertTrue(
            "Test opener must only receive validated public IP, got: ${pinnedAddr.hostAddress}",
            pinnedAddr.address.contentEquals(expectedPublicIp),
        )
        val localPort = portMap[target.normalizedHost]
            ?: if (target.port > 0) target.port else throw AssertionError("Unexpected host: ${target.normalizedHost}")
        val requestPath = target.uri.rawPath?.takeIf { it.isNotEmpty() } ?: "/"
        val requestFile = if (target.uri.rawQuery != null) "$requestPath?${target.uri.rawQuery}" else requestPath
        val localUrl = URL("http", "127.0.0.1", localPort, requestFile)
        localUrl.openConnection(Proxy.NO_PROXY) as HttpURLConnection
    }

    @Test
    fun `downloadSafeRemoteAndroidAudio blocks 3xx redirects to loopback private IPs DNS rebind and invalid locations`() {
        val cacheDir = tempFolder.newFolder("audio_prefetch_redirect_ssrf")
        val publicAddr = InetAddress.getByAddress(byteArrayOf(93, 184.toByte(), 216.toByte(), 34))
        val loopbackAddr = InetAddress.getByAddress(byteArrayOf(127, 0, 0, 1))
        val privateAddr = InetAddress.getByAddress(byteArrayOf(10, 0, 0, 42))
        val trapHits = AtomicInteger(0)

        MiniHttpServer { _ ->
            trapHits.incrementAndGet()
            val body = "SECRET_INTERNAL_AUDIO".toByteArray(Charsets.UTF_8)
            val headers = "HTTP/1.1 200 OK\r\nContent-Type: audio/mpeg\r\nContent-Length: ${body.size}\r\nConnection: close\r\n\r\n"
            headers to body
        }.use { trapServer ->
            val resolver: (String) -> Array<InetAddress> = { host ->
                when (host) {
                    "cdn.example.com" -> arrayOf(publicAddr)
                    "rebind-loopback.example.com" -> arrayOf(loopbackAddr)
                    "rebind-private.example.com" -> arrayOf(privateAddr)
                    else -> throw UnknownHostException(host)
                }
            }

            val cases = listOf(
                Triple(301, "http://127.0.0.1:${trapServer.port}/secret.mp3", "301->127.0.0.1"),
                Triple(302, "http://localhost:${trapServer.port}/secret.mp3", "302->localhost"),
                Triple(303, "http://10.0.0.1:${trapServer.port}/secret.mp3", "303->10/8"),
                Triple(307, "http://192.168.1.50:${trapServer.port}/secret.mp3", "307->192.168/16"),
                Triple(308, "http://169.254.169.254/latest/meta-data", "308->IMDS"),
                Triple(302, "http://rebind-loopback.example.com:${trapServer.port}/secret.mp3", "302->DNS loopback"),
                Triple(302, "http://rebind-private.example.com:${trapServer.port}/secret.mp3", "302->DNS private"),
                Triple(302, "file:///etc/passwd", "302->file scheme"),
                Triple(302, "http://user:pass@cdn.example.com:${trapServer.port}/secret.mp3", "302->userinfo"),
                Triple(302, "//127.0.0.1:${trapServer.port}/secret.mp3", "302->scheme-relative loopback"),
                Triple(302, "\\\\127.0.0.1\\secret.mp3", "302->backslash"),
                Triple(302, "", "302->missing Location"),
            )

            for ((statusCode, location, label) in cases) {
                MiniHttpServer { _ ->
                    val locHeader = if (location.isNotEmpty()) "Location: $location\r\n" else ""
                    val headers = "HTTP/1.1 $statusCode Redirect\r\n${locHeader}Content-Length: 0\r\nConnection: close\r\n\r\n"
                    headers to ByteArray(0)
                }.use { redirector ->
                    val res = GrassBagBridgePlugin.downloadSafeRemoteAndroidAudio(
                        rawUrl = "http://cdn.example.com:${redirector.port}/start.mp3",
                        cacheDir = cacheDir,
                        hostResolver = resolver,
                        connectionOpener = testLocalConnectionOpener(mapOf("cdn.example.com" to redirector.port)),
                    )
                    assertNull("Expected redirect SSRF block for $label", res.file)
                    assertFalse("Should be policy failure not cancel for $label", res.cancelled)
                    assertNotNull("Expected error message for $label", res.error)
                }
            }

            assertEquals("Trap server must never be reached by blocked redirects", 0, trapHits.get())
            val prefetchDir = File(cacheDir, GrassBagBridgePlugin.ANDROID_AUDIO_PREFETCH_DIR_NAME)
            assertEquals(
                "No temp files should remain after blocked redirects",
                0,
                prefetchDir.listFiles()?.size ?: 0,
            )
        }
    }

    @Test
    fun `downloadSafeRemoteAndroidAudio allows up to 5 valid hops and rejects 6th redirect`() {
        val cacheDir = tempFolder.newFolder("audio_prefetch_hops")
        val publicAddr = InetAddress.getByAddress(byteArrayOf(93, 184.toByte(), 216.toByte(), 34))
        val payload = "ID3-VALID-AUDIO-PAYLOAD".toByteArray(Charsets.UTF_8)
        val finalHits = AtomicInteger(0)

        MiniHttpServer { path ->
            when (path) {
                "/hop0" -> "HTTP/1.1 301 Moved\r\nLocation: /hop1\r\nContent-Length: 0\r\nConnection: close\r\n\r\n" to ByteArray(0)
                "/hop1" -> "HTTP/1.1 302 Found\r\nLocation: /hop2\r\nContent-Length: 0\r\nConnection: close\r\n\r\n" to ByteArray(0)
                "/hop2" -> "HTTP/1.1 303 See Other\r\nLocation: /hop3\r\nContent-Length: 0\r\nConnection: close\r\n\r\n" to ByteArray(0)
                "/hop3" -> "HTTP/1.1 307 Temporary\r\nLocation: /hop4\r\nContent-Length: 0\r\nConnection: close\r\n\r\n" to ByteArray(0)
                "/hop4" -> "HTTP/1.1 308 Permanent\r\nLocation: /hop5.mp3\r\nContent-Length: 0\r\nConnection: close\r\n\r\n" to ByteArray(0)
                "/hop5.mp3" -> {
                    finalHits.incrementAndGet()
                    "HTTP/1.1 200 OK\r\nContent-Type: audio/mpeg\r\nContent-Length: ${payload.size}\r\nConnection: close\r\n\r\n" to payload
                }
                "/too-many-0" -> "HTTP/1.1 302 Found\r\nLocation: /hop0\r\nContent-Length: 0\r\nConnection: close\r\n\r\n" to ByteArray(0)
                else -> "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n" to ByteArray(0)
            }
        }.use { server ->
            val resolver: (String) -> Array<InetAddress> = { arrayOf(publicAddr) }
            val opener = testLocalConnectionOpener(mapOf("cdn.example.com" to server.port))

            // Exactly 5 redirects succeeds
            val ok = GrassBagBridgePlugin.downloadSafeRemoteAndroidAudio(
                rawUrl = "http://cdn.example.com:${server.port}/hop0",
                cacheDir = cacheDir,
                hostResolver = resolver,
                connectionOpener = opener,
            )
            assertNotNull("5 redirects should succeed, got error=${ok.error}", ok.file)
            assertEquals(payload.size.toLong(), ok.bytes)
            assertTrue(ok.file!!.name.endsWith(".mp3"))
            assertTrue(ok.file!!.canonicalPath.startsWith(File(cacheDir, "audio_prefetch").canonicalPath + File.separator))
            assertEquals(String(payload, Charsets.UTF_8), ok.file!!.readText(Charsets.UTF_8))
            assertEquals(1, finalHits.get())
            assertTrue(ok.file!!.delete())

            // 6 redirects fails closed and never reaches /hop5.mp3
            val tooMany = GrassBagBridgePlugin.downloadSafeRemoteAndroidAudio(
                rawUrl = "http://cdn.example.com:${server.port}/too-many-0",
                cacheDir = cacheDir,
                hostResolver = resolver,
                connectionOpener = opener,
            )
            assertNull("6 redirects must be rejected", tooMany.file)
            assertEquals("6th hop must not reach final endpoint", 1, finalHits.get())
            assertEquals(0, File(cacheDir, GrassBagBridgePlugin.ANDROID_AUDIO_PREFETCH_DIR_NAME).listFiles()?.size ?: 0)
        }
    }

    @Test
    fun `downloadSafeRemoteAndroidAudio enforces 25MiB hard cap on Content-Length and streaming body with zero leftover files`() {
        val cacheDir = tempFolder.newFolder("audio_prefetch_cap")
        val publicAddr = InetAddress.getByAddress(byteArrayOf(93, 184.toByte(), 216.toByte(), 34))
        val max25MiB = GrassBagBridgePlugin.ANDROID_AUDIO_MAX_DOWNLOAD_BYTES
        assertEquals(25L * 1024L * 1024L, max25MiB)

        // Case 1: Declared Content-Length > 25 MiB rejected immediately
        MiniHttpServer { _ ->
            val headers = "HTTP/1.1 200 OK\r\nContent-Type: audio/mpeg\r\nContent-Length: ${max25MiB + 1}\r\nConnection: close\r\n\r\n"
            headers to ByteArray(0)
        }.use { headerCapServer ->
            val res = GrassBagBridgePlugin.downloadSafeRemoteAndroidAudio(
                rawUrl = "http://cdn.example.com:${headerCapServer.port}/huge.mp3",
                cacheDir = cacheDir,
                hostResolver = { arrayOf(publicAddr) },
                connectionOpener = testLocalConnectionOpener(mapOf("cdn.example.com" to headerCapServer.port)),
            )
            assertNull("Declared Content-Length > 25MiB must be rejected", res.file)
            assertEquals(0, File(cacheDir, GrassBagBridgePlugin.ANDROID_AUDIO_PREFETCH_DIR_NAME).listFiles()?.size ?: 0)
        }

        // Case 2: Streaming body without Content-Length exceeding 25 MiB aborted and temp file deleted
        val streamServer = ServerSocket(0, 8, InetAddress.getByName("127.0.0.1"))
        val serverThread = thread(isDaemon = true, name = "stream-cap-server") {
            runCatching {
                streamServer.accept().use { sock ->
                    sock.soTimeout = 5000
                    val reader = BufferedReader(InputStreamReader(sock.getInputStream(), Charsets.ISO_8859_1))
                    while (true) {
                        val line = reader.readLine() ?: break
                        if (line.isEmpty()) break
                    }
                    val out = sock.getOutputStream()
                    out.write("HTTP/1.1 200 OK\r\nContent-Type: audio/mpeg\r\nConnection: close\r\n\r\n".toByteArray(Charsets.ISO_8859_1))
                    val chunk = ByteArray(64 * 1024) { 0x41 }
                    var sent = 0L
                    val targetBytes = max25MiB + 256L * 1024L
                    while (sent < targetBytes) {
                        out.write(chunk)
                        sent += chunk.size
                    }
                    out.flush()
                }
            }
        }
        try {
            val res = GrassBagBridgePlugin.downloadSafeRemoteAndroidAudio(
                rawUrl = "http://cdn.example.com:${streamServer.localPort}/stream.mp3",
                cacheDir = cacheDir,
                hostResolver = { arrayOf(publicAddr) },
                connectionOpener = testLocalConnectionOpener(mapOf("cdn.example.com" to streamServer.localPort)),
            )
            assertNull("Stream exceeding 25MiB must be rejected", res.file)
            assertEquals(
                "Aborted oversized download must leave zero temp files",
                0,
                File(cacheDir, GrassBagBridgePlugin.ANDROID_AUDIO_PREFETCH_DIR_NAME).listFiles()?.size ?: 0,
            )
        } finally {
            runCatching { streamServer.close() }
            runCatching { serverThread.join(2000) }
        }
    }

    @Test
    fun `downloadSafeRemoteAndroidAudio supports concurrent cancellation with immediate disconnect and zero temp residue`() {
        val cacheDir = tempFolder.newFolder("audio_prefetch_cancel")
        val publicAddr = InetAddress.getByAddress(byteArrayOf(93, 184.toByte(), 216.toByte(), 34))
        val firstChunkSent = CountDownLatch(1)
        val releaseServer = CountDownLatch(1)

        val slowServer = ServerSocket(0, 8, InetAddress.getByName("127.0.0.1"))
        val serverThread = thread(isDaemon = true, name = "slow-audio-server") {
            runCatching {
                slowServer.accept().use { sock ->
                    sock.soTimeout = 5000
                    val reader = BufferedReader(InputStreamReader(sock.getInputStream(), Charsets.ISO_8859_1))
                    while (true) {
                        val line = reader.readLine() ?: break
                        if (line.isEmpty()) break
                    }
                    val out = sock.getOutputStream()
                    out.write("HTTP/1.1 200 OK\r\nContent-Type: audio/mpeg\r\nContent-Length: 1048576\r\nConnection: close\r\n\r\n".toByteArray(Charsets.ISO_8859_1))
                    out.write(ByteArray(4096) { 0x55 })
                    out.flush()
                    firstChunkSent.countDown()
                    val trickle = ByteArray(1024) { 0x55 }
                    while (!releaseServer.await(25, TimeUnit.MILLISECONDS)) {
                        out.write(trickle)
                        out.flush()
                    }
                }
            }
        }

        val cancelled = AtomicBoolean(false)
        val activeConn = AtomicReference<HttpURLConnection?>(null)
        val resultRef = AtomicReference<GrassBagBridgePlugin.Companion.PrefetchedAudioResult?>(null)
        val doneLatch = CountDownLatch(1)

        val downloadThread = thread(isDaemon = true, name = "cancel-download-worker") {
            val res = GrassBagBridgePlugin.downloadSafeRemoteAndroidAudio(
                rawUrl = "http://cdn.example.com:${slowServer.localPort}/slow.mp3",
                cacheDir = cacheDir,
                hostResolver = { arrayOf(publicAddr) },
                isCancelled = { cancelled.get() },
                onConnectionChanged = { conn -> activeConn.set(conn) },
                connectionOpener = testLocalConnectionOpener(mapOf("cdn.example.com" to slowServer.localPort)),
            )
            resultRef.set(res)
            doneLatch.countDown()
        }

        try {
            assertTrue("Server should send first chunk promptly", firstChunkSent.await(3, TimeUnit.SECONDS))
            // Wait briefly for download loop to block on reading next chunk
            Thread.sleep(50)
            cancelled.set(true)
            runCatching { activeConn.get()?.disconnect() }

            assertTrue("Download should abort promptly upon cancellation", doneLatch.await(3, TimeUnit.SECONDS))
            val res = resultRef.get()
            assertNotNull(res)
            assertNull("Cancelled download must not return a file", res!!.file)
            assertTrue("Cancelled download must report cancelled=true", res.cancelled)
            assertNull("onConnectionChanged(null) must clear tracked connection", activeConn.get())
            assertEquals(
                "Cancelled download must leave zero temp files in audio_prefetch",
                0,
                File(cacheDir, GrassBagBridgePlugin.ANDROID_AUDIO_PREFETCH_DIR_NAME).listFiles()?.size ?: 0,
            )
        } finally {
            releaseServer.countDown()
            runCatching { slowServer.close() }
            runCatching { downloadThread.join(2000) }
            runCatching { serverThread.join(2000) }
        }
    }

    @Test
    fun `downloadSafeRemoteAndroidAudio rejects symlinked audio_prefetch directory fail-closed`() {
        val cacheDir = tempFolder.newFolder("audio_prefetch_symlink_cache")
        val outsideDir = tempFolder.newFolder("outside_target")
        val symlinkPrefetch = File(cacheDir, GrassBagBridgePlugin.ANDROID_AUDIO_PREFETCH_DIR_NAME)
        Files.createSymbolicLink(symlinkPrefetch.toPath(), outsideDir.toPath())

        val dnsCalls = AtomicInteger(0)
        val res = GrassBagBridgePlugin.downloadSafeRemoteAndroidAudio(
            rawUrl = "https://cdn.example.com/track.mp3",
            cacheDir = cacheDir,
            hostResolver = {
                dnsCalls.incrementAndGet()
                arrayOf(InetAddress.getByAddress(byteArrayOf(93, 184.toByte(), 216.toByte(), 34)))
            },
        )
        assertNull("Symlinked audio_prefetch directory must be rejected", res.file)
        assertEquals("Should fail before DNS resolution when prefetch dir is symlink", 0, dnsCalls.get())
        assertEquals(0, outsideDir.listFiles()?.size ?: 0)
    }

    @Test
    fun `openPinnedAudioHttpConnection pins HTTP literal IP and configures HTTPS PinnedAudioSSLSocketFactory with SNI and default HostnameVerifier`() {
        val publicAddr = InetAddress.getByAddress(byteArrayOf(93, 184.toByte(), 216.toByte(), 34))

        // HTTP: connects to pinned IP literal URL and preserves Host header
        val httpTarget = GrassBagBridgePlugin.validateRemoteAudioTarget(
            "http://cdn.example.com:8080/audio/track.mp3?v=2",
            hostResolver = { arrayOf(publicAddr) },
        )
        assertNotNull(httpTarget)
        assertEquals("cdn.example.com:8080", GrassBagBridgePlugin.buildPinnedAudioHttpHostHeader(httpTarget!!))
        val httpConn = GrassBagBridgePlugin.openPinnedAudioHttpConnection(httpTarget)
        assertEquals("http://93.184.216.34:8080/audio/track.mp3?v=2", httpConn.url.toString())
        val observedHost = httpConn.getRequestProperty("Host")
        if (observedHost != null) {
            assertEquals("cdn.example.com:8080", observedHost)
        }

        val httpDefaultPortTarget = GrassBagBridgePlugin.validateRemoteAudioTarget(
            "http://cdn.example.com:80/audio/track.mp3",
            hostResolver = { arrayOf(publicAddr) },
        )
        assertNotNull(httpDefaultPortTarget)
        assertEquals("cdn.example.com", GrassBagBridgePlugin.buildPinnedAudioHttpHostHeader(httpDefaultPortTarget!!))

        val ipv6Target = GrassBagBridgePlugin.validateRemoteAudioTarget(
            "http://[2001:4860:4860::8888]:8080/audio/track.mp3",
            hostResolver = { throw AssertionError("IPv6 literal must not invoke DNS") },
        )
        assertNotNull(ipv6Target)
        assertEquals("[2001:4860:4860::8888]:8080", GrassBagBridgePlugin.buildPinnedAudioHttpHostHeader(ipv6Target!!))
        val ipv6Conn = GrassBagBridgePlugin.openPinnedAudioHttpConnection(ipv6Target)
        assertTrue(ipv6Conn.url.toString().startsWith("http://["))

        // HTTPS: attaches PinnedAudioSSLSocketFactory with original domain SNI and default HostnameVerifier
        val httpsTarget = GrassBagBridgePlugin.validateRemoteAudioTarget(
            "https://cdn.example.com/audio/track.mp3",
            hostResolver = { arrayOf(publicAddr) },
        )
        assertNotNull(httpsTarget)
        val httpsConn = GrassBagBridgePlugin.openPinnedAudioHttpConnection(httpsTarget!!) as HttpsURLConnection
        assertEquals(HttpsURLConnection.getDefaultHostnameVerifier(), httpsConn.hostnameVerifier)
        val pinnedFactory = httpsConn.sslSocketFactory as? GrassBagBridgePlugin.Companion.PinnedAudioSSLSocketFactory
        assertNotNull("HTTPS connection must use PinnedAudioSSLSocketFactory", pinnedFactory)
        assertEquals("cdn.example.com", pinnedFactory!!.expectedHost)
        assertEquals(1, pinnedFactory.pinnedAddresses.size)
        assertTrue(pinnedFactory.pinnedAddresses.first().address.contentEquals(publicAddr.address))

        // Verify configureSni sets SNIHostName and HTTPS endpoint identification for domain host
        val rawSsl = SSLSocketFactory.getDefault().createSocket() as SSLSocket
        try {
            pinnedFactory.configureSni(rawSsl)
            val params = rawSsl.sslParameters
            assertEquals("HTTPS", params.endpointIdentificationAlgorithm)
            val sniNames = params.serverNames.orEmpty().filterIsInstance<SNIHostName>().map { it.asciiName }
            assertEquals(listOf("cdn.example.com"), sniNames)
        } finally {
            runCatching { rawSsl.close() }
        }

        // Verify PinnedAudioSocketFactory dials ONLY the pinned IP even when given a different hostname
        val accepted = CountDownLatch(1)
        val pinnedServer = ServerSocket(0, 4, InetAddress.getByName("127.0.0.1"))
        val acceptThread = thread(isDaemon = true, name = "pinned-tcp-accept") {
            runCatching {
                pinnedServer.accept().use {
                    accepted.countDown()
                }
            }
        }
        try {
            val tcpFactory = GrassBagBridgePlugin.Companion.PinnedAudioSocketFactory(
                pinnedAddresses = listOf(InetAddress.getByAddress(byteArrayOf(127, 0, 0, 1))),
            )
            tcpFactory.createSocket("nonexistent-rebind.invalid", pinnedServer.localPort).use { sock ->
                assertTrue(sock.isConnected)
                assertTrue(accepted.await(2, TimeUnit.SECONDS))
            }
        } finally {
            runCatching { pinnedServer.close() }
            runCatching { acceptThread.join(1000) }
        }
    }
}
