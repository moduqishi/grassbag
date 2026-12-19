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
import java.net.InetAddress
import java.net.ServerSocket
import java.nio.file.Files
import java.util.concurrent.atomic.AtomicInteger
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

        val allowedUrls = listOf(
            "https://cdn.example.com/audio/track.mp3",
            "http://media.example.org:8080/sound.wav?v=1",
            "http://192.168.1.50:8080/audio.mp3",
            "https://[2001:4860:4860::8888]/audio.mp3",
            "http://[::ffff:93.184.216.34]/audio.mp3",
        )
        for (url in allowedUrls) {
            val validated = GrassBagBridgePlugin.validateAndroidAudioSource(url, roots)
            assertNotNull("Expected allow for: $url", validated)
            assertTrue(validated!!.isRemote)
            assertEquals(url, validated.dataSource)
        }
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
}
