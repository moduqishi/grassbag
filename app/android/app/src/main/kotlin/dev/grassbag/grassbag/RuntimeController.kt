package dev.grassbag.grassbag

import android.annotation.SuppressLint
import android.app.ActivityManager
import android.app.Application
import android.content.Context
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.LocalSocket
import android.net.LocalSocketAddress
import android.net.Network
import android.net.NetworkCapabilities
import android.os.Build
import android.os.Environment
import android.os.StatFs
import android.os.SystemClock
import android.os.storage.StorageManager
import android.system.Os
import android.system.OsConstants
import android.util.Log
import org.json.JSONArray
import org.json.JSONObject
import java.io.BufferedReader
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.InputStream
import java.io.InputStreamReader
import java.net.HttpURLConnection
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Proxy
import java.net.ProxySelector
import java.net.Socket
import java.net.SocketAddress
import java.net.URI
import java.net.URL
import javax.net.SocketFactory
import javax.net.ssl.HandshakeCompletedListener
import javax.net.ssl.HttpsURLConnection
import javax.net.ssl.SNIHostName
import javax.net.ssl.SSLParameters
import javax.net.ssl.SSLSession
import javax.net.ssl.SSLSocket
import javax.net.ssl.SSLSocketFactory
import java.nio.file.AtomicMoveNotSupportedException
import java.nio.file.Files
import java.nio.file.LinkOption
import java.nio.file.StandardCopyOption
import java.security.MessageDigest
import java.util.Collections
import java.util.LinkedList
import java.util.Locale
import java.util.TimeZone
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArraySet
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference
import java.util.zip.ZipEntry
import java.util.zip.ZipInputStream
import java.util.zip.ZipOutputStream

interface RuntimeAssetSource {
    val label: String
    fun loadManifest(): JSONObject?
    fun openStream(relPath: String): InputStream?
}

class BundledApkAssetSource(private val ctx: Context) : RuntimeAssetSource {
    override val label = "bundled-apk"
    @Volatile
    private var cachedManifestText: String? = null
    @Volatile
    private var manifestChecked = false
    @Volatile
    private var cachedHasPayloads: Boolean? = null
    @Volatile
    private var cachedRuntimeAssetNames: Set<String>? = null

    fun hasBundledAssets(): Boolean {
        if (!manifestChecked) loadManifest()
        return cachedManifestText != null
    }

    private fun runtimeAssetNames(): Set<String> {
        cachedRuntimeAssetNames?.let { return it }
        val names = runCatching { ctx.assets.list("runtime")?.toSet() ?: emptySet() }.getOrDefault(emptySet())
        cachedRuntimeAssetNames = names
        return names
    }

    fun hasAsset(relPath: String): Boolean {
        if (relPath.isBlank()) return false
        if (relPath.startsWith("runtime/") && relPath.indexOf('/', 8) < 0) {
            return runtimeAssetNames().contains(relPath.substring(8))
        }
        return runCatching {
            ctx.assets.open(relPath).use { true }
        }.getOrDefault(false)
    }

    /**
     * Returns true ONLY when heavy offline container + DSH payloads (`base-arm64.gbag` &
     * `engine-init.gbag`) are physically bundled inside the APK. Lean online-download APKs
     * bundle only `shims.gbag`, `gbridge.gbag`, and `runtime-manifest.json` (~260 KB).
     */
    fun hasBundledRuntimePayloads(): Boolean {
        cachedHasPayloads?.let { return it }
        val manifest = loadManifest()
        val arts = manifest?.optJSONObject("artifacts")
        val baseObj = arts?.optJSONObject("baseRootfs")
        val engineObj = arts?.optJSONObject("engineInit")
        val present = if (baseObj?.optString("delivery") == "remote" || engineObj?.optString("delivery") == "remote") {
            false
        } else {
            val baseAsset = baseObj?.optString("asset", "") ?: ""
            val engineAsset = engineObj?.optString("asset", "") ?: ""
            baseAsset.isNotBlank() &&
                engineAsset.isNotBlank() &&
                hasAsset(baseAsset) &&
                hasAsset(engineAsset)
        }
        cachedHasPayloads = present
        return present
    }

    override fun loadManifest(): JSONObject? {
        if (!manifestChecked) {
            cachedManifestText = runCatching {
                ctx.assets.open("runtime/runtime-manifest.json").use { it.bufferedReader().readText() }
            }.getOrNull()
            manifestChecked = true
        }
        val text = cachedManifestText ?: return null
        return runCatching { JSONObject(text) }.getOrNull()
    }

    override fun openStream(relPath: String): InputStream? = runCatching {
        ctx.assets.open(relPath)
    }.getOrNull()
}

class RemoteHttpAssetSource(private val rootUrl: String) : RuntimeAssetSource {
    override val label = "remote-https"

    private fun openHttpsConnection(
        initialUrl: String,
        connectTimeoutMs: Int,
        readTimeoutMs: Int
    ): HttpURLConnection? {
        val (validatedInitial, originIsLoopback) = runCatching {
            RuntimeController.validateInitialHttpDownloadUrl(initialUrl)
        }.getOrNull() ?: return null
        if (!validatedInitial.protocol.equals("https", ignoreCase = true)) {
            return null
        }
        var current = validatedInitial
        for (hop in 0..5) {
            val validated = runCatching {
                RuntimeController.resolveValidatedHttpDownloadTarget(
                    url = current,
                    allowLoopback = originIsLoopback,
                    allowPrivate = false,
                )
            }.getOrNull() ?: return null
            val conn = runCatching {
                RuntimeController.openPinnedHttpConnection(current, validated)
            }.getOrNull()?.apply {
                instanceFollowRedirects = false
                connectTimeout = connectTimeoutMs
                readTimeout = readTimeoutMs
            } ?: return null
            val code = try {
                conn.responseCode
            } catch (e: Throwable) {
                runCatching { conn.disconnect() }
                throw e
            }
            if (code in 301..303 || code == 307 || code == 308) {
                val rawLoc = conn.getHeaderField("Location")
                runCatching { conn.disconnect() }
                if (rawLoc.isNullOrBlank() || hop == 5) return null
                val next = runCatching {
                    RuntimeController.resolveValidatedRedirectUrl(
                        currentUrl = current,
                        rawLocation = rawLoc,
                        originIsLoopback = originIsLoopback,
                        requireHttps = true,
                    )
                }.getOrNull() ?: return null
                current = next
                continue
            }
            return conn
        }
        return null
    }

    override fun loadManifest(): JSONObject? = runCatching {
        val c = openHttpsConnection(
            "${rootUrl.trimEnd('/')}/runtime-manifest.json",
            connectTimeoutMs = 8000,
            readTimeoutMs = 10000
        ) ?: return@runCatching null
        try {
            if (c.responseCode !in 200..299) return@runCatching null
            if (c.contentLengthLong > MAX_MANIFEST_BYTES) return@runCatching null
            c.inputStream.use { ins ->
                val out = java.io.ByteArrayOutputStream()
                val buf = ByteArray(8192)
                var total = 0L
                while (true) {
                    val n = ins.read(buf)
                    if (n <= 0) break
                    total += n
                    if (total > MAX_MANIFEST_BYTES) return@runCatching null
                    out.write(buf, 0, n)
                }
                JSONObject(out.toString(Charsets.UTF_8.name()))
            }
        } finally {
            c.disconnect()
        }
    }.getOrNull()

    override fun openStream(relPath: String): InputStream? = runCatching {
        val c = openHttpsConnection(
            "${rootUrl.trimEnd('/')}/${relPath.trimStart('/')}",
            connectTimeoutMs = 8000,
            readTimeoutMs = 30000
        ) ?: return@runCatching null
        try {
            if (c.responseCode in 200..299 && c.contentLengthLong <= MAX_PAYLOAD_BYTES) {
                val raw = c.inputStream
                object : java.io.FilterInputStream(raw) {
                    private var bytesRead = 0L

                    private fun checkCap(n: Int): Int {
                        if (n > 0) {
                            bytesRead += n
                            if (bytesRead > MAX_PAYLOAD_BYTES) {
                                throw java.io.IOException("Remote runtime asset exceeds 512 MiB safety cap")
                            }
                        }
                        return n
                    }

                    override fun read(): Int {
                        val b = super.read()
                        if (b >= 0) checkCap(1)
                        return b
                    }

                    override fun read(b: ByteArray, off: Int, len: Int): Int =
                        checkCap(super.read(b, off, len))

                    override fun close() {
                        try {
                            super.close()
                        } finally {
                            runCatching { c.disconnect() }
                        }
                    }
                }
            } else {
                runCatching { c.disconnect() }
                null
            }
        } catch (t: Throwable) {
            runCatching { c.disconnect() }
            throw t
        }
    }.getOrNull()

    companion object {
        private const val MAX_MANIFEST_BYTES = 2L * 1024L * 1024L
        private const val MAX_PAYLOAD_BYTES = 512L * 1024L * 1024L
    }
}

class RuntimeController private constructor(
    private val ctx: Application,
    private val vault: KeystoreVault
) {
    private data class ShellSession(
        val proc: Process,
        val usesPtyBridge: Boolean,
        val cwd: String
    )

    private val listeners = CopyOnWriteArraySet<(String, Map<String, Any?>) -> Unit>()
    private val worker = Executors.newCachedThreadPool()
    private val fgsExecutor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "grassbag-fgs").apply { isDaemon = true }
    }
    private val toolkitExecutor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "grassbag-toolkit").apply { isDaemon = true }
    }
    private val netGenCounter = AtomicInteger(0)
    private val runtimeStateEpoch = AtomicLong(0L)
    private val healthCheckInFlight = AtomicBoolean(false)
    private val adoptedMonitorRunning = AtomicBoolean(false)
    private val keepFgsAcrossStop = AtomicBoolean(false)
    @Volatile
    private var lastHealthProbeAtMs: Long = 0L
    @Volatile
    private var lastResolvWriteKey: String = ""
    @Volatile
    private var lastNetGenKey: String = ""
    private val activeToolkitInstalls = java.util.concurrent.atomic.AtomicInteger(0)
    private val runtimeMutationAdmission = Any()
    private val activeCoreUpgrade = AtomicReference<CoreUpgradeControl?>(null)
    private val upgradeInProgress = AtomicBoolean(false)
    private val bootstrapRunning = AtomicBoolean(false)
    private val bootstrapCancelRequested = AtomicBoolean(false)
    private val activeDownloadConn = AtomicReference<HttpURLConnection?>(null)
    private class BootstrapCancelledException : RuntimeException("已暂停下载，断点进度已保留")
    private val nativeLibDirFile = File(ctx.applicationInfo.nativeLibraryDir)
    private val hasTawcrootBin: Boolean = File(nativeLibDirFile, "libtawcroot.so").exists()
    private val hasProotBin: Boolean = File(nativeLibDirFile, "libproot.so").exists()
    @Volatile
    private var cachedInstalledToolkits: List<String>? = null
    @Volatile private var lastToolkitScanFailureElapsedMs: Long = 0
    private val coalesceScheduler = Executors.newSingleThreadScheduledExecutor { r ->
        Thread(r, "grassbag-event-coalesce").apply { isDaemon = true }
    }
    // 16ms PTY output coalescer (per tabId) with 64KB immediate backpressure flush
    // so heavy `cat`/`npm install` bursts never starve Android's UI Looper.
    private val termPendingLock = Any()
    private val termPendingBuffers = LinkedHashMap<String, StringBuilder>()
    private var termFlushScheduled = false
    // 200ms engine log batching so container boot/apt output crosses EventChannel once per 200ms.
    private val logBatchLock = Any()
    private val pendingLogBatch = ArrayList<String>()
    private var logBatchScheduled = false
    // 180ms progress throttle so tight extraction loops never spam EventChannel.
    private val progressLock = Any()
    private var lastProgressStage: String? = null
    private var lastProgressPct: Int = -1
    private var lastProgressAtMs: Long = 0L
    // In-memory cached copy of runtime-meta.json invalidated on writeMeta().
    private var cachedMetaText: String? = null

    /**
     * Dedicated permanent single-thread process spawner.
     * CRITICAL: `libtawcroot.so` arms Linux `prctl(PR_SET_PDEATHSIG, SIGKILL)`, which binds
     * to the spawning OS THREAD (not process). Spawning via `CachedThreadPool` causes Linux
     * to SIGKILL DSH / shells with exit code 137 exactly 60s later when the idle pool thread
     * expires! This core thread never times out while the app lives, and cleanly reaps child
     * container processes if the app process terminates.
     */
    private val processSpawner = Executors.newSingleThreadExecutor { r ->
        Thread(r, "GrassBag-ProcessSpawner").apply {
            isDaemon = false
            priority = Thread.NORM_PRIORITY
        }
    }

    private fun spawnProcess(pb: ProcessBuilder, beforeDispatch: (() -> Boolean)? = null): Process {
        val result = processSpawner.submit<Result<Process>> {
            runCatching { MainHudPauseGeneration.dispatch(beforeDispatch) { pb.start() } }
        }.get()
        return result.getOrThrow()
    }

    private val bundled = BundledApkAssetSource(ctx)
    private val shells = ConcurrentHashMap<String, ShellSession>()

    val homeDir = File(ctx.filesDir, "volumes/home")
    val slotsRoot = File(ctx.filesDir, "volumes/dsh-slots")
    val slotA = File(slotsRoot, "slot-a")
    val slotB = File(slotsRoot, "slot-b")
    val containersRoot = File(ctx.filesDir, "containers")
    val ubuntuRoot = File(containersRoot, "ubuntu-24.04.5")
    val shimsRoot = File(ctx.filesDir, "shims")
    val runRoot = File(ctx.filesDir, "run")
    val runtimeDownloadsDir = File(ctx.filesDir, "runtime-downloads")
    val prootTmpDir = File(ctx.cacheDir, "proot-tmp")
    val tawcTmpDir = File(ctx.cacheDir, "tawc-tmp")

    private val metaFile = File(slotsRoot, "runtime-state.json")
    private val aptFile = File(homeDir, ".grassbag/apt-manifest.json")
    private val pidFile = File(runRoot, "dsh-engine.pid")

    val bridgeSocket = File(runRoot, "bridge.sock")
    val phoneSocket = File(runRoot, "phone-control.sock")
    val droidSocket = File(runRoot, "droid.sock")

    val bridgeToken: String
    private val phoneDaemon: PhoneControlDaemon
    private val droidDaemon: DroidBridgeDaemon

    @Volatile
    private var dshProcess: Process? = null
    @Volatile
    private var adoptedRunning: Boolean = false
    @Volatile
    private var engineState: String = "stopped" // stopped | starting | running | error
    @Volatile
    private var lastEngineError: String? = null
    @Volatile
    private var lastCapabilitiesDshVersion: String? = null
    @Volatile
    private var dshWebUrl: String? = null
    @Volatile
    private var localWebUiEnabled: Boolean = false
    @Volatile
    private var cachedDnsServers: List<String>? = null
    @Volatile
    private var cachedDnsAtMs: Long = 0L
    @Volatile
    private var ptySupportedCache: Boolean? = null
    @Volatile
    private var cachedCanBindDevPts: Boolean? = null
    @Volatile
    private var lastObservedNetHandle: Long? = null
    @Volatile
    private var lastObservedLinkFingerprint: String? = null
    @Volatile
    private var lastBackgroundedAtMs: Long = 0L
    @Volatile
    private var lastEngineBootMs: Long = 0L
    @Volatile
    private var lastEngineEndpointsCount: Int = 0
    @Volatile
    private var activeExecutorUsed: String? = null
    @Volatile
    private var etcPrepared: Boolean = false
    @Volatile
    private var verifiedContainerExtracted: Boolean = false
    private val verifiedExtractedSlots: MutableSet<String> = ConcurrentHashMap.newKeySet()
    @Volatile
    private var cachedSharedDir: File? = null
    @Volatile
    private var cachedHomeSizeKb: Long = 0L
    @Volatile
    private var lastHomeSizeAtMs: Long = 0L
    @Volatile
    private var activeStartupLatch: CountDownLatch? = null
    @Volatile
    private var activeStartupEpoch: Int = -1

    private val homeSizeRefreshing = AtomicBoolean(false)
    private val toolkitsRefreshing = AtomicBoolean(false)
    private val attachmentSymlinkSweepScheduled = AtomicBoolean(false)
    private val createdAtElapsedMs = SystemClock.elapsedRealtime()
    private val prewarmTriggered = AtomicBoolean(false)
    private val autoRecoverPending = AtomicBoolean(false)
    private val stopEpoch = AtomicInteger(0)
    private val autoRestartLock = Any()
    private val recentAutoRestartMs = LinkedList<Long>()
    private val networkCallbackRegistered = AtomicBoolean(false)
    private val lastNetworkNotifyMs = AtomicLong(0L)
    private var networkCallback: ConnectivityManager.NetworkCallback? = null
    private val engineLogs = Collections.synchronizedList(LinkedList<String>())
    private val engineLock = Any()
    private val bootstrapLock = Any()
    private val metaLock = Any()
    private val dnsLock = Any()
    private val etcLock = Any()
    private val readinessSignal = Object()

    fun addListener(listener: (String, Map<String, Any?>) -> Unit) {
        listeners.add(listener)
    }

    fun removeListener(listener: (String, Map<String, Any?>) -> Unit) {
        listeners.remove(listener)
    }

    fun ownsForegroundService(): Boolean =
        bootstrapRunning.get() ||
            upgradeInProgress.get() ||
            activeToolkitInstalls.get() > 0 ||
            autoRecoverPending.get() ||
            engineState == "starting" ||
            isEngineAlive()

    fun cancelLocalSessionsAsync(sessionIds: List<String>) {
        val unique = sessionIds.map { it.trim() }.filter { it.isNotEmpty() }.distinct()
        if (unique.isEmpty()) return
        worker.execute {
            for (sid in unique) {
                cancelLocalSessionSync(sid)
            }
        }
    }

    private fun cancelLocalSessionSync(sessionId: String): Boolean {
        val encoded = runCatching { android.net.Uri.encode(sessionId) }.getOrDefault(sessionId)
        val path = "/gbridge/v1/sessions/$encoded/cancel?source=native-emergency"
        if (bridgeSocket.exists()) {
            val udsOk = runCatching {
                val sock = LocalSocket(LocalSocket.SOCKET_STREAM)
                try {
                    sock.connect(LocalSocketAddress(bridgeSocket.absolutePath, LocalSocketAddress.Namespace.FILESYSTEM))
                    sock.soTimeout = 2500
                    val body = "{}"
                    val req = "POST $path HTTP/1.1\r\n" +
                        "Host: localhost\r\n" +
                        "Authorization: Bearer $bridgeToken\r\n" +
                        "Content-Type: application/json\r\n" +
                        "Content-Length: ${body.length}\r\n" +
                        "Connection: close\r\n\r\n$body"
                    sock.outputStream.write(req.toByteArray(Charsets.UTF_8))
                    sock.outputStream.flush()
                    val buf = ByteArray(256)
                    val n = sock.inputStream.read(buf)
                    val firstLine = if (n > 0) String(buf, 0, n, Charsets.UTF_8).substringBefore("\r\n") else ""
                    val code = firstLine.split(' ').getOrNull(1)?.toIntOrNull() ?: -1
                    code in 200..299
                } finally {
                    runCatching { sock.close() }
                }
            }.getOrDefault(false)
            if (udsOk) {
                appendLog("[runtime] emergency-stop cancelled local session $sessionId via UDS")
                return true
            }
        }
        val httpOk = runCatching {
            val conn = openLocalLoopbackBearerConnection(
                port = LOCAL_DSH_PORT,
                path = path,
                bearerToken = bridgeToken,
                method = "POST",
                connectTimeoutMs = 800,
                readTimeoutMs = 2000,
                contentType = "application/json",
                doOutput = true,
            )
            try {
                conn.outputStream.use { it.write("{}".toByteArray(Charsets.UTF_8)) }
                conn.responseCode in 200..299
            } finally {
                conn.disconnect()
            }
        }.getOrDefault(false)
        if (httpOk) {
            appendLog("[runtime] emergency-stop cancelled local session $sessionId via HTTP")
        }
        return httpOk
    }

    fun currentEngineStateEvent(): Map<String, Any?> {
        val alive = isEngineAlive()
        val effective = if (alive) engineState else if (engineState == "running") "stopped" else engineState
        return mapOf(
            "state" to effective,
            "error" to lastEngineError,
            "dshWebUrl" to (dshWebUrl ?: "http://127.0.0.1:$LOCAL_DSH_PORT"),
            "udsReady" to (alive && effective == "running" && bridgeSocket.exists()),
            "stateEpoch" to runtimeStateEpoch.get()
        )
    }

    fun currentEngineReadyEvent(): Map<String, Any?> {
        val ver = lastCapabilitiesDshVersion ?: readMeta().optString("dshVersion", "0.2.2-rc.5")
        val exec = activeExecutorUsed ?: effectiveExecutorMode()
        return mapOf(
            "bridgeSocketPath" to bridgeSocket.absolutePath,
            "bridgeHttpUrl" to "http://127.0.0.1:$LOCAL_DSH_PORT",
            "dshWebUrl" to (dshWebUrl ?: "http://127.0.0.1:$LOCAL_DSH_PORT"),
            "bridgeToken" to bridgeToken,
            "dshVersion" to ver,
            "executorMode" to exec,
            "bootMs" to lastEngineBootMs,
            "endpointsCount" to lastEngineEndpointsCount,
            "udsReady" to bridgeSocket.exists(),
            "stateEpoch" to runtimeStateEpoch.get()
        )
    }

    private fun tryReserveAutoRestartSlot(): Boolean = synchronized(autoRestartLock) {
        val now = SystemClock.elapsedRealtime()
        while (recentAutoRestartMs.isNotEmpty() && now - recentAutoRestartMs.first() > 5 * 60 * 1000L) {
            recentAutoRestartMs.removeFirst()
        }
        if (recentAutoRestartMs.size >= 3) {
            return false
        }
        recentAutoRestartMs.addLast(now)
        true
    }

    private fun nextAutoRestartBackoffMs(): Long = synchronized(autoRestartLock) {
        when (recentAutoRestartMs.size) {
            1 -> 600L
            2 -> 1500L
            else -> 3000L
        }
    }

    private fun isEngineAliveFast(): Boolean =
        dshProcess != null || adoptedRunning || engineState == "running"

    private fun formatIdleEngineBannerDetail(rawVersion: String?): String {
        val clean = rawVersion?.trim().orEmpty()
        return if (clean.isNotEmpty()) "DSH $clean · 后台待命保活" else "后台待命保活"
    }

    fun ensureForegroundServiceIfRunning() {
        val prevBgMs = lastBackgroundedAtMs
        val elapsedSinceBg = if (prevBgMs > 0L) SystemClock.elapsedRealtime() - prevBgMs else 0L
        if (prevBgMs > 0L) {
            lastBackgroundedAtMs = 0L
        }
        worker.execute {
            runCatching {
                if (isEngineAliveFast() && elapsedSinceBg >= 5_000L) {
                    // Android OEM firewalls & mobile NATs frequently reap idle TLS keep-alive sockets
                    // while the app is backgrounded/dozing without firing ConnectivityManager callbacks.
                    // Refresh container DNS and bump net-gen so the very next LLM turn uses fresh sockets.
                    refreshContainerDns(forceFresh = true)
                    writeNetGenFile("foreground_resume")
                }
                if (ownsForegroundService() && !GrassBagEngineService.isServiceActive()) {
                    val ver = lastCapabilitiesDshVersion ?: readMeta().optString("dshVersion", "0.2.2-rc.5")
                    val (heading, detail) = when {
                        bootstrapRunning.get() -> "正在部署 GrassBag 本机环境" to "容器与 DSH 引擎部署进行中…"
                        upgradeInProgress.get() -> "正在升级 GrassBag 本机引擎" to "双槽位安全更新进行中…"
                        activeToolkitInstalls.get() > 0 -> "正在安装容器工具包" to "APT 工具链后台安装中…"
                        engineState == "starting" || autoRecoverPending.get() -> "GrassBag 正在启动本机引擎…" to "后台持续启动中，完成后自动保活"
                        else -> "GrassBag 本机引擎运行中" to formatIdleEngineBannerDetail(ver)
                    }
                    GrassBagEngineService.startOrUpdate(
                        ctx = ctx,
                        heading = heading,
                        detail = detail,
                        preserveExistingBannerIfActive = GrassBagBridgePlugin.hasActiveUi()
                    )
                }
            }
        }
    }

    /**
     * Called synchronously from `MainActivity.onPause()` BEFORE the Activity loses foreground
     * importance: ensures `GrassBagEngineService` is promoted while foreground-eligible AND holds
     * CPU WakeLock + low-latency WifiLock so switching to other apps never freezes DSH or drops
     * active DeepSeek HTTPS streams!
     *
     * Avoids `/proc`, `runtime-state.json`, or network probes on the UI thread, and preserves any
     * active Flutter banner so pulling down the notification shade never causes banner ping-pong.
     */
    fun onActivityBackgrounded() {
        lastBackgroundedAtMs = SystemClock.elapsedRealtime()
        val alive = isEngineAliveFast()
        val starting = engineState == "starting"
        val isBootstrapOrUpgrade = upgradeInProgress.get() || bootstrapRunning.get()
        val hasActiveWork = GrassBagEngineService.hasNativeActiveWork() ||
            activeToolkitInstalls.get() > 0 ||
            isBootstrapOrUpgrade
        if (!alive && !starting && !hasActiveWork) return
        val preserveUiBanner = !isBootstrapOrUpgrade && !starting && GrassBagBridgePlugin.hasActiveUi()
        if (hasActiveWork) {
            val isPhone = SafetyGate.hasActiveTurn()
            GrassBagEngineService.startOrUpdate(
                ctx = ctx,
                heading = if (isPhone) "GrassBag 正在操控手机" else "GrassBag 正在后台执行任务",
                detail = if (isPhone) "操作执行中并保持网络稳定 · 可在悬浮岛随时暂停" else "保持后台 CPU 与网络通道畅通，防止切应用断连",
                wakeLockMs = 15 * 60 * 1000L,
                holdWifiLock = true,
                preserveExistingBannerIfActive = preserveUiBanner,
                callerIsForeground = true
            )
        } else if (starting) {
            GrassBagEngineService.startOrUpdate(
                ctx = ctx,
                heading = "GrassBag 正在启动本机引擎…",
                detail = "后台持续启动中，完成后自动保活",
                wakeLockMs = 3 * 60 * 1000L,
                holdWifiLock = true,
                callerIsForeground = true
            )
        } else {
            // Brief 120s grace WakeLock + WifiLock on app switches so copying content, OAuth sign-in,
            // or immediate background handoffs never freeze the container or poison pooled sockets.
            GrassBagEngineService.startOrUpdate(
                ctx = ctx,
                heading = "GrassBag 本机引擎运行中",
                detail = formatIdleEngineBannerDetail(lastCapabilitiesDshVersion),
                wakeLockMs = 120_000L,
                holdWifiLock = true,
                nativeGraceLock = true,
                preserveExistingBannerIfActive = preserveUiBanner,
                callerIsForeground = true
            )
        }
    }

    private fun emit(type: String, payload: Map<String, Any?>) {
        val stamped = if (type == "engine_state" || type == "engine_ready") {
            val epoch = runtimeStateEpoch.incrementAndGet()
            if (payload.containsKey("stateEpoch")) payload else payload + ("stateEpoch" to epoch)
        } else {
            payload
        }
        for (l in listeners) {
            runCatching { l(type, stamped) }
        }
    }

    init {
        prepareLayoutFast()
        // Fast-path local-only UDS loopback tokens stored in `0600` `runRoot/.local-tokens`
        // (same UID-isolated `0700` directory as `bridge.sock` & `.boot-*.json`): avoids paying a
        // 30-120ms cold AndroidKeyStore TEE/Keymaster Binder decrypt inside `synchronized(getInstance)`!
        // Seamless one-time migration from legacy KeystoreVault preserves surviving daemon adoption.
        var bTok: String? = null
        var pTok: String? = null
        var dTok: String? = null
        val localTokensFile = File(runRoot, ".local-tokens")
        val fastRaw = runCatching { if (localTokensFile.isFile) localTokensFile.readText(Charsets.UTF_8) else null }.getOrNull()
        if (!fastRaw.isNullOrBlank()) {
            runCatching {
                val obj = JSONObject(fastRaw)
                bTok = obj.optString("bridge", "").takeIf { it.isNotEmpty() }
                pTok = obj.optString("phone", "").takeIf { it.isNotEmpty() }
                dTok = obj.optString("droid", "").takeIf { it.isNotEmpty() }
            }
        }
        if (bTok == null || pTok == null || dTok == null) {
            val packed = runCatching { vault.getSecret(PACKED_LOCAL_TOKENS_KEY) }.getOrNull()
            if (!packed.isNullOrBlank()) {
                runCatching {
                    val obj = JSONObject(packed)
                    bTok = bTok ?: obj.optString("bridge", "").takeIf { it.isNotEmpty() }
                    pTok = pTok ?: obj.optString("phone", "").takeIf { it.isNotEmpty() }
                    dTok = dTok ?: obj.optString("droid", "").takeIf { it.isNotEmpty() }
                }
            }
            if (bTok == null || pTok == null || dTok == null) {
                bTok = bTok ?: vault.generateRandomToken(32)
                pTok = pTok ?: vault.generateRandomToken(24)
                dTok = dTok ?: vault.generateRandomToken(24)
            }
            val json = JSONObject()
                .put("bridge", bTok)
                .put("phone", pTok)
                .put("droid", dTok)
                .toString()
            runCatching {
                val tmp = File(runRoot, ".local-tokens.tmp.${android.os.Process.myPid()}")
                tmp.writeText(json, Charsets.UTF_8)
                runCatching { Os.chmod(tmp.absolutePath, 0x180) }
                runCatching { Os.rename(tmp.absolutePath, localTokensFile.absolutePath) }.onFailure {
                    if (!tmp.renameTo(localTokensFile)) {
                        localTokensFile.writeText(json, Charsets.UTF_8)
                        runCatching { Os.chmod(localTokensFile.absolutePath, 0x180) }
                        runCatching { tmp.delete() }
                    }
                }
            }
            // Also persist newly minted tokens back to KeystoreVault off the constructor lock as durable backup.
            worker.execute {
                runCatching { vault.putSecret(PACKED_LOCAL_TOKENS_KEY, json) }
            }
        }
        bridgeToken = bTok!!
        phoneDaemon = PhoneControlDaemon(ctx, phoneSocket, pTok!!, ::emit)
        droidDaemon = DroidBridgeDaemon(ctx, droidSocket, dTok!!)
        // Start local UDS daemons FIRST off the constructor lock so sockets are ready before
        // DSH spawns, followed by SafetyGate & ConnectivityManager callback!
        worker.execute {
            runCatching { phoneDaemon.start() }
            runCatching { droidDaemon.start() }
            runCatching {
                if (isContainerExtracted()) {
                    ensureContainerAdbOverlaySync()
                    ensureContainerAgentCliOverlaySync()
                }
            }
            runCatching {
                SafetyGate.init(ctx)
                SafetyGate.addEmergencyStopListener { sessionIds ->
                    cancelLocalSessionsAsync(sessionIds)
                }
            }
            runCatching { registerNetworkDnsWatcher() }
        }
    }

    private fun writeNetGenFile(reason: String) {
        if (!runRoot.isDirectory) return
        runCatching {
            val useProxy = runCatching { readMeta().optBoolean("useSystemProxy", false) }.getOrDefault(false)
            val proxyInfo = if (useProxy) resolveSystemProxyInfo() else null
            val proxyUrl = proxyInfo?.first ?: ""
            val noProxy = proxyInfo?.second ?: "127.0.0.1,localhost,::1"
            val gen = netGenCounter.incrementAndGet()
            val payload = JSONObject()
                .put("gen", gen)
                .put("reason", reason)
                .put("proxyUrl", proxyUrl)
                .put("noProxy", noProxy)
                .put("ts", System.currentTimeMillis())
                .toString()
            val key = "$proxyUrl|$noProxy|$reason"
            lastNetGenKey = key
            val target = File(runRoot, "net-gen")
            val tmp = File(runRoot, "net-gen.tmp.${android.os.Process.myTid()}")
            tmp.writeText(payload, Charsets.UTF_8)
            runCatching { Os.chmod(tmp.absolutePath, 0x180) }
            runCatching { Os.rename(tmp.absolutePath, target.absolutePath) }.onFailure {
                target.writeText(payload, Charsets.UTF_8)
                runCatching { tmp.delete() }
            }
        }
    }

    private fun registerNetworkDnsWatcher() {
        if (!networkCallbackRegistered.compareAndSet(false, true)) return
        runCatching {
            val cm = ctx.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager ?: return
            val initialActive = cm.activeNetwork?.networkHandle
            if (initialActive != null) {
                lastObservedNetHandle = initialActive
            }
            fun notifyNetworkChanged(reason: String) {
                writeNetGenFile(reason)
                val now = System.currentTimeMillis()
                val prev = lastNetworkNotifyMs.get()
                if (now - prev >= 500L && lastNetworkNotifyMs.compareAndSet(prev, now)) {
                    emit("network_changed", mapOf("ts" to now, "reason" to reason))
                }
            }
            val cb = object : ConnectivityManager.NetworkCallback() {
                override fun onAvailable(network: Network) {
                    val handle = network.networkHandle
                    val prevHandle = lastObservedNetHandle
                    val switched = prevHandle != null && prevHandle != handle
                    lastObservedNetHandle = handle
                    // If app started offline (prevHandle == -1L from onLost or null when offline),
                    // treat first online network arrival as a real handoff!
                    val recoveredFromOffline = prevHandle == -1L
                    if (!switched && !recoveredFromOffline && cachedDnsServers != null) return
                    cachedDnsAtMs = 0L
                    worker.execute {
                        refreshContainerDns(forceFresh = true)
                        if (switched || recoveredFromOffline) {
                            notifyNetworkChanged(if (recoveredFromOffline) "online_recovered" else "network_switched")
                        }
                    }
                }

                override fun onLost(network: Network) {
                    val handle = network.networkHandle
                    if (lastObservedNetHandle == handle) {
                        lastObservedNetHandle = -1L
                    }
                    cachedDnsAtMs = 0L
                    worker.execute {
                        notifyNetworkChanged("network_lost")
                    }
                }

                override fun onLinkPropertiesChanged(network: Network, linkProperties: LinkProperties) {
                    val handle = network.networkHandle
                    val prevHandle = lastObservedNetHandle
                    val switched = prevHandle != null && prevHandle != handle
                    lastObservedNetHandle = handle
                    val linkFingerprint = buildString {
                        append(linkProperties.interfaceName ?: "")
                        append('|')
                        append(
                            linkProperties.linkAddresses
                                .mapNotNull { it.address?.hostAddress }
                                .sorted()
                                .joinToString(",")
                        )
                        append('|')
                        val lp = linkProperties.httpProxy
                        if (lp != null) {
                            append(lp.host ?: "")
                            append(':')
                            append(lp.port)
                            append(':')
                            append(lp.exclusionList?.joinToString(",") ?: "")
                        }
                    }
                    val prevFingerprint = lastObservedLinkFingerprint
                    lastObservedLinkFingerprint = linkFingerprint
                    val linkChanged = prevFingerprint != null && prevFingerprint != linkFingerprint
                    worker.execute {
                        // Reuse the `linkProperties` argument directly (0 extra ConnectivityManager Binder IPC!).
                        val dnsChanged = refreshContainerDnsFromLinkProperties(linkProperties)
                        if (switched || dnsChanged || linkChanged) {
                            val reason = when {
                                switched -> "link_switched"
                                linkChanged && !dnsChanged -> "proxy_or_ip_changed"
                                else -> "dns_or_proxy_changed"
                            }
                            notifyNetworkChanged(reason)
                        }
                    }
                }
            }
            networkCallback = cb
            cm.registerDefaultNetworkCallback(cb)
        }.onFailure {
            networkCallbackRegistered.set(false)
        }
    }

    private fun prepareLayoutFast() {
        val alreadyPrepared = homeDir.isDirectory &&
            runRoot.isDirectory &&
            slotsRoot.isDirectory &&
            shimsRoot.isDirectory &&
            aptFile.isFile
        if (alreadyPrepared) {
            // Defer DNS refresh off constructor lock if `/etc` was already configured.
            if (ubuntuRoot.isDirectory && File(ubuntuRoot, "etc/.grassbag-etc-v2").isFile) {
                etcPrepared = true
                worker.execute { runCatching { refreshContainerDns() } }
                return
            }
            if (ubuntuRoot.exists()) {
                ensureContainerEtcFiles()
            }
            return
        }
        prepareLayout()
    }

    private fun prepareLayout() {
        listOf(
            homeDir,
            File(homeDir, "workspace"),
            File(homeDir, ".dsh"),
            File(homeDir, ".cache/node-compile-cache"),
            File(homeDir, ".local/bin"),
            File(homeDir, ".grassbag"),
            slotA,
            slotB,
            containersRoot,
            shimsRoot,
            runRoot,
            runtimeDownloadsDir,
            prootTmpDir,
            tawcTmpDir
        ).forEach { it.mkdirs() }

        runRoot.setReadable(false, false)
        runRoot.setWritable(false, false)
        runRoot.setExecutable(false, false)
        runRoot.setReadable(true, true)
        runRoot.setWritable(true, true)
        runRoot.setExecutable(true, true)

        if (!aptFile.exists()) {
            aptFile.writeText(
                JSONObject()
                    .put("packages", JSONArray(listOf("ubuntu-base-24.04.5", "nodejs-24.22.3", "dsh-0.2.2-rc.5")))
                    .toString(2)
            )
        }
        if (ubuntuRoot.exists()) {
            ensureContainerEtcFiles()
        }
    }

    private fun buildPrioritizedDnsList(systemAddrs: Iterable<java.net.InetAddress>?): List<String> {
        val ipv4 = LinkedHashSet<String>()
        val ipv6 = LinkedHashSet<String>()
        systemAddrs?.forEach { addr ->
            if (addr.isLoopbackAddress || addr.isLinkLocalAddress) return@forEach
            val host = addr.hostAddress?.substringBefore('%')?.trim() ?: return@forEach
            if (host.isEmpty() || host == "127.0.0.1" || host == "::1" || host.startsWith("fe80:", ignoreCase = true)) {
                return@forEach
            }
            if (host.contains(':')) ipv6.add(host) else ipv4.add(host)
        }
        // glibc's `/etc/resolv.conf` strictly obeys MAXNS = 3: put up to 2 system resolvers (IPv4 first)
        // plus 1 reliable public fallback in the first 3 slots so unreachable carrier/IPv6 resolvers
        // NEVER crowd out the fallback!
        val prioritized = LinkedHashSet<String>()
        for (s in ipv4) {
            if (prioritized.size >= 2) break
            prioritized.add(s)
        }
        for (s in ipv6) {
            if (prioritized.size >= 2) break
            prioritized.add(s)
        }
        prioritized.add("223.5.5.5")
        prioritized.add("8.8.8.8")
        prioritized.add("1.1.1.1")
        return prioritized.toList()
    }

    private fun formatResolvConf(servers: List<String>): String {
        val sb = StringBuilder()
        // Cap glibc per-nameserver stall to 2s x 2 attempts instead of default 5s x 2 x 3 = 30s!
        sb.append("options timeout:2 attempts:2\n")
        for (s in servers.take(3)) {
            sb.append("nameserver ").append(s).append('\n')
        }
        return sb.toString()
    }

    private fun resolveSystemDnsServers(forceFresh: Boolean = false): List<String> {
        val now = SystemClock.elapsedRealtime()
        val cached = cachedDnsServers
        if (!forceFresh && cached != null && now - cachedDnsAtMs < 3_000L) {
            return cached
        }
        val sysAddrs = runCatching {
            val cm = ctx.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
            cm?.getLinkProperties(cm.activeNetwork)?.dnsServers
        }.getOrNull()
        val resolved = buildPrioritizedDnsList(sysAddrs)
        cachedDnsServers = resolved
        cachedDnsAtMs = now
        return resolved
    }

    private fun resolveSystemProxyInfo(): Pair<String, String>? {
        return runCatching {
            val cm = ctx.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager ?: return null
            val proxy = cm.defaultProxy ?: return null
            val proxyUrl = normalizeSystemProxyUrl(proxy.host, proxy.port) ?: return null
            val exclusions = LinkedHashSet<String>().apply {
                add("127.0.0.1")
                add("localhost")
                add("::1")
                proxy.exclusionList?.forEach { raw ->
                    val cleaned = raw.trim()
                    if (cleaned.isNotEmpty()) add(cleaned)
                }
            }
            proxyUrl to exclusions.joinToString(",")
        }.getOrNull()
    }

    private fun refreshContainerDnsFromLinkProperties(lp: LinkProperties): Boolean {
        val resolved = buildPrioritizedDnsList(lp.dnsServers)
        var changed = false
        synchronized(dnsLock) {
            cachedDnsServers = resolved
            cachedDnsAtMs = SystemClock.elapsedRealtime()
            if (!ubuntuRoot.exists()) return false
            runCatching {
                val etcDir = File(ubuntuRoot, "etc")
                etcDir.mkdirs()
                val wantResolv = formatResolvConf(resolved)
                val resolv = File(etcDir, "resolv.conf")
                val curResolv = runCatching { if (resolv.isFile) resolv.readText() else null }.getOrNull()
                if (curResolv != wantResolv) {
                    changed = true
                    lastResolvWriteKey = wantResolv
                    val tmp = File(etcDir, "resolv.conf.tmp.${android.os.Process.myTid()}")
                    tmp.writeText(wantResolv)
                    runCatching { Os.rename(tmp.absolutePath, resolv.absolutePath) }.onFailure {
                        runCatching { Os.remove(resolv.absolutePath) }
                        if (!tmp.renameTo(resolv)) {
                            resolv.writeText(wantResolv)
                            runCatching { tmp.delete() }
                        }
                    }
                }
            }
        }
        return changed
    }

    private fun refreshContainerDns(forceFresh: Boolean = false) {
        if (!ubuntuRoot.exists()) return
        synchronized(dnsLock) {
            runCatching {
                val etcDir = File(ubuntuRoot, "etc")
                etcDir.mkdirs()
                val wantResolv = formatResolvConf(resolveSystemDnsServers(forceFresh = forceFresh))
                val resolv = File(etcDir, "resolv.conf")
                val curResolv = runCatching { if (resolv.isFile) resolv.readText() else null }.getOrNull()
                if (curResolv != wantResolv) {
                    lastResolvWriteKey = wantResolv
                    val tmp = File(etcDir, "resolv.conf.tmp.${android.os.Process.myTid()}")
                    tmp.writeText(wantResolv)
                    runCatching { Os.rename(tmp.absolutePath, resolv.absolutePath) }.onFailure {
                        runCatching { Os.remove(resolv.absolutePath) }
                        if (!tmp.renameTo(resolv)) {
                            resolv.writeText(wantResolv)
                            runCatching { tmp.delete() }
                        }
                    }
                }
            }
        }
    }

    private fun currentCordisPatchHeader(includeWebUiBundles: Boolean = localWebUiEnabled): String =
        AndroidBridgePatch.header(includeWebUiBundles)

    private fun cordisPatchFileName(includeWebUiBundles: Boolean = localWebUiEnabled): String =
        if (includeWebUiBundles) "cordis.patch.full.yml" else "cordis.patch.slim.yml"

    private fun writeAndroidCordisPatch(
        patchFile: File,
        includeWebUiBundles: Boolean = localWebUiEnabled,
        slotName: String? = null
    ) {
        patchFile.parentFile?.mkdirs()
        // Insert zero-patch dsh-gbridge and disable dead desktop-only/telemetry/HMR plugins on Android.
        // In default slim native mode (`includeWebUiBundles == false`), also disable `modules`
        // (`dsh-client-modules`, which otherwise synchronously reads & hashes 9.29 MB of unused
        // browser client bundles on every boot) plus the 46 verified pure no-op browser-only UI
        // host stubs, while keeping EVERY host service, RPC, and settings-bearing plugin intact!
        // Opening Official WebUI on local Android automatically switches to full mode on demand.
        val resolvedSlot = if (slotName == "slot-a" || slotName == "slot-b") slotName else "current"
        val sb = StringBuilder(2304)
        sb.append(AndroidBridgePatch.prefix(currentCordisPatchHeader(includeWebUiBundles), resolvedSlot))
        val coreVersion = runCatching {
            val pkg = File(patchFile.parentFile?.parentFile, "node_modules/@deepseek-ai/dsh/package.json")
            if (pkg.isFile && pkg.length() in 1..262_144L) {
                val data = JSONObject(pkg.readText())
                if (data.optString("name") == "@deepseek-ai/dsh") data.optString("version") else ""
            } else ""
        }.getOrDefault("")
        if (AndroidBridgePatch.usesLegacyPermissionOverlay(coreVersion)) {
            // Android tawcroot/PRoot provides container-level isolation without kernel user_ns/bwrap or
            // Landlock; map permission presets to `sandbox: danger-full-access` while preserving `approval: ask`
            // on `workspace-write`/`read-only` so bash/fs tools never fail with `SANDBOX_UNAVAILABLE`.
            sb.append("- id: permission\n")
            sb.append("  config:\n")
            sb.append("    presets:\n")
            sb.append("      read-only:\n")
            sb.append("        sandbox: danger-full-access\n")
            sb.append("        approval: ask\n")
            sb.append("      workspace-write:\n")
            sb.append("        sandbox: danger-full-access\n")
            sb.append("        approval: ask\n")
            sb.append("      danger-full-access:\n")
            sb.append("        sandbox: danger-full-access\n")
            sb.append("        approval: never\n")
        }
        for (id in ALWAYS_DISABLED_ANDROID_PLUGINS) {
            sb.append("- id: ").append(id).append("\n  disabled: true\n")
        }
        if (!includeWebUiBundles) {
            for (id in SLIM_NATIVE_DISABLED_BROWSER_PLUGINS) {
                sb.append("- id: ").append(id).append("\n  disabled: true\n")
            }
        }
        patchFile.writeText(sb.toString())
    }

    private fun writeAllAndroidCordisPatches(bridgeDir: File, slotName: String) {
        val resolvedSlot = if (slotName == "slot-b") "slot-b" else "slot-a"
        writeAndroidCordisPatch(File(bridgeDir, "cordis.patch.yml"), includeWebUiBundles = false, slotName = resolvedSlot)
        writeAndroidCordisPatch(File(bridgeDir, "cordis.patch.slim.yml"), includeWebUiBundles = false, slotName = resolvedSlot)
        writeAndroidCordisPatch(File(bridgeDir, "cordis.patch.full.yml"), includeWebUiBundles = true, slotName = resolvedSlot)
    }

    private fun isCordisPatchValidForSlot(
        patchFile: File,
        wantHeader: String,
        activeSlot: String
    ): Boolean {
        val resolvedSlot = if (activeSlot == "slot-b") "slot-b" else "slot-a"
        return runCatching {
            patchFile.isFile && patchFile.bufferedReader().use { reader ->
                AndroidBridgePatch.matches(reader, wantHeader, resolvedSlot)
            }
        }.getOrDefault(false)
    }

    private fun ensureAndroidCordisPatchForCurrentMode(activeSlot: String) {
        val resolvedSlot = if (activeSlot == "slot-b") "slot-b" else "slot-a"
        val targetSlotDir = if (resolvedSlot == "slot-b") slotB else slotA
        val patchFile = File(targetSlotDir, "dsh-gbridge/${cordisPatchFileName(localWebUiEnabled)}")
        val wantHeader = currentCordisPatchHeader(localWebUiEnabled)
        if (!isCordisPatchValidForSlot(patchFile, wantHeader, resolvedSlot)) {
            writeAndroidCordisPatch(
                patchFile,
                includeWebUiBundles = localWebUiEnabled,
                slotName = resolvedSlot
            )
        }
        if (!localWebUiEnabled) {
            // Slim Native mode disables `preset-cordis` and `preset-ptc`; sanitize any stale
            // `selectedDefault: cordis|ptc` in `/root/.dsh/settings.yml` so bare `session/create` never throws.
            runCatching {
                val settingsFile = File(ubuntuRoot, "root/.dsh/settings.yml")
                if (settingsFile.isFile) {
                    val raw = settingsFile.readText()
                    val sanitized = raw.replace(
                        Regex("""(?m)^(\s*selectedDefault:\s*)(['"]?(?:cordis|ptc)['"]?)\s*$"""),
                        "$1standard"
                    )
                    if (sanitized != raw) {
                        settingsFile.writeText(sanitized)
                    }
                }
            }
        }
    }

    private fun ensureContainerEtcFiles(force: Boolean = false): Unit = synchronized(etcLock) {
        if (etcPrepared && !force) return@synchronized
        runCatching {
            val etcDir = File(ubuntuRoot, "etc")
            val etcStamp = File(etcDir, ".grassbag-etc-v2")
            // Cold-start fast path: skip 15+ redundant config writes/chmod/group scans when container
            // /etc was already configured; only refresh live Android DNS servers!
            if (!force && etcStamp.isFile) {
                refreshContainerDns()
                etcPrepared = true
                return@synchronized
            }
            etcDir.mkdirs()
            val containerTmp = File(ubuntuRoot, "tmp").apply { mkdirs() }
            val containerVarTmp = File(ubuntuRoot, "var/tmp").apply { mkdirs() }
            File(ubuntuRoot, "var/cache/apt/archives/partial").mkdirs()
            File(ubuntuRoot, "var/lib/apt/lists/partial").mkdirs()
            prootTmpDir.mkdirs()
            tawcTmpDir.mkdirs()
            // Ensure sticky 01777 permissions on /tmp & /var/tmp so apt/dpkg/npm/mktemp/python never fail.
            runCatching { Os.chmod(containerTmp.absolutePath, 0x3FF) }
            runCatching { Os.chmod(containerVarTmp.absolutePath, 0x3FF) }
            runCatching { Os.chmod(prootTmpDir.absolutePath, 0x3FF) }
            runCatching { Os.chmod(tawcTmpDir.absolutePath, 0x3FF) }

            // Write live Android system DNS servers first (VPN/IPv6-5G/corporate Wi-Fi compatible)
            // ahead of reliable public fallbacks so apt/curl/git/python/DSH DNS always resolves.
            refreshContainerDns()

            val hosts = File(etcDir, "hosts")
            if (!hosts.exists() || hosts.length() == 0L) {
                hosts.writeText("127.0.0.1 localhost\n::1 localhost ip6-localhost ip6-loopback\n")
            }

            // Configure APT & dpkg for single-UID unprivileged Android containers:
            // - Avoids `_apt` setgroups/seccomp failures and `/dev/pts` PTY hangs (`DPkg::Use-Pty "0"`)
            // - Non-interactive config conflict handling (`--force-confdef --force-confold`)
            // - Automatic broken-dep recovery + mobile network retries
            val aptConfDir = File(etcDir, "apt/apt.conf.d").apply { mkdirs() }
            val aptConf = File(aptConfDir, "99grassbag")
            val wantAptConf = buildString {
                append("APT::Sandbox::User \"root\";\n")
                append("APT::Sandbox::Seccomp \"false\";\n")
                append("DPkg::Use-Pty \"0\";\n")
                append("DPkg::Options { \"--force-confdef\"; \"--force-confold\"; };\n")
                append("APT::Get::Fix-Broken \"true\";\n")
                append("Acquire::Languages \"none\";\n")
                append("Acquire::GzipIndexes \"true\";\n")
                append("Acquire::CompressionTypes::Order:: \"gz\";\n")
                append("Acquire::http::Pipeline-Depth \"5\";\n")
                append("Acquire::Retries \"3\";\n")
                append("Acquire::http::Timeout \"30\";\n")
                append("Acquire::https::Timeout \"30\";\n")
            }
            if (!aptConf.exists() || runCatching { aptConf.readText() }.getOrNull() != wantAptConf) {
                aptConf.writeText(wantAptConf)
            }

            // Allow pip/pip3 installs directly inside the isolated container (Ubuntu 24.04 PEP 668).
            val pipConf = File(etcDir, "pip.conf")
            val wantPipConf = "[global]\nbreak-system-packages = true\n"
            if (!pipConf.exists() || runCatching { pipConf.readText() }.getOrNull() != wantPipConf) {
                pipConf.writeText(wantPipConf)
            }

            // Speed up dpkg unpack 3-5x on Android flash (`force-unsafe-io`) and omit bulky docs/manpages.
            val dpkgConfDir = File(etcDir, "dpkg/dpkg.cfg.d").apply { mkdirs() }
            val dpkgConf = File(dpkgConfDir, "99grassbag")
            val wantDpkgConf = buildString {
                append("force-unsafe-io\n")
                append("path-exclude=/usr/share/man/*\n")
                append("path-exclude=/usr/share/info/*\n")
                append("path-exclude=/usr/share/doc/*\n")
                append("path-include=/usr/share/doc/*/copyright\n")
            }
            if (!dpkgConf.exists() || runCatching { dpkgConf.readText() }.getOrNull() != wantDpkgConf) {
                dpkgConf.writeText(wantDpkgConf)
            }

            // Standard Debian/Ubuntu container policy-rc.d: prevents package postinst scripts
            // from trying to start systemd/SysV background daemons inside the container.
            val policyRc = File(ubuntuRoot, "usr/sbin/policy-rc.d")
            val wantPolicyRc = "#!/bin/sh\nexit 101\n"
            if (!policyRc.exists() || runCatching { policyRc.readText() }.getOrNull() != wantPolicyRc) {
                policyRc.parentFile?.mkdirs()
                policyRc.writeText(wantPolicyRc)
                runCatching { Os.chmod(policyRc.absolutePath, 0x1ED) } // 0755
            }

            // Ensure system CA certificate bundle exists for curl/git/python/pip/HTTPS apt even on existing containers.
            val bundledCa = File(shimsRoot, "ca-certificates.crt")
            if (bundledCa.isFile && bundledCa.length() > 4096L) {
                val caDst = File(etcDir, "ssl/certs/ca-certificates.crt")
                if (!caDst.exists() || caDst.length() < 4096L) {
                    caDst.parentFile?.mkdirs()
                    val caTmp = File(caDst.parentFile, ".ca-certificates.crt.tmp.${System.nanoTime()}")
                    bundledCa.copyTo(caTmp, overwrite = true)
                    if (!caTmp.renameTo(caDst)) {
                        runCatching { Os.remove(caDst.absolutePath) }
                        if (!caTmp.renameTo(caDst)) {
                            bundledCa.copyTo(caDst, overwrite = true)
                            runCatching { caTmp.delete() }
                        }
                    }
                }
            }

            // Seed default /root/.bashrc and /root/.profile so interactive bash terminals have colors, prompt & PATH.
            val bashrc = File(homeDir, ".bashrc")
            if (!bashrc.exists()) {
                bashrc.writeText(
                    """
                    export PATH="/usr/local/bin:/opt/shims/droid-bin:/root/.local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
                    export PS1='\u@grassbag:\w\$ '
                    alias ls='ls --color=auto'
                    alias ll='ls -la --color=auto'
                    [ -f /etc/profile.d/grassbag.sh ] && . /etc/profile.d/grassbag.sh
                    """.trimIndent() + "\n"
                )
            }
            val profile = File(homeDir, ".profile")
            if (!profile.exists()) {
                profile.writeText(
                    """
                    [ -f /etc/profile.d/grassbag.sh ] && . /etc/profile.d/grassbag.sh
                    [ -n "${'$'}BASH_VERSION" ] && [ -f "${'$'}HOME/.bashrc" ] && . "${'$'}HOME/.bashrc"
                    """.trimIndent() + "\n"
                )
            }

            // Register Android supplemental GIDs into /etc/group so bash/script PTY starts cleanly
            // without "groups: cannot find name for group ID xxxx" warnings.
            val groupFile = File(etcDir, "group")
            if (groupFile.exists()) {
                val existingText = groupFile.readText()
                val existingGids = GROUP_GID_REGEX.findAll(existingText).map { it.groupValues[1] }.toHashSet()
                val statusLine = runCatching {
                    File("/proc/self/status").readLines().firstOrNull { it.startsWith("Groups:") }
                }.getOrNull()
                val currentGids = mutableSetOf<String>()
                runCatching { currentGids.add(Os.getgid().toString()) }
                statusLine?.substringAfter("Groups:")?.trim()?.split(WHITESPACE_REGEX)?.forEach { token ->
                    if (token.matches(DIGITS_REGEX)) currentGids.add(token)
                }
                val toAppend = currentGids.filter { it != "0" && !existingGids.contains(it) }
                if (toAppend.isNotEmpty()) {
                    val sb = StringBuilder()
                    if (existingText.isNotEmpty() && !existingText.endsWith("\n")) sb.append("\n")
                    for (gid in toAppend) {
                        sb.append("aid_$gid:x:$gid:root\n")
                    }
                    groupFile.appendText(sb.toString())
                }
            }
            runCatching { File(etcDir, ".grassbag-etc-v2").writeText("ok") }
            etcPrepared = true
        }
        Unit
    }

    private fun updateRelativeSymlink(linkFile: File, relativeTarget: String) {
        if (runCatching { Os.readlink(linkFile.absolutePath) }.getOrNull() == relativeTarget) {
            return
        }
        val parent = linkFile.parentFile ?: error("Missing parent directory for symlink ${linkFile.path}")
        val tmpLink = File(parent, ".${linkFile.name}.tmp.${System.nanoTime()}")
        runCatching { Os.remove(tmpLink.absolutePath) }
        Os.symlink(relativeTarget, tmpLink.absolutePath)
        try {
            Os.rename(tmpLink.absolutePath, linkFile.absolutePath)
        } catch (_: Throwable) {
            runCatching { Os.remove(tmpLink.absolutePath) }
            runCatching { Os.remove(linkFile.absolutePath) }
            if (linkFile.exists()) linkFile.delete()
            Os.symlink(relativeTarget, linkFile.absolutePath)
        }
    }

    private fun computeRelativePath(fromDir: File, toFile: File): String? {
        val fromParts = fromDir.canonicalPath.split('/').filter { it.isNotEmpty() }
        val toParts = toFile.canonicalPath.split('/').filter { it.isNotEmpty() }
        var common = 0
        while (common < fromParts.size && common < toParts.size && fromParts[common] == toParts[common]) {
            common++
        }
        val up = fromParts.size - common
        val tail = toParts.subList(common, toParts.size)
        if (tail.isEmpty()) return null
        val sb = StringBuilder()
        repeat(up) { sb.append("../") }
        sb.append(tail.joinToString("/"))
        return sb.toString()
    }

    /**
     * Repairs legacy guest-absolute symlinks (`/root/.dsh/attachments/v1/...`) left inside
     * `homeDir/.dsh/attachments/v1` by earlier unpatched `tawcroot` hardlink emulation.
     * Because `/root` is a `-b` bind mount where tawcroot bypasses its guest symlink resolver,
     * guest-absolute symlinks resolve against host `/` (`ENOENT`) and fail duplicate file
     * uploads with `ATTACHMENT_WRITE_FAILED`. Converting them to relative symlinks makes them
     * valid natively inside both host and container views.
     */
    private fun repairBrokenAttachmentSymlinks(): Int {
        val attRoot = File(homeDir, ".dsh/attachments/v1")
        if (!attRoot.isDirectory) return 0
        val attRootCanonical = runCatching { attRoot.canonicalPath }.getOrNull() ?: return 0
        var repaired = 0
        val stack = ArrayDeque<Pair<File, Int>>()
        for (sub in listOf("file-objects", "files")) {
            val dir = File(attRoot, sub)
            if (dir.isDirectory) stack.add(dir to 0)
        }
        while (stack.isNotEmpty()) {
            val (dir, depth) = stack.removeLast()
            val children = dir.listFiles() ?: continue
            for (entry in children) {
                val st = runCatching { Os.lstat(entry.absolutePath) }.getOrNull() ?: continue
                if (OsConstants.S_ISDIR(st.st_mode)) {
                    if (depth < 4) stack.add(entry to depth + 1)
                    continue
                }
                if (!OsConstants.S_ISLNK(st.st_mode)) continue
                val rawTarget = runCatching { Os.readlink(entry.absolutePath) }.getOrNull() ?: continue
                if (!rawTarget.startsWith("/root/.dsh/attachments/v1/")) continue
                val mappedHost = File(homeDir, rawTarget.removePrefix("/root/"))
                val mappedCanon = runCatching { mappedHost.canonicalPath }.getOrNull()
                val validTarget = mappedCanon != null &&
                    (mappedCanon == attRootCanonical || mappedCanon.startsWith("$attRootCanonical/")) &&
                    runCatching { OsConstants.S_ISREG(Os.lstat(mappedHost.absolutePath).st_mode) }.getOrDefault(false)
                if (validTarget) {
                    val parentDir = entry.parentFile ?: continue
                    val rel = computeRelativePath(parentDir, mappedHost) ?: continue
                    runCatching {
                        updateRelativeSymlink(entry, rel)
                        repaired++
                    }
                } else {
                    runCatching {
                        Os.remove(entry.absolutePath)
                        repaired++
                    }
                }
            }
        }
        if (repaired > 0) {
            appendLog("[runtime] repaired $repaired legacy attachment symlink(s)")
        }
        return repaired
    }

    private fun readMeta(): JSONObject = synchronized(metaLock) {
        val cached = cachedMetaText
        if (cached != null) {
            runCatching { return@synchronized JSONObject(cached) }
        }
        if (metaFile.exists()) {
            runCatching {
                val text = metaFile.readText()
                cachedMetaText = text
                return@synchronized JSONObject(text)
            }
        }
        JSONObject()
            .put("initialized", false)
            .put("activeSlot", "slot-a")
            .put("lkgSlot", "slot-a")
            .put("dshVersion", "0.2.2-rc.5")
            .put("dshPrevVersion", "")
            .put("bridgeVersion", "0.1.0")
            .put("containerVersion", "Ubuntu 24.04.5 · Node 24.22.3")
            .put("executorMode", detectExecutor())
    }

    private fun writeMeta(obj: JSONObject) = synchronized(metaLock) {
        val text = obj.toString(2)
        metaFile.parentFile?.mkdirs()
        val tmp = File(metaFile.parentFile, "${metaFile.name}.tmp")
        FileOutputStream(tmp).use { fos ->
            fos.write(text.toByteArray(Charsets.UTF_8))
            fos.flush()
            runCatching { fos.fd.sync() }
        }
        if (!tmp.renameTo(metaFile)) {
            metaFile.writeText(text)
            runCatching { tmp.delete() }
        }
        cachedMetaText = text
    }

    private fun updateMeta(mutator: (JSONObject) -> Unit): JSONObject = synchronized(metaLock) {
        val obj = readMeta()
        mutator(obj)
        writeMeta(obj)
        obj
    }

    fun detectExecutor(): String {
        val libs = File(ctx.applicationInfo.nativeLibraryDir)
        return when {
            File(libs, "libtawcroot.so").exists() -> "tawcroot"
            File(libs, "libproot.so").exists() -> "proot"
            File("/system/bin/su").exists() || File("/system/xbin/su").exists() -> "chroot"
            else -> "android-sh"
        }
    }

    private fun invalidateExtractionCaches() {
        verifiedContainerExtracted = false
        verifiedExtractedSlots.clear()
    }

    private fun adaptiveProbeBackoffMs(attempt: Int): Long = when {
        attempt <= 0 -> 25L
        attempt == 1 -> 50L
        attempt == 2 -> 75L
        attempt == 3 -> 100L
        attempt == 4 -> 150L
        attempt == 5 -> 200L
        attempt == 6 -> 275L
        else -> 350L
    }

    private fun isLocalDshPortOccupied(timeoutMs: Int = 35): Boolean = runCatching {
        java.net.Socket().use { sock ->
            sock.connect(java.net.InetSocketAddress("127.0.0.1", LOCAL_DSH_PORT), timeoutMs)
            true
        }
    }.getOrDefault(false)

    private fun logBootTiming(stage: String, stageMs: Long, totalMs: Long, extra: String = "") {
        val suffix = if (extra.isNotEmpty()) " $extra" else ""
        appendLog("[boot-timing] stage=$stage ms=$stageMs total_ms=$totalMs$suffix")
    }

    fun isContainerExtracted(): Boolean {
        if (verifiedContainerExtracted && !File(ubuntuRoot, ".extracting").exists() && File(ubuntuRoot, "usr/local/bin/node").exists()) {
            return true
        }
        val hasNode = File(ubuntuRoot, "usr/local/bin/node").exists()
        val hasBash = File(ubuntuRoot, "bin/bash").exists() || File(ubuntuRoot, "usr/bin/bash").exists()
        val hasLibc = File(ubuntuRoot, "usr/lib/aarch64-linux-gnu/libc.so.6").exists() ||
            File(ubuntuRoot, "lib/aarch64-linux-gnu/libc.so.6").exists()
        val hasLoader = File(ubuntuRoot, "usr/lib/aarch64-linux-gnu/ld-linux-aarch64.so.1").exists() ||
            File(ubuntuRoot, "lib/aarch64-linux-gnu/ld-linux-aarch64.so.1").exists() ||
            File(ubuntuRoot, "lib/ld-linux-aarch64.so.1").exists()
        val marker = File(ubuntuRoot, ".extract-complete")
        val legacyPartial = File(ubuntuRoot, ".extracting").exists()
        if (legacyPartial) {
            verifiedContainerExtracted = false
            return false
        }
        val ok = hasNode && hasBash && hasLibc && hasLoader && (marker.exists() || readMeta().optBoolean("initialized", false))
        if (ok) {
            verifiedContainerExtracted = true
        }
        return ok
    }

    fun isSlotExtracted(slotName: String = readMeta().optString("activeSlot", "slot-a")): Boolean {
        val dir = if (slotName == "slot-b") slotB else slotA
        val canonicalSlot = if (slotName == "slot-b") "slot-b" else "slot-a"
        if (verifiedExtractedSlots.contains(canonicalSlot) &&
            !File(dir, ".extracting").exists() &&
            File(dir, "node_modules/@deepseek-ai/dsh/lib/bin.js").exists()
        ) {
            return true
        }
        if (File(dir, ".extracting").exists()) {
            verifiedExtractedSlots.remove(canonicalSlot)
            return false
        }
        val hasDsh = File(dir, "node_modules/@deepseek-ai/dsh/lib/bin.js").exists()
        val hasBoot = File(dir, "node_modules/@deepseek-ai/dsh-app-boot/lib/index.js").exists()
        val hasBridge = File(dir, "dsh-gbridge/lib/index.js").exists()
        val marker = File(dir, ".extract-complete")
        val ok = hasDsh && hasBoot && hasBridge && (marker.exists() || readMeta().optBoolean("initialized", false))
        if (ok) {
            verifiedExtractedSlots.add(canonicalSlot)
        }
        return ok
    }

    private fun readProcStat(pid: Int): Pair<String, Int>? = runCatching {
        val text = File("/proc/$pid/stat").readText()
        val closeParen = text.lastIndexOf(')')
        if (closeParen < 0 || closeParen + 2 >= text.length) return@runCatching null
        val parts = text.substring(closeParen + 2).trim().split(Regex("\\s+"))
        if (parts.size < 3) return@runCatching null
        val state = parts[0]
        val pgrp = parts[2].toIntOrNull() ?: -1
        state to pgrp
    }.getOrNull()

    private fun isValidEnginePid(pid: Int): Boolean {
        if (pid <= 1 || pid == android.os.Process.myPid()) return false
        val stat = readProcStat(pid) ?: return false
        if (stat.first == "Z" || stat.first == "X") return false
        val cmdline = runCatching {
            File("/proc/$pid/cmdline").readBytes().toString(Charsets.UTF_8).replace('\u0000', ' ')
        }.getOrNull() ?: return false
        if (cmdline.isBlank()) return false
        return cmdline.contains("tawcroot", ignoreCase = true) ||
            cmdline.contains("proot", ignoreCase = true) ||
            cmdline.contains("node", ignoreCase = true) ||
            cmdline.contains("dsh", ignoreCase = true)
    }

    fun isEngineAlive(): Boolean {
        val p = dshProcess
        if (p == null) {
            if (!adoptedRunning) return false
            // Verify adopted process is still actually alive (not exited, zombie, or recycled PID).
            val recordedPid = runCatching {
                if (pidFile.exists()) pidFile.readText().trim().toIntOrNull() else null
            }.getOrNull()
            if (recordedPid != null && recordedPid > 1) {
                if (!isValidEnginePid(recordedPid)) {
                    var shouldEmitStopped = false
                    synchronized(engineLock) {
                        if (dshProcess == null && adoptedRunning) {
                            adoptedRunning = false
                            if (engineState == "running") {
                                engineState = "stopped"
                                runCatching { if (bridgeSocket.exists()) bridgeSocket.delete() }
                                runCatching { if (pidFile.exists()) pidFile.delete() }
                                shouldEmitStopped = true
                            }
                        }
                    }
                    if (shouldEmitStopped) {
                        if (!ownsForegroundService()) {
                            GrassBagEngineService.stop(ctx)
                        }
                        emit("engine_state", mapOf("state" to "stopped"))
                    }
                    return false
                }
                return true
            }
            return probeLocalCapabilities() != null
        }
        return runCatching { p.isAlive }.getOrDefault(true)
    }

    private fun startAdoptedPidMonitor(recordedPid: Int) {
        if (recordedPid <= 1 || !adoptedMonitorRunning.compareAndSet(false, true)) return
        worker.execute {
            try {
                while (adoptedRunning && dshProcess == null) {
                    runCatching { Thread.sleep(2500L) }
                    if (!adoptedRunning || dshProcess != null) break
                    if (!isValidEnginePid(recordedPid)) {
                        var triggerRecover = false
                        val recoverEpoch = stopEpoch.get()
                        synchronized(engineLock) {
                            if (adoptedRunning && dshProcess == null) {
                                adoptedRunning = false
                                runCatching { if (bridgeSocket.exists()) bridgeSocket.delete() }
                                runCatching { if (pidFile.exists()) pidFile.delete() }
                                if (engineState == "running") {
                                    triggerRecover = !bootstrapRunning.get() &&
                                        !upgradeInProgress.get() &&
                                        tryReserveAutoRestartSlot()
                                    if (triggerRecover) {
                                        autoRecoverPending.set(true)
                                        engineState = "starting"
                                        lastEngineError = null
                                    } else {
                                        engineState = "stopped"
                                    }
                                }
                            }
                        }
                        if (triggerRecover) {
                            appendLog("[runtime] adopted DSH pid=$recordedPid exited unexpectedly; auto-recovering...")
                            emit("engine_state", mapOf("state" to "starting", "recovering" to true))
                            val backoffMs = nextAutoRestartBackoffMs()
                            worker.execute {
                                try {
                                    runCatching { Thread.sleep(backoffMs) }
                                    if (stopEpoch.get() == recoverEpoch && !bootstrapRunning.get() && !upgradeInProgress.get()) {
                                        startEngineSync()
                                    } else {
                                        synchronized(engineLock) {
                                            if (engineState == "starting" && activeStartupLatch == null && !isEngineAlive()) {
                                                engineState = "stopped"
                                                emit("engine_state", mapOf("state" to "stopped"))
                                            }
                                        }
                                    }
                                } finally {
                                    autoRecoverPending.set(false)
                                }
                            }
                        } else {
                            if (!ownsForegroundService()) GrassBagEngineService.stop(ctx)
                            emit("engine_state", mapOf("state" to "stopped"))
                        }
                        break
                    }
                }
            } finally {
                adoptedMonitorRunning.set(false)
            }
        }
    }

    /**
     * Active native health check for the local DSH container (used on Activity resume & Flutter
     * reconnect escalation). Detects hung/deadlocked Node processes or vanished `bridge.sock` that
     * `Process.isAlive` alone misses, and triggers bounded auto-recovery while respecting reloads!
     */
    fun ensureLocalEngineHealthy(
        trigger: String = "manual",
        throttled: Boolean = false,
        allowRestart: Boolean = true
    ): Map<String, Any?> {
        val now = SystemClock.elapsedRealtime()
        if (throttled && now - lastHealthProbeAtMs < 4_000L) {
            return mapOf("ok" to true, "skipped" to "throttled", "status" to getStatus())
        }
        if (bootstrapRunning.get() || upgradeInProgress.get() || engineState == "starting" || autoRecoverPending.get()) {
            return mapOf("ok" to true, "skipped" to "busy", "status" to getStatus())
        }
        if (!healthCheckInFlight.compareAndSet(false, true)) {
            return mapOf("ok" to true, "skipped" to "in_flight", "status" to getStatus())
        }
        lastHealthProbeAtMs = now
        try {
            // Re-ensure local Android UDS daemons so `/v1/keepalive` never silently dies.
            runCatching { phoneDaemon.start() }
            runCatching { droidDaemon.start() }

            val alive = isEngineAlive()
            if (!alive) {
                if (engineState == "running") {
                    synchronized(engineLock) {
                        if (!isEngineAlive() && engineState == "running") {
                            engineState = "stopped"
                            adoptedRunning = false
                        }
                    }
                    emit("engine_state", mapOf("state" to "stopped"))
                }
                return mapOf("ok" to false, "healthy" to false, "reason" to "engine_not_running", "status" to getStatus())
            }
            if (engineState != "running") {
                return mapOf("ok" to true, "healthy" to true, "skipped" to "state_$engineState", "status" to getStatus())
            }

            // 1) Fast UDS `/healthz` probe (1.2s budget)
            val uds1 = probeUdsHealthzWithStatus(timeoutMs = 1200)
            if (uds1.first != null) {
                return mapOf("ok" to true, "healthy" to true, "transport" to "uds", "status" to getStatus())
            }
            if (uds1.second == 503) {
                // Cordis plugin hot-reload in progress — NEVER kill a reloading engine!
                return mapOf("ok" to true, "healthy" to true, "reloading" to true, "status" to getStatus())
            }
            // 2) Adaptive millisecond backoff retry + early TCP fallback to distinguish transient GC/load from deadlocked Node
            var uds2: Pair<JSONObject?, Int> = uds1
            var tcpProbe: Pair<JSONObject?, Int> = null to -1
            for (retryIdx in 0 until 4) {
                runCatching { Thread.sleep(adaptiveProbeBackoffMs(retryIdx)) }
                uds2 = probeUdsHealthzWithStatus(timeoutMs = 1200)
                if (uds2.first != null || uds2.second == 503) {
                    return mapOf("ok" to true, "healthy" to true, "transport" to "uds", "reloading" to (uds2.second == 503), "status" to getStatus())
                }
                if (retryIdx == 1 || retryIdx == 3) {
                    tcpProbe = probeLocalHealthzWithStatus(timeoutMs = 1200)
                    if (tcpProbe.first != null || tcpProbe.second == 503) {
                        return mapOf(
                            "ok" to true,
                            "healthy" to true,
                            "transport" to "tcp",
                            "udsReady" to false,
                            "reloading" to (tcpProbe.second == 503),
                            "status" to getStatus()
                        )
                    }
                }
            }

            // Both UDS & TCP failed twice while PID is alive -> hung Node event loop or broken bridge!
            appendLog("[runtime] health probe ($trigger) detected unresponsive local DSH (uds=${uds2.second}, tcp=${tcpProbe.second})")
            if (!allowRestart) {
                return mapOf("ok" to false, "healthy" to false, "reason" to "unresponsive", "status" to getStatus())
            }
            if (!tryReserveAutoRestartSlot()) {
                appendLog("[runtime] health recovery skipped: auto-restart budget exhausted")
                return mapOf("ok" to false, "healthy" to false, "reason" to "restart_budget_exhausted", "status" to getStatus())
            }
            appendLog("[runtime] auto-healing unresponsive local DSH container ($trigger)...")
            stopEngineSync(keepForegroundService = true, emitStoppedEvent = false, cancelStartup = true, nextState = "starting")
            val started = startEngineSync()
            return mapOf(
                "ok" to (started["ok"] == true),
                "healthy" to (started["ok"] == true),
                "restarted" to true,
                "status" to getStatus()
            )
        } finally {
            healthCheckInFlight.set(false)
        }
    }

    private fun containerEntryExists(relPath: String): Boolean {
        val f = File(ubuntuRoot, relPath)
        if (f.exists()) return true
        // Ubuntu alternatives symlinks (e.g. /usr/bin/convert -> /etc/alternatives/convert) target absolute
        // container paths that appear broken from host File.exists(); Os.lstat detects the symlink itself.
        return runCatching { Os.lstat(f.absolutePath) != null }.getOrDefault(false)
    }

    fun isContainerAdbReady(): Boolean {
        if (!isContainerExtracted()) return false
        val realBin = File(ubuntuRoot, "usr/lib/android-sdk/platform-tools/adb")
        if (realBin.isFile && realBin.length() > 65536L) return true
        return containerEntryExists("usr/bin/adb")
    }

    private fun verifyBundledAssetSha256(assetPath: String, expectedSha256: String) {
        if (expectedSha256.isBlank()) return
        val digest = MessageDigest.getInstance("SHA-256")
        val buf = ByteArray(131072)
        bundled.openStream(assetPath)?.use { ins ->
            while (true) {
                val n = ins.read(buf)
                if (n <= 0) break
                digest.update(buf, 0, n)
            }
        } ?: error("无法读取 $assetPath")
        val actual = digest.digest().joinToString("") { "%02x".format(it) }
        if (!actual.equals(expectedSha256, ignoreCase = true)) {
            throw java.io.IOException(
                "Overlay SHA-256 mismatch before extraction ($assetPath): expected=$expectedSha256 got=$actual"
            )
        }
    }

    /**
     * Safely overlays a bundled `.gbag` archive onto `ubuntuRoot` with zero partial/tampered
     * residue: pre-verifies SHA-256 directly on the APK asset stream, then extracts into an
     * isolated same-volume sibling staging directory inside `containersRoot` with full stream
     * verification before atomically merging into `ubuntuRoot`.
     */
    private fun extractBundledOverlayIntoUbuntuRoot(
        assetPath: String,
        expectedSha256: String,
        totalCompressedBytes: Long
    ) {
        verifyBundledAssetSha256(assetPath, expectedSha256)
        bundled.openStream(assetPath)?.use { ins ->
            TarGzExtractor.extractStreamWithOptions(
                compressedStream = ins,
                destDir = ubuntuRoot,
                expectedSha256 = expectedSha256,
                totalCompressedBytes = totalCompressedBytes,
                freshDir = false,
                stageOverlay = true
            )
        } ?: error("无法读取 $assetPath")
    }

    /**
     * Atomically overlays pre-installed Ubuntu 24.04 ARM64 `adb` (`runtime/adb-arm64.gbag`) into
     * `ubuntuRoot` on fresh deployments and APK updates without re-downloading `base-arm64.gbag`.
     */
    fun ensureContainerAdbOverlaySync(): Boolean {
        if (!isContainerExtracted()) return false
        val manifest = bundled.loadManifest() ?: return isContainerAdbReady()
        val art = manifest.optJSONObject("artifacts")?.optJSONObject("adbToolkit") ?: return isContainerAdbReady()
        val assetPath = art.optString("asset", "")
        if (assetPath.isBlank() || !bundled.hasAsset(assetPath)) return isContainerAdbReady()
        val wantSha = art.optString("sha256", "")
        synchronized(bootstrapLock) {
            if (!isContainerExtracted()) return false
            val st = readMeta()
            val prevSha = st.optString("adbToolkitSha256", "")
            val needAdb = !isContainerAdbReady() || (wantSha.isNotEmpty() && wantSha != prevSha)
            if (!needAdb) return true
            return runCatching {
                File(homeDir, ".android").apply {
                    mkdirs()
                    runCatching { Os.chmod(absolutePath, 0x1C0) } // 0700
                }
                extractBundledOverlayIntoUbuntuRoot(
                    assetPath = assetPath,
                    expectedSha256 = wantSha,
                    totalCompressedBytes = art.optLong("bytes", 0L)
                )
                val adbElf = File(ubuntuRoot, "usr/lib/android-sdk/platform-tools/adb")
                if (adbElf.isFile) {
                    runCatching { Os.chmod(adbElf.absolutePath, 0x1ED) } // 0755
                }
                if (wantSha.isNotEmpty()) {
                    updateMeta { it.put("adbToolkitSha256", wantSha) }
                }
                cachedInstalledToolkits = null
                appendLog("[runtime] pre-installed container ADB overlay synced (sha=${wantSha.take(12)})")
                true
            }.onFailure { err ->
                Log.w(TAG, "ensureContainerAdbOverlaySync failed: ${err.message}", err)
            }.getOrDefault(isContainerAdbReady())
        }
    }

    fun isContainerAgentCliReady(): Boolean {
        if (!isContainerExtracted()) return false
        val marker = File(ubuntuRoot, "usr/share/grassbag/agent-cli-release")
        if (!marker.isFile) return false
        return containerEntryExists("usr/bin/zstd") &&
            containerEntryExists("usr/bin/rg") &&
            containerEntryExists("usr/bin/jq") &&
            containerEntryExists("usr/bin/curl") &&
            containerEntryExists("usr/bin/git") &&
            (containerEntryExists("usr/bin/fd") || containerEntryExists("usr/bin/fdfind"))
    }

    /**
     * Atomically overlays pre-installed Ubuntu 24.04 ARM64 Agent CLI tools (`runtime/agent-cli-arm64.gbag`:
     * zstd, xz, bzip2, lz4, zip/unzip, rg, fd, git, jq, sqlite3, curl, wget, ssh, nc, netstat, ip/ss,
     * lsof, file, tree, patch, less, xxd, bc, rsync, nano, pstree, ping, etc.) into `ubuntuRoot` on
     * fresh deployments and APK updates without re-downloading `base-arm64.gbag` or running apt.
     */
    fun ensureContainerAgentCliOverlaySync(): Boolean {
        if (!isContainerExtracted()) return false
        val manifest = bundled.loadManifest() ?: return isContainerAgentCliReady()
        val art = manifest.optJSONObject("artifacts")?.optJSONObject("agentCliToolkit")
            ?: return isContainerAgentCliReady()
        val assetPath = art.optString("asset", "")
        if (assetPath.isBlank() || !bundled.hasAsset(assetPath)) return isContainerAgentCliReady()
        val wantSha = art.optString("sha256", "")
        synchronized(bootstrapLock) {
            if (!isContainerExtracted()) return false
            val st = readMeta()
            val prevSha = st.optString("agentCliToolkitSha256", "")
            val needOverlay = !isContainerAgentCliReady() || (wantSha.isNotEmpty() && wantSha != prevSha)
            if (!needOverlay) return true
            return runCatching {
                extractBundledOverlayIntoUbuntuRoot(
                    assetPath = assetPath,
                    expectedSha256 = wantSha,
                    totalCompressedBytes = art.optLong("bytes", 0L)
                )
                if (wantSha.isNotEmpty()) {
                    updateMeta { it.put("agentCliToolkitSha256", wantSha) }
                }
                cachedInstalledToolkits = null
                appendLog("[runtime] pre-installed container Agent CLI overlay synced (sha=${wantSha.take(12)})")
                true
            }.onFailure { err ->
                Log.w(TAG, "ensureContainerAgentCliOverlaySync failed: ${err.message}", err)
            }.getOrDefault(isContainerAgentCliReady())
        }
    }

    data class ContainerExecResult(
        val ok: Boolean,
        val exitCode: Int,
        val stdout: String,
        val stderr: String,
        val error: String? = null
    )

    /**
     * Executes the pre-installed container `/usr/bin/adb` binary (`HOME=/root`, persistent
     * `/root/.android/adbkey`) while allowing forked `adb server` (`127.0.0.1:5037`) to survive
     * across calls and share connections with interactive terminals & DSH agents.
     */
    fun execContainerAdbCommandSync(
        adbArgs: List<String>,
        timeoutMs: Long = 22_000L,
        beforeDispatch: (() -> Boolean)? = null
    ): ContainerExecResult {
        if (!isContainerExtracted()) {
            return ContainerExecResult(
                ok = false,
                exitCode = 127,
                stdout = "",
                stderr = "",
                error = "本机 Ubuntu 容器尚未部署，请先初始化本机环境（或直接使用 Shizuku 模式授权）"
            )
        }
        if (!ensureContainerAdbOverlaySync() || !isContainerAdbReady()) {
            return ContainerExecResult(
                ok = false,
                exitCode = 127,
                stdout = "",
                stderr = "",
                error = "容器内未找到预装的 ADB 组件，请尝试在设置中重建本机容器"
            )
        }
        File(homeDir, ".android").apply {
            mkdirs()
            runCatching { Os.chmod(absolutePath, 0x1C0) }
        }

        fun runOnce(forceProot: Boolean?): Pair<ContainerExecResult, String> {
            val fullCmd = listOf("/usr/bin/adb") + adbArgs
            val (pb, execTag) = buildProotProcess(
                commandArgs = fullCmd,
                workDirInsideContainer = "/root",
                forceProot = forceProot,
                allowBackgroundDaemon = true,
                mergeStderr = false
            )
            if (beforeDispatch?.invoke() == false) {
                return ContainerExecResult(
                    ok = false,
                    exitCode = MainHudPauseGeneration.FENCED_TRANSPORT_EXIT,
                    stdout = "",
                    stderr = "",
                    error = MainHudPauseGeneration.FENCED_TRANSPORT_ERROR
                ) to execTag
            }
            val proc = try {
                spawnProcess(pb, beforeDispatch)
            } catch (_: MainHudPauseGeneration.TransportRevoked) {
                return ContainerExecResult(
                    ok = false,
                    exitCode = MainHudPauseGeneration.FENCED_TRANSPORT_EXIT,
                    stdout = "",
                    stderr = "",
                    error = MainHudPauseGeneration.FENCED_TRANSPORT_ERROR
                ) to execTag
            } catch (t: Throwable) {
                return ContainerExecResult(
                    ok = false,
                    exitCode = -1,
                    stdout = "",
                    stderr = "",
                    error = t.message ?: "无法启动容器 ADB 进程"
                ) to execTag
            }
            runCatching { proc.outputStream.close() }
            val outBuf = ByteArrayOutputStream()
            val errBuf = ByteArrayOutputStream()
            val outThread = Thread({
                runCatching {
                    val buf = ByteArray(8192)
                    while (true) {
                        val n = proc.inputStream.read(buf)
                        if (n <= 0) break
                        if (outBuf.size() < 262_144) {
                            outBuf.write(buf, 0, minOf(n, 262_144 - outBuf.size()))
                        }
                    }
                }
            }, "gb-adb-stdout").apply { isDaemon = true; start() }
            val errThread = Thread({
                runCatching {
                    val buf = ByteArray(8192)
                    while (true) {
                        val n = proc.errorStream.read(buf)
                        if (n <= 0) break
                        if (errBuf.size() < 262_144) {
                            errBuf.write(buf, 0, minOf(n, 262_144 - errBuf.size()))
                        }
                    }
                }
            }, "gb-adb-stderr").apply { isDaemon = true; start() }

            val finished = runCatching { proc.waitFor(timeoutMs, TimeUnit.MILLISECONDS) }.getOrDefault(false)
            if (!finished) {
                killSubprocessGroup(proc)
                runCatching { proc.inputStream.close() }
                runCatching { proc.errorStream.close() }
                runCatching { outThread.join(400) }
                runCatching { errThread.join(400) }
                return ContainerExecResult(
                    ok = false,
                    exitCode = -1,
                    stdout = outBuf.toString(Charsets.UTF_8.name()),
                    stderr = errBuf.toString(Charsets.UTF_8.name()),
                    error = "ADB 命令执行超时（超过 ${timeoutMs / 1000} 秒）"
                ) to execTag
            }
            // Wait briefly for stdout/stderr drain, then close streams in case a forked `adb server`
            // grandchild kept a pipe descriptor open.
            runCatching { outThread.join(350) }
            runCatching { errThread.join(350) }
            if (outThread.isAlive) runCatching { proc.inputStream.close(); outThread.join(200) }
            if (errThread.isAlive) runCatching { proc.errorStream.close(); errThread.join(200) }
            val code = runCatching { proc.exitValue() }.getOrDefault(1)
            val stdout = outBuf.toString(Charsets.UTF_8.name())
            val stderr = errBuf.toString(Charsets.UTF_8.name())
            val combined = "$stdout\n$stderr".trim()
            return ContainerExecResult(
                ok = code == 0,
                exitCode = code,
                stdout = stdout,
                stderr = stderr,
                error = if (code == 0) null else combined.ifBlank { "adb exited with code $code" }
            ) to execTag
        }

        val (first, usedExec) = runOnce(forceProot = null)
        if (!first.ok && first.exitCode != -1 && first.exitCode != MainHudPauseGeneration.FENCED_TRANSPORT_EXIT &&
            usedExec == "tawcroot" && hasProotBin
        ) {
            val diag = "${first.stdout}\n${first.stderr}\n${first.error.orEmpty()}"
            if (diag.contains("Function not implemented", ignoreCase = true) ||
                diag.contains("Operation not permitted", ignoreCase = true) ||
                diag.contains("Segmentation fault", ignoreCase = true) ||
                diag.contains("Bad address", ignoreCase = true)
            ) {
                return runOnce(forceProot = true).first
            }
        }
        return first
    }

    fun detectInstalledToolkits(forceRefresh: Boolean = false): List<String> {
        if (!forceRefresh) {
            cachedInstalledToolkits?.let { return it }
        }
        val found = mutableListOf<String>()
        val containerReady = isContainerExtracted()
        if (containerReady) found.add("core-node")
        // Read usr/bin directory listing once (detects both regular files and container-relative
        // alternatives symlinks like /usr/bin/convert without throwing Os.lstat ErrnoExceptions!).
        val binEntriesRead = File(ubuntuRoot, "usr/bin").list()
        val binEntries = binEntriesRead?.toHashSet() ?: emptySet()
        if (binEntries.contains("adb") || isContainerAdbReady()) {
            found.add("android-adb")
        }
        if (isContainerAgentCliReady() ||
            (binEntries.contains("zstd") &&
                binEntries.contains("rg") &&
                (binEntries.contains("fd") || binEntries.contains("fdfind")) &&
                binEntries.contains("jq") &&
                binEntries.contains("sqlite3") &&
                binEntries.contains("curl"))
        ) {
            found.add("agent-cli")
        }
        if (binEntries.contains("python3") && binEntries.contains("pip3")) {
            found.add("python-uv")
        }
        if (binEntries.contains("git") &&
            binEntries.contains("rg") &&
            binEntries.contains("jq") &&
            binEntries.contains("sqlite3") &&
            binEntries.contains("curl")
        ) {
            found.add("dev-git-cli")
        }
        if (binEntries.contains("ffmpeg") &&
            binEntries.contains("pandoc") &&
            (binEntries.contains("convert") ||
                binEntries.contains("convert-im6.q16") ||
                binEntries.contains("magick"))
        ) {
            found.add("media-office")
        }
        val immutable = found.toList()
        if (containerReady && binEntriesRead != null) {
            cachedInstalledToolkits = immutable
            lastToolkitScanFailureElapsedMs = 0
        } else if (forceRefresh) {
            cachedInstalledToolkits = null
        }
        return immutable
    }

    fun effectiveExecutorMode(meta: JSONObject = readMeta()): String {
        val hasTawc = hasTawcrootBin
        val hasProot = hasProotBin
        val pinned = meta.optBoolean("executorModePinned", false)
        val stored = meta.optString("executorMode", "")
        val tawcUnsupportedFp = meta.optString("tawcUnsupportedFingerprint", "")
        val tawcSupportedOnDevice = hasTawc && tawcUnsupportedFp != Build.FINGERPRINT
        if (pinned && stored.isNotEmpty()) {
            if (stored == "tawcroot" && hasTawc) return "tawcroot"
            if (stored == "proot" && hasProot) return "proot"
        }
        return when {
            tawcSupportedOnDevice -> "tawcroot"
            hasProot -> "proot"
            else -> detectExecutor()
        }
    }

    private fun refreshHomeSizeAsyncIfStale() {
        val now = System.currentTimeMillis()
        // Keep home size estimation lightweight: 10-minute cooldown, maxDepth(3), capped at 2000 files
        // so large workspaces / node_modules never stall background disk I/O during getStatus() polling.
        if (now - lastHomeSizeAtMs < 600_000L && lastHomeSizeAtMs > 0L) return
        if (!homeSizeRefreshing.compareAndSet(false, true)) return
        worker.execute {
            try {
                var bytes = 0L
                var count = 0
                for (f in homeDir.walkTopDown().maxDepth(3)) {
                    if (f.isFile) {
                        bytes += f.length()
                        count++
                        if (count >= 2000) break
                    }
                }
                cachedHomeSizeKb = bytes / 1024L
                lastHomeSizeAtMs = System.currentTimeMillis()
            } catch (_: Throwable) {
            } finally {
                homeSizeRefreshing.set(false)
            }
        }
    }

    private fun hasPendingFastOverlayUpdate(activeSlot: String): Boolean {
        val manifest = bundled.loadManifest() ?: return false
        val arts = manifest.optJSONObject("artifacts") ?: return false
        val st = readMeta()
        arts.optJSONObject("shims")?.let { art ->
            val wantSha = art.optString("sha256", "")
            val prevSha = st.optString("shimsSha256", "")
            if (!File(shimsRoot, "android-shim.mjs").exists() ||
                !File(shimsRoot, "pty-bridge.mjs").exists() ||
                (wantSha.isNotEmpty() && wantSha != prevSha)
            ) {
                return true
            }
        }
        arts.optJSONObject("gbridge")?.let { art ->
            val wantSha = art.optString("sha256", "")
            val prevSha = st.optString("gbridgeSha256_$activeSlot", st.optString("gbridgeSha256", ""))
            val targetSlotDir = if (activeSlot == "slot-b") slotB else slotA
            val bridgeDir = File(targetSlotDir, "dsh-gbridge")
            val patchFile = File(bridgeDir, cordisPatchFileName(localWebUiEnabled))
            val patchCurrent = isCordisPatchValidForSlot(
                patchFile,
                currentCordisPatchHeader(localWebUiEnabled),
                activeSlot
            )
            if (!File(bridgeDir, "lib/index.js").exists() ||
                !patchCurrent ||
                (wantSha.isNotEmpty() && wantSha != prevSha)
            ) {
                return true
            }
        }
        return false
    }

    /**
     * Synchronous prewarm body executed directly on the `GrassBag-Prewarm` thread from
     * `GrassBagApplication.onCreate()` (eliminating an extra thread hop before spawning DSH).
     */
    fun prewarmIfReadySync() {
        if (!prewarmTriggered.compareAndSet(false, true)) return
        runCatching {
            val st = readMeta()
            val activeSlot = st.optString("activeSlot", "slot-a")
            if (!st.optBoolean("initialized", false) || !isContainerExtracted() || !isSlotExtracted(activeSlot)) {
                return
            }
            // Let startEngineSync() check `hasPendingFastOverlayUpdate(activeSlot)` BEFORE syncing
            // overlays so an APK upgrade reliably restarts an adopted stale DSH instance!
            if (engineState == "stopped" && !isEngineAlive()) {
                startEngineSync()
            }
        }.onFailure {
            Log.w(TAG, "prewarmIfReadySync skipped: ${it.message}")
        }
    }

    /**
     * Eagerly sync tiny shims/gbridge overlays (if APK updated) and start the local DSH engine
     * on a background thread so boot overlaps Flutter initialization.
     */
    fun prewarmIfReady() {
        if (prewarmTriggered.get()) return
        worker.execute { prewarmIfReadySync() }
    }

    /**
     * Fast-path atomic overlay updater (~20-50ms): refreshes tiny `shims.gbag` (~3KB) and `gbridge.gbag` (~60KB)
     * on APK upgrades WITHOUT re-extracting the 121MB `engine-init.gbag` or clobbering concurrent metadata writes!
     */
    private fun syncFastOverlaysIfNeeded(activeSlot: String): Boolean {
        val manifest = bundled.loadManifest() ?: return false
        val arts = manifest.optJSONObject("artifacts") ?: return false
        var shimsUpdated = false
        var bridgeUpdated = false
        synchronized(bootstrapLock) {
            val st = readMeta()
            arts.optJSONObject("shims")?.let { art ->
                val wantSha = art.optString("sha256", "")
                val prevSha = st.optString("shimsSha256", "")
                val needShims = !File(shimsRoot, "android-shim.mjs").exists() ||
                    !File(shimsRoot, "pty-bridge.mjs").exists() ||
                    (wantSha.isNotEmpty() && wantSha != prevSha)
                if (needShims) {
                    val stageDir = File(ctx.filesDir, "shims.stage-${System.currentTimeMillis()}")
                    TarGzExtractor.deleteTreeNoFollow(stageDir)
                    bundled.openStream(art.optString("asset"))?.use { ins ->
                        TarGzExtractor.extractStream(ins, stageDir, wantSha, art.optLong("bytes", 0L), freshDir = true)
                    } ?: error("无法读取 ${art.optString("asset")}")
                    val backupDir = File(ctx.filesDir, "shims.old-${System.currentTimeMillis()}")
                    TarGzExtractor.deleteTreeNoFollow(backupDir)
                    val movedOld = if (shimsRoot.exists()) shimsRoot.renameTo(backupDir) else false
                    if (!stageDir.renameTo(shimsRoot)) {
                        TarGzExtractor.deleteTreeNoFollow(shimsRoot)
                        try {
                            stageDir.copyRecursively(shimsRoot, overwrite = true)
                            TarGzExtractor.deleteTreeNoFollow(stageDir)
                        } catch (t: Throwable) {
                            if (movedOld && !shimsRoot.exists()) backupDir.renameTo(shimsRoot)
                            throw t
                        }
                    }
                    if (movedOld) TarGzExtractor.deleteTreeNoFollow(backupDir)
                    if (wantSha.isNotEmpty()) {
                        updateMeta { it.put("shimsSha256", wantSha) }
                    }
                    etcPrepared = false
                    shimsUpdated = true
                }
            }
            arts.optJSONObject("gbridge")?.let { art ->
                val wantSha = art.optString("sha256", "")
                val prevSha = st.optString("gbridgeSha256_$activeSlot", st.optString("gbridgeSha256", ""))
                val targetSlotDir = if (activeSlot == "slot-b") slotB else slotA
                val bridgeDir = File(targetSlotDir, "dsh-gbridge")
                val patchFile = File(bridgeDir, cordisPatchFileName(localWebUiEnabled))
                val needBridge = !File(bridgeDir, "lib/index.js").exists() ||
                    (wantSha.isNotEmpty() && wantSha != prevSha)
                if (needBridge) {
                    val stageDir = File(targetSlotDir, "dsh-gbridge.stage-${System.currentTimeMillis()}")
                    val backupDir = File(targetSlotDir, "dsh-gbridge.old-${System.currentTimeMillis()}")
                    TarGzExtractor.deleteTreeNoFollow(stageDir)
                    TarGzExtractor.deleteTreeNoFollow(backupDir)
                    bundled.openStream(art.optString("asset"))?.use { ins ->
                        TarGzExtractor.extractStream(ins, stageDir, wantSha, art.optLong("bytes", 0L), freshDir = true)
                    } ?: error("无法读取 ${art.optString("asset")}")
                    writeAndroidCordisPatch(File(stageDir, "cordis.patch.yml"), includeWebUiBundles = false, slotName = activeSlot)
                    writeAndroidCordisPatch(File(stageDir, "cordis.patch.slim.yml"), includeWebUiBundles = false, slotName = activeSlot)
                    writeAndroidCordisPatch(File(stageDir, "cordis.patch.full.yml"), includeWebUiBundles = true, slotName = activeSlot)
                    val movedOld = if (bridgeDir.exists()) bridgeDir.renameTo(backupDir) else false
                    if (!stageDir.renameTo(bridgeDir)) {
                        TarGzExtractor.deleteTreeNoFollow(bridgeDir)
                        try {
                            stageDir.copyRecursively(bridgeDir, overwrite = true)
                            TarGzExtractor.deleteTreeNoFollow(stageDir)
                        } catch (t: Throwable) {
                            if (movedOld && !bridgeDir.exists()) backupDir.renameTo(bridgeDir)
                            throw t
                        }
                    }
                    if (movedOld) TarGzExtractor.deleteTreeNoFollow(backupDir)
                    val bridgeVer = manifest.optString("bridgeVersion", "0.2.0")
                    if (wantSha.isNotEmpty()) {
                        updateMeta {
                            it.put("gbridgeSha256", wantSha)
                            it.put("gbridgeSha256_$activeSlot", wantSha)
                            if (bridgeVer.isNotEmpty()) it.put("bridgeVersion", bridgeVer)
                        }
                    }
                    bridgeUpdated = true
                } else if (!isCordisPatchValidForSlot(
                        patchFile,
                        currentCordisPatchHeader(localWebUiEnabled),
                        activeSlot
                    )
                ) {
                    writeAndroidCordisPatch(patchFile, includeWebUiBundles = localWebUiEnabled, slotName = activeSlot)
                }
            }
            if (shimsUpdated) {
                if (ubuntuRoot.exists()) ensureContainerEtcFiles(force = true)
            }
            if (isContainerExtracted()) {
                ensureContainerAdbOverlaySync()
                ensureContainerAgentCliOverlaySync()
            }
        }
        return shimsUpdated || bridgeUpdated
    }

    private data class RemoteDownloadEstimate(
        val totalBytes: Long,
        val remainingBytes: Long,
        val hasPartial: Boolean
    )

    private fun isMeteredNetwork(): Boolean {
        return runCatching {
            val cm = ctx.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
                ?: return@runCatching false
            // A hotspot can be metered and a cellular plan can be unmetered.
            // Respect Android's current policy, not the transport type.
            cm.isActiveNetworkMetered
        }.getOrDefault(false)
    }

    private fun estimatePendingRemoteDownload(
        manifest: JSONObject?,
        meta: JSONObject,
        activeSlot: String,
        containerOk: Boolean,
        slotOk: Boolean,
        verifyCompleteCache: Boolean = false,
    ): RemoteDownloadEstimate {
        if (manifest == null) return RemoteDownloadEstimate(0L, 0L, false)
        val arts = manifest.optJSONObject("artifacts") ?: return RemoteDownloadEstimate(0L, 0L, false)
        val manifestDshVer = manifest.optString("dshVersion", "0.2.2-rc.5")
        val baseArt = arts.optJSONObject("baseRootfs")
        val engineArt = arts.optJSONObject("engineInit")

        val needRootfs = baseArt != null && (
            !containerOk ||
                (baseArt.optString("sha256", "").isNotEmpty() &&
                    baseArt.optString("sha256", "") != meta.optString("baseRootfsSha256", ""))
            )
        val engineSha = engineArt?.optString("sha256", "") ?: ""
        val storedEngineSha = meta.optString("engineInitSha256", "")
        val needEngine = engineArt != null && BootstrapEngineSeed.needsEngine(
            slotOk, manifest.optString("engineInstallPolicy"), meta.optBoolean("userUpgradedAb", false),
            manifestDshVer, meta.optString("bundledDshVersion", ""), engineSha, storedEngineSha,
        )

        var total = 0L
        var remaining = 0L
        var hasPartial = false

        fun accountArtifact(art: JSONObject?) {
            if (art == null) return
            val assetPath = art.optString("asset", "")
            if (bundled.hasAsset(assetPath)) return // Offline bundled in APK: 0 remote bytes needed
            val expectedBytes = art.optLong("bytes", 0L).coerceAtLeast(0L)
            if (expectedBytes <= 0L) return
            val filename = runtimeArtifactCacheName(art, manifest)
            val cached = File(runtimeDownloadsDir, filename)
            val part = File(runtimeDownloadsDir, "$filename.part")
            // Only requested by an offline rebuild whose required files are
            // all full length. Do not hash on the normal status/refresh path.
            if (verifyCompleteCache && listOf(cached, part).any {
                    it.isFile && it.length() == expectedBytes &&
                        computeFileSha256(it).equals(art.optString("sha256"), ignoreCase = true)
                }) return
            total += expectedBytes
            if (cached.isFile && cached.length() == expectedBytes) {
                hasPartial = true
                return
            }
            val partLen = if (part.isFile) part.length().coerceIn(0L, expectedBytes) else 0L
            if (partLen > 0L) hasPartial = true
            remaining += (expectedBytes - partLen).coerceAtLeast(0L)
        }

        if (needRootfs) accountArtifact(baseArt)
        if (needEngine) accountArtifact(engineArt)
        return RemoteDownloadEstimate(total, remaining, hasPartial)
    }

    fun setRuntimeMirrorUrl(rawUrl: String): Map<String, Any?> {
        val clean = rawUrl.trim().trimEnd('/')
        if (clean.isNotEmpty()) {
            val lower = clean.lowercase()
            if (!lower.startsWith("https://") && !lower.startsWith("http://")) {
                return mapOf("ok" to false, "error" to "镜像地址必须以 http:// 或 https:// 开头", "status" to getStatus())
            }
            val parsed = runCatching { URL(clean) }.getOrNull()
            if (parsed == null || parsed.host.isNullOrBlank()) {
                return mapOf("ok" to false, "error" to "镜像地址格式无效，请检查后重试", "status" to getStatus())
            }
        }
        updateMeta { it.put("customRuntimeMirrorUrl", clean) }
        return mapOf("ok" to true, "customRuntimeMirrorUrl" to clean, "status" to getStatus())
    }

    fun cancelBootstrap(): Map<String, Any?> = synchronized(runtimeMutationAdmission) {
        activeCoreUpgrade.get()?.let { upgrade ->
            return@synchronized mapOf("ok" to true, "cancelling" to upgrade.cancel(), "kind" to "dsh-upgrade")
        }
        val active = bootstrapRunning.get()
        if (active) {
            bootstrapCancelRequested.set(true)
            runCatching { activeDownloadConn.getAndSet(null)?.disconnect() }
        }
        mapOf("ok" to true, "cancelling" to active)
    }

    private fun resolveArtifactDownloadUrls(
        art: JSONObject,
        manifest: JSONObject,
        customMirror: String
    ): List<String> {
        val assetPath = art.optString("asset", "")
        val filename = art.optString("filename", "").ifBlank { File(assetPath).name }
        val repo = manifest.optString("githubRepo", "moduqishi/grassbag").ifBlank { "moduqishi/grassbag" }
        val tag = manifest.optString("runtimeTag", "runtime-arm64-r2").ifBlank { "runtime-arm64-r2" }
        val directUrl = "https://github.com/$repo/releases/download/$tag/$filename"
        val out = LinkedHashSet<String>()

        val cleanCustom = customMirror.trim().trimEnd('/')
        if (cleanCustom.isNotEmpty()) {
            val lower = cleanCustom.lowercase()
            val looksLikeGhProxy = lower.contains("gh-proxy") ||
                lower.contains("ghproxy") ||
                lower.contains("ghfast") ||
                lower.contains("ghp.")
            if (looksLikeGhProxy) {
                out.add("$cleanCustom/$directUrl")
                out.add("$cleanCustom/$filename")
            } else {
                out.add("$cleanCustom/$filename")
                out.add("$cleanCustom/$directUrl")
            }
        }

        val manifestUrls = art.optJSONArray("urls")
        if (manifestUrls != null) {
            for (i in 0 until manifestUrls.length()) {
                val u = manifestUrls.optString(i, "").trim()
                if (u.startsWith("http://") || u.startsWith("https://")) {
                    out.add(u)
                }
            }
        }
        out.add(directUrl)
        return out.toList()
    }

    private fun runtimeArtifactFilename(art: JSONObject): String =
        art.optString("filename", "").ifBlank { File(art.optString("asset", "")).name }

    private fun runtimeArtifactCacheName(art: JSONObject, manifest: JSONObject): String {
        val name = runtimeArtifactFilename(art)
        val hash = art.optString("sha256").lowercase()
        return if (name == "engine-init.gbag" &&
            manifest.optString("engineInstallPolicy") == BootstrapEngineSeed.FRESH_ONLY &&
            BootstrapEngineSeed.validArtifact(art.optLong("bytes"), hash)) {
            "$name-${hash.take(16)}"
        } else name
    }

    private fun runtimeReplacementFile(art: JSONObject, manifest: JSONObject): File =
        File(runtimeDownloadsDir, "${runtimeArtifactCacheName(art, manifest)}.part.restart")

    private fun discardAbandonedRuntimeReplacements(manifest: JSONObject, vararg artifacts: JSONObject?) {
        for (art in artifacts.filterNotNull()) {
            runCatching { runtimeReplacementFile(art, manifest).delete() }
        }
    }

    private fun computeFileSha256(file: File): String {
        val md = MessageDigest.getInstance("SHA-256")
        val buf = ByteArray(131072)
        FileInputStream(file).use { fis ->
            while (true) {
                val n = fis.read(buf)
                if (n < 0) break
                if (n > 0) md.update(buf, 0, n)
            }
        }
        return md.digest().joinToString("") { "%02x".format(it) }
    }

    private fun openHttpFollowingRedirects(rawUrl: String, rangeStart: Long): HttpURLConnection {
        return openHttpFollowingRedirectsCore(
            rawUrl = rawUrl,
            rangeStart = rangeStart,
            isCancelled = { bootstrapCancelRequested.get() },
            onConnectionChanged = { conn ->
                if (conn != null) {
                    activeDownloadConn.set(conn)
                }
            },
            onConnectionClosed = { conn ->
                activeDownloadConn.compareAndSet(conn, null)
            },
        )
    }

    private fun shortSourceLabel(rawUrl: String): String {
        val host = runCatching { URL(rawUrl).host }.getOrNull()?.lowercase() ?: return "在线源"
        return when {
            host.contains("gh-proxy") -> "国内镜像 1"
            host.contains("ghfast") -> "国内镜像 2"
            host.contains("github.com") -> "GitHub 直连"
            else -> host
        }
    }

    /**
     * Downloads a remote runtime `.gbag` artifact into `runtimeDownloadsDir` with:
     *  - Persistent `.part` for Range resume; a full response stages separately from an older partial
     *  - Automatic mirror failover (custom mirror -> China mirrors -> GitHub direct)
     *  - Immediate rejection of HTML error/proxy pages
     *  - Exact byte-size + SHA-256 verification before atomic rename
     *  - Instant cancellation preserving `.part` for future resume
     */
    private fun downloadArtifactResumable(
        art: JSONObject,
        manifest: JSONObject,
        customMirror: String,
        displayName: String,
        pctStart: Int,
        pctSpan: Int,
        offlineOnly: Boolean,
    ): File {
        runtimeDownloadsDir.mkdirs()
        val filename = runtimeArtifactFilename(art)
        val wantSha = art.optString("sha256", "").trim().lowercase()
        val expectedBytes = art.optLong("bytes", 0L).coerceAtLeast(0L)
        check(BootstrapEngineSeed.validArtifact(expectedBytes, wantSha)) {
            "运行时包缺少有效的大小或 SHA-256，已拒绝下载"
        }
        val cacheName = runtimeArtifactCacheName(art, manifest)
        val finalFile = File(runtimeDownloadsDir, cacheName)
        val partFile = File(runtimeDownloadsDir, "$cacheName.part")
        val restartFile = runtimeReplacementFile(art, manifest)

        if (finalFile.isFile) {
            val sizeOk = expectedBytes <= 0L || finalFile.length() == expectedBytes
            if (sizeOk && (wantSha.isEmpty() || computeFileSha256(finalFile).equals(wantSha, ignoreCase = true))) {
                // Recover if a previous process died after promoting a verified replacement.
                runCatching { partFile.delete() }
                sendProgress(
                    "downloading",
                    pctStart + pctSpan,
                    "$displayName 已存在本地缓存，校验通过",
                    mapOf("canCancel" to true)
                )
                return finalFile
            }
            runCatching { finalFile.delete() }
        }

        val candidates = resolveArtifactDownloadUrls(art, manifest, customMirror)
        if (candidates.isEmpty()) error("清单中未配置 $filename 的下载地址")
        val errors = mutableListOf<String>()

        for ((idx, urlStr) in candidates.withIndex()) {
            if (bootstrapCancelRequested.get()) throw BootstrapCancelledException()
            val label = shortSourceLabel(urlStr)
            var retriedFromZero = false
            while (true) {
                var conn: HttpURLConnection? = null
                var writeFile = partFile
                try {
                    if (partFile.isFile && expectedBytes > 0L && partFile.length() > expectedBytes) {
                        runCatching { partFile.delete() }
                    }
                    if (partFile.isFile && expectedBytes > 0L && partFile.length() == expectedBytes) {
                        if (wantSha.isEmpty() || computeFileSha256(partFile).equals(wantSha, ignoreCase = true)) {
                            if (finalFile.exists()) finalFile.delete()
                            if (!partFile.renameTo(finalFile)) {
                                partFile.copyTo(finalFile, overwrite = true)
                                partFile.delete()
                            }
                            return finalFile
                        }
                        runCatching { partFile.delete() }
                    }

                    check(!offlineOnly) { "已校验的本地安装包发生变化，请重新确认" }
                    var resumeFrom = if (partFile.isFile) partFile.length().coerceAtLeast(0L) else 0L
                appendLog("[runtime] downloading $filename from $label ($urlStr, resume=$resumeFrom)")
                val initialPct = if (expectedBytes > 0L && resumeFrom > 0L) {
                    (pctStart + ((resumeFrom.toDouble() / expectedBytes.toDouble()) * pctSpan).toInt())
                        .coerceIn(pctStart, pctStart + pctSpan)
                } else {
                    pctStart
                }
                sendProgress(
                    "downloading",
                    initialPct,
                    if (resumeFrom > 0L) "正在从 $label 续传 $displayName…" else "正在连接 $label 下载 $displayName…",
                    mapOf("canCancel" to true, "currentMirror" to label),
                    force = true
                )

                conn = openHttpFollowingRedirects(urlStr, resumeFrom)
                var code = conn.responseCode
                if (code == 416 && resumeFrom > 0L) {
                    runCatching { conn.disconnect() }
                    activeDownloadConn.compareAndSet(conn, null)
                    // This mirror refused the offset. Another can still use the existing bytes.
                    resumeFrom = 0L
                    conn = openHttpFollowingRedirects(urlStr, 0L)
                    code = conn.responseCode
                }
                if (code != 200 && code != 206) {
                    throw java.io.IOException("HTTP $code")
                }
                val contentType = (conn.contentType ?: "").lowercase()
                if (contentType.contains("text/html")) {
                    throw java.io.IOException("下载源返回了 HTML 错误页")
                }

                val cr = conn.getHeaderField("Content-Range") ?: ""
                val appendMode = if (code == 206 && resumeFrom > 0L) {
                    if (!cr.startsWith("bytes $resumeFrom-")) {
                        throw java.io.IOException("镜像返回无效的 206 Content-Range（期望 bytes $resumeFrom-，实际：$cr）")
                    }
                    val declaredTotal = cr.substringAfter('/', "").trim().toLongOrNull()
                    if (expectedBytes > 0L && declaredTotal != null && declaredTotal != expectedBytes) {
                        throw java.io.IOException("镜像 Content-Range 总大小不匹配 ($declaredTotal != $expectedBytes)")
                    }
                    true
                } else if (code == 206) {
                    throw java.io.IOException("非续传请求意外收到 HTTP 206 ($cr)")
                } else {
                    false
                }
                if (!appendMode && resumeFrom > 0L) {
                    resumeFrom = 0L
                }

                val contentLen = conn.contentLengthLong
                if (expectedBytes > 0L && contentLen > 0L && (resumeFrom + contentLen) != expectedBytes) {
                    throw java.io.IOException("下载源返回大小异常（${resumeFrom + contentLen} / $expectedBytes 字节）")
                }
                val totalBytes = when {
                    expectedBytes > 0L -> expectedBytes
                    contentLen > 0L -> resumeFrom + contentLen
                    else -> 0L
                }
                val hardMaxBytes = if (expectedBytes > 0L) expectedBytes else 512L * 1024L * 1024L
                if (!appendMode && partFile.isFile && partFile.length() > 0L) {
                    // A full response may disconnect, be cancelled, or fail verification.
                    // Never truncate the original .part while trying a different representation.
                    if (totalBytes > 0L && availableBytesForDir(runtimeDownloadsDir) < totalBytes) {
                        throw java.io.IOException("存储空间不足，无法暂存完整下载（原断点已保留）")
                    }
                    writeFile = restartFile
                    sendProgress(
                        "downloading",
                        pctStart,
                        "当前线路不支持续传，正在尝试完整下载 $displayName（原断点已保留）",
                        mapOf(
                            "canCancel" to true,
                            "downloadedBytes" to 0L,
                            "totalBytes" to totalBytes,
                            "currentMirror" to label
                        ),
                        force = true
                    )
                }

                val expectGzipHeader = resumeFrom == 0L &&
                    (filename.endsWith(".gbag", ignoreCase = true) ||
                        filename.endsWith(".gz", ignoreCase = true) ||
                        filename.endsWith(".tgz", ignoreCase = true))
                val magicBuf = ByteArray(2)
                var magicCount = 0
                var downloaded = resumeFrom
                var speedBytesPerSec = 0.0
                var windowBytes = 0L
                var windowStartMs = SystemClock.elapsedRealtime()
                val buf = ByteArray(65536)
                // Compute SHA-256 inline while streaming fresh downloads (resumeFrom == 0) to skip
                // a full 197MB post-download flash re-read!
                val inlineDigest = if (!appendMode && wantSha.isNotEmpty()) {
                    MessageDigest.getInstance("SHA-256")
                } else {
                    null
                }

                conn.inputStream.use { ins ->
                    FileOutputStream(writeFile, appendMode).use { fos ->
                        while (true) {
                            if (bootstrapCancelRequested.get()) {
                                fos.flush()
                                throw BootstrapCancelledException()
                            }
                            val n = ins.read(buf)
                            if (n < 0) break
                            if (n > 0) {
                                if (downloaded + n > hardMaxBytes) {
                                    fos.close()
                                    runCatching { writeFile.delete() }
                                    throw java.io.IOException("下载数据超出预期大小上限（>${hardMaxBytes / (1024 * 1024)} MB）")
                                }
                                if (expectGzipHeader && magicCount < 2) {
                                    var i = 0
                                    while (i < n && magicCount < 2) {
                                        magicBuf[magicCount++] = buf[i++]
                                    }
                                    if (magicCount == 2) {
                                        val b0 = magicBuf[0].toInt() and 0xFF
                                        val b1 = magicBuf[1].toInt() and 0xFF
                                        if (b0 != 0x1F || b1 != 0x8B) {
                                            fos.close()
                                            runCatching { writeFile.delete() }
                                            throw java.io.IOException("下载源返回了损坏或非 gzip 数据（可能为镜像拦截页）")
                                        }
                                    }
                                }
                                fos.write(buf, 0, n)
                                inlineDigest?.update(buf, 0, n)
                                downloaded += n
                                windowBytes += n
                                val nowMs = SystemClock.elapsedRealtime()
                                val dtMs = nowMs - windowStartMs
                                if (dtMs >= 350L) {
                                    val inst = (windowBytes * 1000.0) / dtMs.coerceAtLeast(1L)
                                    speedBytesPerSec = if (speedBytesPerSec <= 0.0) inst else (speedBytesPerSec * 0.65 + inst * 0.35)
                                    windowBytes = 0L
                                    windowStartMs = nowMs
                                    val frac = if (totalBytes > 0L) {
                                        (downloaded.toDouble() / totalBytes.toDouble()).coerceIn(0.0, 1.0)
                                    } else 0.0
                                    val pct = (pctStart + (frac * pctSpan).toInt()).coerceIn(pctStart, pctStart + pctSpan)
                                    val doneMb = String.format(Locale.US, "%.1f", downloaded / (1024.0 * 1024.0))
                                    val totMb = if (totalBytes > 0L) String.format(Locale.US, "%.1f", totalBytes / (1024.0 * 1024.0)) else "?"
                                    val speedStr = if (speedBytesPerSec >= 1024.0 * 1024.0) {
                                        String.format(Locale.US, "%.1f MB/s", speedBytesPerSec / (1024.0 * 1024.0))
                                    } else {
                                        String.format(Locale.US, "%.0f KB/s", speedBytesPerSec / 1024.0)
                                    }
                                    sendProgress(
                                        "downloading",
                                        pct,
                                        "正在下载 $displayName（$doneMb / $totMb MB · $speedStr · $label）",
                                        mapOf(
                                            "canCancel" to true,
                                            "downloadedBytes" to downloaded,
                                            "totalBytes" to totalBytes,
                                            "speedBytesPerSec" to speedBytesPerSec.toLong(),
                                            "currentMirror" to label
                                        )
                                    )
                                }
                            }
                        }
                        fos.flush()
                    }
                }

                if (bootstrapCancelRequested.get()) throw BootstrapCancelledException()
                val receivedBytes = writeFile.length()
                if (expectedBytes > 0L && receivedBytes != expectedBytes) {
                    if (!appendMode && receivedBytes < 65536L) {
                        runCatching { writeFile.delete() }
                    }
                    throw java.io.IOException("下载不完整（$receivedBytes / $expectedBytes 字节）")
                }
                if (wantSha.isNotEmpty()) {
                    val actualSha = if (inlineDigest != null) {
                        inlineDigest.digest().joinToString("") { "%02x".format(it) }
                    } else {
                        sendProgress(
                            "verifying",
                            pctStart + pctSpan,
                            "正在校验 $displayName SHA-256 完整性…",
                            mapOf("canCancel" to false),
                            force = true
                        )
                        computeFileSha256(writeFile)
                    }
                    if (!actualSha.equals(wantSha, ignoreCase = true)) {
                        runCatching { writeFile.delete() }
                        if (appendMode && !retriedFromZero) {
                            retriedFromZero = true
                            appendLog("[runtime] SHA-256 mismatch after resume from $label; retrying clean from byte 0")
                            sendProgress(
                                "downloading",
                                pctStart,
                                "$displayName 断点校验异常，正在从 $label 重新完整下载…",
                                mapOf("canCancel" to true, "currentMirror" to label),
                                force = true
                            )
                            continue
                        }
                        throw java.io.IOException("SHA-256 校验失败（已丢弃损坏分片）")
                    }
                }
                if (bootstrapCancelRequested.get()) throw BootstrapCancelledException()
                if (writeFile == restartFile) {
                    // Both paths are in the same private directory. If an atomic move fails,
                    // leave the previous .part available instead of copying an incomplete final file.
                    Files.move(restartFile.toPath(), finalFile.toPath(), StandardCopyOption.ATOMIC_MOVE)
                    runCatching { partFile.delete() }
                } else {
                    if (finalFile.exists()) finalFile.delete()
                    if (!partFile.renameTo(finalFile)) {
                        partFile.copyTo(finalFile, overwrite = true)
                        partFile.delete()
                    }
                }
                appendLog("[runtime] verified $filename (${finalFile.length()} bytes) via $label")
                return finalFile
            } catch (c: BootstrapCancelledException) {
                throw c
            } catch (t: Throwable) {
                if (offlineOnly) throw t
                if (bootstrapCancelRequested.get()) throw BootstrapCancelledException()
                val msg = "$label: ${t.message ?: t.javaClass.simpleName}"
                errors.add(msg)
                appendLog("[runtime] download mirror failed ($msg)")
                if (idx < candidates.lastIndex) {
                    sendProgress(
                        "downloading",
                        pctStart,
                        "$label 连接失败，自动切换下一个镜像源…",
                        mapOf("canCancel" to true)
                    )
                }
                break
            } finally {
                if (writeFile == restartFile) runCatching { restartFile.delete() }
                val c = conn
                if (c != null) {
                    activeDownloadConn.compareAndSet(c, null)
                    runCatching { c.disconnect() }
                }
            }
            }
        }
        error("下载 $displayName 失败（已自动尝试全部下载源：${errors.joinToString("；")}）。请检查网络或前往「本机设置 -> 下载源」配置可用镜像后重试")
    }

    private fun isColdBootWindow(): Boolean =
        engineState == "starting" || (SystemClock.elapsedRealtime() - createdAtElapsedMs) < 5_000L

    private fun refreshToolkitsAsyncIfMissing(delayMs: Long) {
        if (cachedInstalledToolkits != null) return
        val lastFailure = lastToolkitScanFailureElapsedMs
        if (lastFailure > 0 && SystemClock.elapsedRealtime() - lastFailure < 5_000L) return
        if (!toolkitsRefreshing.compareAndSet(false, true)) return
        try {
            coalesceScheduler.schedule({
                try {
                    worker.execute {
                        try {
                            if (cachedInstalledToolkits == null) {
                                detectInstalledToolkits(forceRefresh = true)
                                if (cachedInstalledToolkits != null) {
                                    emit("toolkit_inventory_ready", emptyMap())
                                } else {
                                    lastToolkitScanFailureElapsedMs = SystemClock.elapsedRealtime()
                                }
                            }
                        } catch (_: Throwable) {
                            lastToolkitScanFailureElapsedMs = SystemClock.elapsedRealtime()
                        } finally {
                            toolkitsRefreshing.set(false)
                        }
                    }
                } catch (_: java.util.concurrent.RejectedExecutionException) {
                    toolkitsRefreshing.set(false)
                }
            }, delayMs, TimeUnit.MILLISECONDS)
        } catch (_: java.util.concurrent.RejectedExecutionException) {
            toolkitsRefreshing.set(false)
        }
    }

    private fun availableBytesForDir(dir: File): Long {
        val sm = ctx.getSystemService(StorageManager::class.java)
        if (sm != null) {
            runCatching {
                return sm.getAllocatableBytes(sm.getUuidForPath(dir))
            }
        }
        return runCatching { StatFs(dir.absolutePath).availableBytes }.getOrDefault(Long.MAX_VALUE)
    }

    private fun isCompileCacheEmpty(cacheDir: File): Boolean {
        if (!cacheDir.isDirectory) return true
        return runCatching {
            java.nio.file.Files.newDirectoryStream(cacheDir.toPath()).use { ds ->
                !ds.iterator().hasNext()
            }
        }.getOrDefault(true)
    }

    private data class LocalBridgeVersionProbe(
        val path: String,
        val modifiedAt: Long,
        val length: Long,
        val version: String,
    )

    @Volatile private var localBridgeVersionProbe: LocalBridgeVersionProbe? = null
    private val bridgePackageVersionPattern = Regex("""[0-9]{1,9}\.[0-9]{1,9}\.[0-9]{1,9}([+-][0-9A-Za-z.+-]{1,64})?""")
    private val bridgeArchiveDigestPattern = Regex("[0-9a-f]{64}")

    // This is the active slot's local package, not the version expected by the
    // APK or the desktop pairing archive. Never walk the slot or hash content here.
    private fun readInstalledLocalBridgeVersion(slot: File): String = runCatching {
        val directory = File(slot, "dsh-gbridge").canonicalFile
        if (directory.parentFile != slot.canonicalFile) return@runCatching ""
        val file = File(directory, "package.json").canonicalFile
        if (file.parentFile != directory || !file.isFile) return@runCatching ""
        val length = file.length()
        if (length <= 0L || length > 8192L) return@runCatching ""
        val modifiedAt = file.lastModified()
        localBridgeVersionProbe?.let { existing ->
            if (existing.path == file.path && existing.modifiedAt == modifiedAt && existing.length == length) {
                return@runCatching existing.version
            }
        }
        val bytes = ByteArray(length.toInt())
        file.inputStream().use { stream ->
            var n = 0
            while (n < bytes.size) {
                val read = stream.read(bytes, n, bytes.size - n)
                if (read <= 0) return@runCatching ""
                n += read
            }
            if (stream.read() != -1) return@runCatching ""
        }
        if (file.lastModified() != modifiedAt || file.length() != length) return@runCatching ""
        val packageJson = JSONObject(bytes.toString(Charsets.UTF_8))
        val version = packageJson.optString("version", "")
        if (packageJson.optString("name", "") != "dsh-gbridge" ||
            !bridgePackageVersionPattern.matches(version)
        ) return@runCatching ""
        localBridgeVersionProbe = LocalBridgeVersionProbe(file.path, modifiedAt, length, version)
        version
    }.getOrDefault("")

    fun getStatus(): Map<String, Any?> {
        val m = readMeta()
        val inColdBoot = isColdBootWindow()
        if (!inColdBoot) {
            refreshHomeSizeAsyncIfStale()
        }
        val activeSlot = m.optString("activeSlot", "slot-a")
        val lkgSlot = m.optString("lkgSlot", "slot-a")
        val containerOk = isContainerExtracted()
        val slotOk = isSlotExtracted(activeSlot)
        val extracted = containerOk && slotOk
        val alive = isEngineAlive()
        val running = alive && engineState == "running"
        val configuredExec = effectiveExecutorMode(m)
        val effectiveExec = activeExecutorUsed ?: configuredExec
        val canRollback = lkgSlot != activeSlot && isSlotExtracted(lkgSlot)
        val manifest = bundled.loadManifest()
        val bundledBridgeSha = manifest?.optJSONObject("artifacts")
            ?.optJSONObject("gbridge")?.optString("sha256").orEmpty()
        val installedBridgeSha = m.optString("gbridgeSha256_$activeSlot", "")
            .lowercase().takeIf { bridgeArchiveDigestPattern.matches(it) }.orEmpty()
        val activeSlotDir = if (activeSlot == "slot-b") slotB else slotA
        val localBridgeState = when {
            !extracted || !File(activeSlotDir, "dsh-gbridge/lib/index.js").isFile -> "missing"
            installedBridgeSha.isEmpty() || bundledBridgeSha.isEmpty() -> "unknown"
            installedBridgeSha == bundledBridgeSha -> "bundled"
            else -> "different"
        }
        val localBridgeInstalledVersion = if (localBridgeState != "missing" && !inColdBoot) {
            readInstalledLocalBridgeVersion(activeSlotDir)
        } else ""
        val hasPayloads = bundled.hasBundledRuntimePayloads()
        val dlEstimate = estimatePendingRemoteDownload(manifest, m, activeSlot, containerOk, slotOk)
        val toolkitSnapshot = if (containerOk) cachedInstalledToolkits else null
        if (containerOk && toolkitSnapshot == null) {
            // Keep the directory listing asynchronous and off the cold-start path.
            refreshToolkitsAsyncIfMissing(if (inColdBoot) 5_000L else 0L)
        }
        val toolkits = toolkitSnapshot ?: if (containerOk) listOf("core-node") else emptyList()
        return mapOf(
            "initialized" to (m.optBoolean("initialized", false) && extracted),
            "containerExtracted" to containerOk,
            "slotExtracted" to slotOk,
            "engineState" to (if (alive) engineState else if (engineState == "running") "stopped" else engineState),
            "engineRunning" to running,
            "engineError" to lastEngineError,
            "activeSlot" to activeSlot,
            "lkgSlot" to lkgSlot,
            "canRollback" to canRollback,
            "dshVersion" to (if (slotOk) lastCapabilitiesDshVersion
                ?: m.optString("dshVersion", "").ifBlank { "检测中" } else "未安装"),
            "dshBootstrapVersion" to manifest?.optString("dshVersion", "").orEmpty(),
            "dshPrevVersion" to (if (canRollback) m.optString("dshPrevVersion", "") else ""),
            "localBridgeState" to localBridgeState,
            "localBridgeInstalledVersion" to localBridgeInstalledVersion,
            "localBridgeArchiveSha256" to if (localBridgeState == "missing") "" else installedBridgeSha,
            "bridgeVersion" to m.optString("bridgeVersion", manifest?.optString("bridgeVersion", "0.2.0") ?: "0.2.0"),
            "containerVersion" to m.optString("containerVersion", manifest?.optString("containerVersion", "Ubuntu 24.04.5 · Node 24.22.3") ?: "Ubuntu 24.04.5 · Node 24.22.3"),
            "executorMode" to effectiveExec,
            "configuredExecutorMode" to configuredExec,
            "sdcardMounted" to m.optBoolean("sdcardMounted", false),
            "useSystemProxy" to m.optBoolean("useSystemProxy", false),
            "installedToolkits" to toolkits,
            "toolkitInventoryComplete" to (containerOk && toolkitSnapshot != null),
            "hasTawcroot" to hasTawcrootBin,
            "hasProot" to hasProotBin,
            "hasBundledAssets" to bundled.hasBundledAssets(),
            "hasBundledRuntimePayloads" to hasPayloads,
            "runtimeDelivery" to (if (hasPayloads) "bundled" else "remote"),
            "runtimeReleaseTag" to (manifest?.optString("runtimeTag", "") ?: ""),
            "runtimeTotalBytes" to dlEstimate.totalBytes,
            "runtimeDownloadBytes" to dlEstimate.remainingBytes,
            "hasPartialDownload" to dlEstimate.hasPartial,
            // Zero remaining also describes unverified cache and unknown sizes.
            // Report the network independently; deciding to prompt belongs to the caller.
            "isMeteredNetwork" to isMeteredNetwork(),
            "customRuntimeMirrorUrl" to m.optString("customRuntimeMirrorUrl", ""),
            "bootstrapActive" to bootstrapRunning.get(),
            "homePath" to homeDir.absolutePath,
            "homeSizeKb" to cachedHomeSizeKb,
            "bridgeSocketPath" to bridgeSocket.absolutePath,
            "bridgeHttpUrl" to "http://127.0.0.1:$LOCAL_DSH_PORT",
            "dshWebUrl" to (dshWebUrl ?: "http://127.0.0.1:$LOCAL_DSH_PORT"),
            "bridgeToken" to bridgeToken,
            "phoneSocketPath" to phoneSocket.absolutePath,
            "droidSocketPath" to droidSocket.absolutePath,
            "udsReady" to (running && bridgeSocket.exists()),
            "bridgeReady" to running,
            "deviceAbi" to (Build.SUPPORTED_ABIS.firstOrNull() ?: "arm64-v8a"),
            "sdkInt" to Build.VERSION.SDK_INT
        )
    }

    fun getEngineLogs(): List<String> = synchronized(engineLogs) { engineLogs.toList() }

    private fun appendLog(line: String) {
        val redacted = TOKEN_QUERY_REGEX.replace(line, "$1[REDACTED]")
        Log.i(TAG, redacted)
        synchronized(engineLogs) {
            engineLogs.add(redacted)
            while (engineLogs.size > 240) engineLogs.removeAt(0)
        }
        var shouldSchedule = false
        synchronized(logBatchLock) {
            pendingLogBatch.add(redacted)
            if (!logBatchScheduled) {
                logBatchScheduled = true
                shouldSchedule = true
            }
        }
        if (shouldSchedule) {
            val delayMs = if (engineState == "running") 500L else 200L
            runCatching {
                coalesceScheduler.schedule({ flushEngineLogsBatch() }, delayMs, TimeUnit.MILLISECONDS)
            }
        }
    }

    private fun flushEngineLogsBatch() {
        val batch: List<String> = synchronized(logBatchLock) {
            logBatchScheduled = false
            if (pendingLogBatch.isEmpty()) return
            val copy = ArrayList<String>(pendingLogBatch)
            pendingLogBatch.clear()
            copy
        }
        emit("engine_log", mapOf("lines" to batch, "line" to batch.last()))
    }

    private fun enqueueLocalTermData(tabId: String, chunk: String, expectedSession: ShellSession? = null) {
        var shouldSchedule = false
        synchronized(termPendingLock) {
            if (expectedSession != null && shells[tabId] !== expectedSession) return
            val sb = termPendingBuffers.getOrPut(tabId) { StringBuilder(chunk.length.coerceAtLeast(256)) }
            sb.append(chunk)
            if (sb.length >= 64 * 1024) {
                val data = sb.toString()
                sb.setLength(0)
                termPendingBuffers.remove(tabId)
                // Emit inside termPendingLock (Handler.post is non-blocking) so large bursts
                // never overtake an earlier coalesced flush on mainHandler!
                emit("local_term_data", mapOf("tabId" to tabId, "data" to data))
            } else if (!termFlushScheduled) {
                termFlushScheduled = true
                shouldSchedule = true
            }
        }
        if (shouldSchedule) {
            runCatching {
                coalesceScheduler.schedule({ flushAllLocalTermData() }, 16, TimeUnit.MILLISECONDS)
            }
        }
    }

    private fun flushLocalTermDataFor(tabId: String, expectedSession: ShellSession? = null, exitCode: Int? = null) {
        synchronized(termPendingLock) {
            val stillOwner = expectedSession == null || shells[tabId] === expectedSession
            val data = if (stillOwner) {
                termPendingBuffers.remove(tabId)?.takeIf { it.isNotEmpty() }?.toString()
            } else {
                null
            }
            if (data != null) {
                emit("local_term_data", mapOf("tabId" to tabId, "data" to data))
            }
            if (exitCode != null && expectedSession != null && shells.remove(tabId, expectedSession)) {
                emit("local_term_exit", mapOf("tabId" to tabId, "exitCode" to exitCode))
            }
        }
    }

    private fun flushAllLocalTermData() {
        synchronized(termPendingLock) {
            termFlushScheduled = false
            if (termPendingBuffers.isEmpty()) return
            for ((tid, sb) in termPendingBuffers) {
                if (sb.isNotEmpty() && shells.containsKey(tid)) {
                    emit("local_term_data", mapOf("tabId" to tid, "data" to sb.toString()))
                }
            }
            termPendingBuffers.clear()
        }
    }

    private fun admitRuntimeBootstrap(): String? = synchronized(runtimeMutationAdmission) {
        when {
            upgradeInProgress.get() -> "当前有版本升级或回滚任务在进行中，请稍候完成"
            activeToolkitInstalls.get() > 0 -> "当前有工具包正在安装，请等待完成后再部署"
            !bootstrapRunning.compareAndSet(false, true) -> "本机环境正在下载或部署中，请稍候…"
            else -> {
                bootstrapCancelRequested.set(false)
                null
            }
        }
    }

    private fun admitCoreChange(upgrade: CoreUpgradeControl? = null): String? =
        synchronized(runtimeMutationAdmission) {
            when {
                bootstrapRunning.get() -> "当前正在下载或部署运行环境，请等待完成"
                !upgradeInProgress.compareAndSet(false, true) -> "已有版本升级或回滚任务正在进行中，请稍候完成"
                else -> {
                    activeCoreUpgrade.set(upgrade)
                    null
                }
            }
        }

    private fun finishCoreChange() = synchronized(runtimeMutationAdmission) {
        activeCoreUpgrade.set(null)
        upgradeInProgress.set(false)
    }

    private fun finishRuntimeBootstrap(
        terminal: Map<String, Any?>,
        done: (Map<String, Any?>) -> Unit
    ) {
        // The MethodChannel reply can synchronously trigger a new status read or retry.
        // Finish this owner's writes before admitting another operation or saying it ended.
        synchronized(runtimeMutationAdmission) {
            bootstrapCancelRequested.set(false)
            bootstrapRunning.set(false)
        }
        val snapshot = runCatching { getStatus() }.getOrNull()
        done(if (snapshot != null) terminal + ("status" to snapshot) else terminal)
    }

    fun bootstrapRuntime(
        alreadyAcquiredLock: Boolean = false,
        offlineOnly: Boolean = false,
        done: (Map<String, Any?>) -> Unit,
    ) {
        if (!alreadyAcquiredLock) admitRuntimeBootstrap()?.let { reason ->
            done(mapOf("ok" to false, "error" to reason, "status" to getStatus()))
            return
        }
        worker.execute {
            var terminal: Map<String, Any?> = mapOf("ok" to false, "error" to "bootstrap_failed")
            val extractedOk: Boolean
            var bootstrapErr: String? = null
            var bootstrapCancelled = false
            var startedFgForBootstrap = false
            var overlaysUpdated = false
            try {
                // Pre-stop any in-flight/running engine OUTSIDE bootstrapLock when rootfs or engine slot
                // needs re-deployment so stopEngineSync never waits on startEngineSync while holding bootstrapLock!
                val preCheckManifest = bundled.loadManifest()
                val preCheckArts = preCheckManifest?.optJSONObject("artifacts")
                val preCheckMeta = readMeta()
                val preCheckSlot = preCheckMeta.optString("activeSlot", "slot-a")
                val preBaseArt = preCheckArts?.optJSONObject("baseRootfs")
                val preEngArt = preCheckArts?.optJSONObject("engineInit")
                val preNeedRootfs = preBaseArt != null && (
                    !isContainerExtracted() ||
                        (preBaseArt.optString("sha256", "").isNotEmpty() &&
                            preBaseArt.optString("sha256", "") != preCheckMeta.optString("baseRootfsSha256", ""))
                    )
                val preEngSha = preEngArt?.optString("sha256", "") ?: ""
                val preStoredEngSha = preCheckMeta.optString("engineInitSha256", "")
                val preManifestVer = preCheckManifest?.optString("dshVersion", "0.2.2-rc.5") ?: "0.2.2-rc.5"
                val preNeedEngine = preEngArt != null && BootstrapEngineSeed.needsEngine(
                    isSlotExtracted(preCheckSlot), preCheckManifest?.optString("engineInstallPolicy").orEmpty(),
                    preCheckMeta.optBoolean("userUpgradedAb", false), preManifestVer,
                    preCheckMeta.optString("bundledDshVersion", ""), preEngSha, preStoredEngSha,
                )
                if (preNeedRootfs || preNeedEngine) {
                    stopEngineSync(keepForegroundService = true)
                }
                synchronized(bootstrapLock) {
                    extractedOk = try {
                        sendProgress("layout", 2, "检查设备架构、网络与存储空间…", mapOf("canCancel" to true))
                        if (!Build.SUPPORTED_ABIS.any { it.equals("arm64-v8a", ignoreCase = true) }) {
                            error("当前设备架构 (${Build.SUPPORTED_ABIS.joinToString(",")}) 不支持 ARM64 本机容器，请使用远程设备模式连接桌面端 DSH")
                        }
                        prepareLayout()
                        sweepOrphanedStagingDirs()

                        val manifest = bundled.loadManifest()
                            ?: error("APK 内未找到 runtime/runtime-manifest.json")
                        val arts = manifest.optJSONObject("artifacts")
                            ?: error("runtime-manifest.json 缺少 artifacts 字段")
                        val st = readMeta()
                        val activeSlot = st.optString("activeSlot", "slot-a")
                        val targetSlotDir = if (activeSlot == "slot-b") slotB else slotA
                        val customMirror = st.optString("customRuntimeMirrorUrl", "")

                        val manifestDshVer = manifest.optString("dshVersion", "0.2.2-rc.5")
                        val baseArt = arts.optJSONObject("baseRootfs")
                        val engineArt = arts.optJSONObject("engineInit")
                        val needRootfsCheck = baseArt != null && (
                            !isContainerExtracted() ||
                                (baseArt.optString("sha256", "").isNotEmpty() &&
                                    baseArt.optString("sha256", "") != st.optString("baseRootfsSha256", ""))
                            )
                        val engineSha = engineArt?.optString("sha256", "") ?: ""
                        val storedEngineSha = st.optString("engineInitSha256", "")
                        val engineInstallPolicy = manifest.optString("engineInstallPolicy")
                        val needEngineCheck = engineArt != null && BootstrapEngineSeed.needsEngine(
                            isSlotExtracted(activeSlot), engineInstallPolicy, st.optBoolean("userUpgradedAb", false),
                            manifestDshVer, st.optString("bundledDshVersion", ""), engineSha, storedEngineSha,
                        )
                        for (art in listOfNotNull(baseArt, engineArt)) {
                            check(BootstrapEngineSeed.validArtifact(art.optLong("bytes"), art.optString("sha256"))) {
                                "初始化清单中的运行时包缺少有效的大小或 SHA-256，未部署"
                            }
                        }
                        check(baseArt != null && engineArt != null) { "初始化清单缺少容器底包或 DSH 引擎包" }

                        val rootfsIsBundled = bundled.hasAsset(baseArt.optString("asset", ""))
                        val engineIsBundled = bundled.hasAsset(engineArt.optString("asset", ""))
                        val needsRemoteDownload =
                            (needRootfsCheck && !rootfsIsBundled) || (needEngineCheck && !engineIsBundled)

                        // A killed process can leave an unverified full replacement. Reclaim just
                        // these artifacts' scratch before measuring free space; .part stays resumable.
                        discardAbandonedRuntimeReplacements(manifest, baseArt, engineArt)

                        if (needRootfsCheck || needEngineCheck) {
                            val availBytes = runCatching { StatFs(ctx.filesDir.absolutePath).availableBytes }.getOrDefault(Long.MAX_VALUE)
                            val rootfsMarginMb = if (needRootfsCheck) {
                                if (ubuntuRoot.exists() && isContainerExtracted()) 180L else 360L
                            } else 0L
                            val engineMarginMb = if (needEngineCheck) {
                                if (targetSlotDir.exists() && isSlotExtracted(activeSlot)) 260L else 760L
                            } else 0L
                            val downloadScratchMb = if (needsRemoteDownload) 130L else 0L
                            val requiredBytes = (rootfsMarginMb + engineMarginMb + downloadScratchMb) * 1024L * 1024L
                            if (availBytes < requiredBytes) {
                                val availMb = availBytes / (1024L * 1024L)
                                val reqMb = requiredBytes / (1024L * 1024L)
                                error("手机可用存储空间不足（当前仅剩 ${availMb} MB，至少需要 ${reqMb} MB 用于下载并部署 Ubuntu + DSH 运行环境）")
                            }
                        }

                        if (bootstrapCancelRequested.get()) throw BootstrapCancelledException()

                        GrassBagEngineService.startOrUpdate(
                            ctx,
                            if (needsRemoteDownload) "正在下载并部署 GrassBag 运行环境" else "正在初始化 GrassBag 本机容器",
                            if (needsRemoteDownload) "断点续传下载 Ubuntu + Node 24 + DSH 引擎，请保持应用运行…" else "解压 Ubuntu + Node 24 + DSH 引擎，请保持应用运行…",
                            wakeLockMs = 15 * 60 * 1000L
                        )
                        startedFgForBootstrap = true

                        // 1. Shims & droid-* wrappers (always bundled ~156KB inside APK; atomic swap so live engine isn't broken mid-read)
                        arts.optJSONObject("shims")?.let { art ->
                            val wantSha = art.optString("sha256", "")
                            val prevSha = st.optString("shimsSha256", "")
                            val needShims = !File(shimsRoot, "android-shim.mjs").exists() ||
                                !File(shimsRoot, "pty-bridge.mjs").exists() ||
                                (wantSha.isNotEmpty() && wantSha != prevSha)
                            if (needShims) {
                                sendProgress("shims", 5, "部署 android-shim、CA 证书与 droid-* 工具链…")
                                val stageDir = File(ctx.filesDir, "shims.stage-${System.currentTimeMillis()}")
                                TarGzExtractor.deleteTreeNoFollow(stageDir)
                                bundled.openStream(art.optString("asset"))?.use { ins ->
                                    TarGzExtractor.extractStream(
                                        compressedStream = ins,
                                        destDir = stageDir,
                                        expectedSha256 = wantSha,
                                        totalCompressedBytes = art.optLong("bytes", 0L),
                                        freshDir = true
                                    )
                                } ?: error("无法读取 ${art.optString("asset")}")
                                val backupDir = File(ctx.filesDir, "shims.old-${System.currentTimeMillis()}")
                                TarGzExtractor.deleteTreeNoFollow(backupDir)
                                val movedOld = if (shimsRoot.exists()) shimsRoot.renameTo(backupDir) else false
                                if (!stageDir.renameTo(shimsRoot)) {
                                    TarGzExtractor.deleteTreeNoFollow(shimsRoot)
                                    try {
                                        stageDir.copyRecursively(shimsRoot, overwrite = true)
                                        TarGzExtractor.deleteTreeNoFollow(stageDir)
                                    } catch (t: Throwable) {
                                        if (movedOld && !shimsRoot.exists()) backupDir.renameTo(shimsRoot)
                                        throw t
                                    }
                                }
                                if (movedOld) TarGzExtractor.deleteTreeNoFollow(backupDir)
                                overlaysUpdated = true
                                if (wantSha.isNotEmpty()) {
                                    st.put("shimsSha256", wantSha)
                                    updateMeta { it.put("shimsSha256", wantSha) }
                                }
                            } else {
                                sendProgress("shims", 5, "android-shim 与 droid-* 工具链已是最新")
                            }
                        }

                        if (needRootfsCheck || needEngineCheck) {
                            stopEngineSync(keepForegroundService = true, cancelStartup = false)
                        }

                        // 2 & 3. Deploy Ubuntu + Node 24 rootfs and @deepseek-ai/dsh engine slot.
                        // Fast path: when BOTH payloads are bundled offline in APK, extract in parallel across 2 CPU cores.
                        // Lean APK path: sequentially download (resumable HTTP Range + mirror failover + SHA-256)
                        // -> extract -> immediately delete archive to minimize peak storage and allow clean resume!
                        if (needRootfsCheck && needEngineCheck && rootfsIsBundled && engineIsBundled) {
                            val rootfsTotal = baseArt.optLong("bytes", 75_000_000L).coerceAtLeast(1L)
                            val engineTotal = engineArt.optLong("bytes", 112_000_000L).coerceAtLeast(1L)
                            val combinedTotal = rootfsTotal + engineTotal
                            val rootfsRead = AtomicLong(0L)
                            val engineRead = AtomicLong(0L)
                            val lastEmitMs = AtomicLong(0L)

                            fun reportParallelProgress() {
                                val now = System.currentTimeMillis()
                                val prev = lastEmitMs.get()
                                if (now - prev < 180L || !lastEmitMs.compareAndSet(prev, now)) return
                                val doneBytes = rootfsRead.get() + engineRead.get()
                                val pct = 10 + ((doneBytes * 74L) / combinedTotal).toInt().coerceIn(0, 74)
                                sendProgress(
                                    "rootfs",
                                    pct,
                                    "并行解压 Ubuntu + Node 24 与 DSH $manifestDshVer (${doneBytes / (1024 * 1024)} / ${combinedTotal / (1024 * 1024)} MB)…"
                                )
                            }

                            sendProgress("rootfs", 10, "正在并行部署 Ubuntu + Node 24 与 DSH $manifestDshVer…", mapOf("canCancel" to false), force = true)
                            val fRootfs = worker.submit<Unit> {
                                TarGzExtractor.deleteTreeNoFollow(ubuntuRoot)
                                ubuntuRoot.mkdirs()
                                val extractingFlag = File(ubuntuRoot, ".extracting").apply { writeText("1") }
                                val wantSha = baseArt.optString("sha256", "")
                                bundled.openStream(baseArt.optString("asset"))?.use { ins ->
                                    TarGzExtractor.extractStream(
                                        compressedStream = ins,
                                        destDir = ubuntuRoot,
                                        expectedSha256 = wantSha,
                                        totalCompressedBytes = rootfsTotal,
                                        freshDir = true
                                    ) { read, _ ->
                                        rootfsRead.set(read)
                                        reportParallelProgress()
                                    }
                                } ?: error("无法读取 ${baseArt.optString("asset")}")
                                extractingFlag.delete()
                                File(ubuntuRoot, ".extract-complete").writeText(wantSha.ifBlank { "ok" })
                            }
                            val fEngine = worker.submit<Unit> {
                                TarGzExtractor.deleteTreeNoFollow(targetSlotDir)
                                targetSlotDir.mkdirs()
                                val extractingFlag = File(targetSlotDir, ".extracting").apply { writeText("1") }
                                val wantSha = engineArt.optString("sha256", "")
                                bundled.openStream(engineArt.optString("asset"))?.use { ins ->
                                    TarGzExtractor.extractStream(
                                        compressedStream = ins,
                                        destDir = targetSlotDir,
                                        expectedSha256 = wantSha,
                                        totalCompressedBytes = engineTotal,
                                        freshDir = true
                                    ) { read, _ ->
                                        engineRead.set(read)
                                        reportParallelProgress()
                                    }
                                } ?: error("无法读取 ${engineArt.optString("asset")}")
                                verifyStagedCore(targetSlotDir, manifestDshVer)
                                extractingFlag.delete()
                                File(targetSlotDir, ".extract-complete").writeText(wantSha.ifBlank { "ok" })
                            }
                            var firstErr: Throwable? = null
                            var rootfsOk = false
                            runCatching { fRootfs.get(); rootfsOk = true }.onFailure { firstErr = it.cause ?: it }
                            if (rootfsOk) {
                                val baseSha = baseArt.optString("sha256", "")
                                if (baseSha.isNotEmpty()) st.put("baseRootfsSha256", baseSha)
                            }
                            runCatching { fEngine.get() }.onFailure { if (firstErr == null) firstErr = it.cause ?: it }
                            if (firstErr != null) {
                                if (rootfsOk) writeMeta(st)
                                throw firstErr!!
                            }

                            etcPrepared = false
                            ptySupportedCache = null
                            val baseSha = baseArt.optString("sha256", "")
                            val engSha = engineArt.optString("sha256", "")
                            if (baseSha.isNotEmpty()) st.put("baseRootfsSha256", baseSha)
                            if (engSha.isNotEmpty()) st.put("engineInitSha256", engSha)
                            st.put("bundledDshVersion", manifestDshVer)
                            st.put("dshVersion", manifestDshVer)
                        } else {
                            baseArt?.let { art ->
                                val wantSha = art.optString("sha256", "")
                                if (needRootfsCheck) {
                                    val total = art.optLong("bytes", 75_000_000L).coerceAtLeast(1L)
                                    var downloadedFile: File? = null
                                    val openRootfsStream: () -> InputStream = if (rootfsIsBundled) {
                                        { bundled.openStream(art.optString("asset")) ?: error("无法读取 ${art.optString("asset")}") }
                                    } else {
                                        val file = downloadArtifactResumable(
                                            art = art,
                                            manifest = manifest,
                                            customMirror = customMirror,
                                            displayName = "Ubuntu + Node 24 容器",
                                            pctStart = 6,
                                            pctSpan = 28,
                                            offlineOnly = offlineOnly,
                                        )
                                        downloadedFile = file
                                        { FileInputStream(file) }
                                    }
                                    if (bootstrapCancelRequested.get()) throw BootstrapCancelledException()
                                    val extractBase = if (rootfsIsBundled) 10 else 34
                                    val extractSpan = if (rootfsIsBundled) 38 else 12
                                    sendProgress("rootfs", extractBase, "正在隔离目录解压并校验 Ubuntu 24.04.5 + Node 24.22.3 ARM64…", mapOf("canCancel" to false), force = true)
                                    val requiredRootfsSpace = maxOf(total * 3L, 260L * 1024L * 1024L)
                                    val availRootfsSpace = runCatching { StatFs(containersRoot.absolutePath).availableBytes }.getOrDefault(Long.MAX_VALUE)
                                    if (availRootfsSpace < requiredRootfsSpace) {
                                        error("磁盘可用空间不足（需要至少 ${requiredRootfsSpace / (1024 * 1024)} MB，当前剩余 ${availRootfsSpace / (1024 * 1024)} MB），已保留现有容器环境")
                                    }
                                    val stageRoot = File(containersRoot, "${ubuntuRoot.name}.stage-${System.currentTimeMillis()}")
                                    val oldRootBackup = File(containersRoot, "${ubuntuRoot.name}.old-${System.currentTimeMillis()}")
                                    TarGzExtractor.deleteTreeNoFollow(stageRoot)
                                    TarGzExtractor.deleteTreeNoFollow(oldRootBackup)
                                    stageRoot.mkdirs()
                                    val extractingFlag = File(stageRoot, ".extracting").apply { writeText("1") }
                                    try {
                                        openRootfsStream().use { ins ->
                                            TarGzExtractor.extractStream(
                                                compressedStream = ins,
                                                destDir = stageRoot,
                                                expectedSha256 = if (downloadedFile != null) "" else wantSha,
                                                totalCompressedBytes = total,
                                                freshDir = true
                                            ) { read, tot ->
                                                val pct = if (tot > 0) extractBase + ((read * extractSpan) / tot).toInt().coerceIn(0, extractSpan) else extractBase + extractSpan / 2
                                                sendProgress("rootfs", pct, "正在解压 Ubuntu + Node 24 (${read / (1024 * 1024)} / ${tot / (1024 * 1024)} MB)…")
                                            }
                                        }
                                        val hasShellOrNode = File(stageRoot, "bin/sh").exists() ||
                                            File(stageRoot, "usr/bin/sh").exists() ||
                                            File(stageRoot, "usr/local/bin/node").exists()
                                        if (!hasShellOrNode) {
                                            error("新根文件系统缺少关键可执行文件（bin/sh 或 node），已中止激活并保留原环境")
                                        }
                                        extractingFlag.delete()
                                        File(stageRoot, ".extract-complete").writeText(wantSha.ifBlank { "ok" })
                                        // Atomic swap: move old rootfs aside only AFTER staging extraction & verification succeeded!
                                        val movedOld = if (ubuntuRoot.exists()) ubuntuRoot.renameTo(oldRootBackup) else false
                                        if (ubuntuRoot.exists() && !movedOld) {
                                            error("无法原子切换旧根文件系统目录，已保留原环境")
                                        }
                                        if (!stageRoot.renameTo(ubuntuRoot)) {
                                            if (movedOld && oldRootBackup.exists() && !ubuntuRoot.exists()) {
                                                oldRootBackup.renameTo(ubuntuRoot)
                                            }
                                            error("激活新根文件系统失败，已自动回退到原环境")
                                        }
                                        if (movedOld) {
                                            runCatching { TarGzExtractor.deleteTreeNoFollow(oldRootBackup) }
                                        }
                                    } catch (t: Throwable) {
                                        runCatching { TarGzExtractor.deleteTreeNoFollow(stageRoot) }
                                        if (!ubuntuRoot.exists() && oldRootBackup.exists()) {
                                            runCatching { oldRootBackup.renameTo(ubuntuRoot) }
                                        }
                                        throw t
                                    }
                                    // Immediately reclaim compressed archive (~72MB) once extracted & activated!
                                    downloadedFile?.let { runCatching { it.delete() } }
                                    etcPrepared = false
                                    ptySupportedCache = null
                                    if (wantSha.isNotEmpty()) {
                                        st.put("baseRootfsSha256", wantSha)
                                        updateMeta { it.put("baseRootfsSha256", wantSha) }
                                    }
                                } else {
                                    sendProgress("rootfs", 46, "Ubuntu 24.04.5 + Node 24 容器已就绪，跳过下载")
                                    if (wantSha.isNotEmpty()) st.put("baseRootfsSha256", wantSha)
                                }
                            }

                            engineArt?.let { art ->
                                val wantSha = art.optString("sha256", "")
                                if (needEngineCheck) {
                                    val total = art.optLong("bytes", 116_000_000L).coerceAtLeast(1L)
                                    var downloadedFile: File? = null
                                    val openEngineStream: () -> InputStream = if (engineIsBundled) {
                                        { bundled.openStream(art.optString("asset")) ?: error("无法读取 ${art.optString("asset")}") }
                                    } else {
                                        val file = downloadArtifactResumable(
                                            art = art,
                                            manifest = manifest,
                                            customMirror = customMirror,
                                            displayName = "DSH $manifestDshVer 引擎",
                                            pctStart = 46,
                                            pctSpan = 34,
                                            offlineOnly = offlineOnly,
                                        )
                                        downloadedFile = file
                                        { FileInputStream(file) }
                                    }
                                    if (bootstrapCancelRequested.get()) throw BootstrapCancelledException()
                                    val extractBase = if (engineIsBundled) 50 else 80
                                    val extractSpan = if (engineIsBundled) 34 else 9
                                    sendProgress("engine", extractBase, "正在隔离目录解压并校验真实 DSH $manifestDshVer…", mapOf("canCancel" to false), force = true)
                                    val requiredEngineSpace = maxOf(total * 3L, 320L * 1024L * 1024L)
                                    val availEngineSpace = runCatching { StatFs(slotsRoot.absolutePath).availableBytes }.getOrDefault(Long.MAX_VALUE)
                                    if (availEngineSpace < requiredEngineSpace) {
                                        error("磁盘可用空间不足（需要至少 ${requiredEngineSpace / (1024 * 1024)} MB，当前剩余 ${availEngineSpace / (1024 * 1024)} MB），已保留现有引擎槽位")
                                    }
                                    val stageSlot = File(slotsRoot, "${targetSlotDir.name}.stage-${System.currentTimeMillis()}")
                                    val oldSlotBackup = File(slotsRoot, "${targetSlotDir.name}.old-${System.currentTimeMillis()}")
                                    TarGzExtractor.deleteTreeNoFollow(stageSlot)
                                    TarGzExtractor.deleteTreeNoFollow(oldSlotBackup)
                                    stageSlot.mkdirs()
                                    val extractingFlag = File(stageSlot, ".extracting").apply { writeText("1") }
                                    try {
                                        openEngineStream().use { ins ->
                                            TarGzExtractor.extractStream(
                                                compressedStream = ins,
                                                destDir = stageSlot,
                                                expectedSha256 = if (downloadedFile != null) "" else wantSha,
                                                totalCompressedBytes = total,
                                                freshDir = true
                                            ) { read, tot ->
                                                val pct = if (tot > 0) extractBase + ((read * extractSpan) / tot).toInt().coerceIn(0, extractSpan) else extractBase + extractSpan / 2
                                                sendProgress("engine", pct, "正在部署 DSH 引擎 (${read / (1024 * 1024)} / ${tot / (1024 * 1024)} MB)…")
                                            }
                                        }
                                        verifyStagedCore(stageSlot, manifestDshVer)
                                        extractingFlag.delete()
                                        File(stageSlot, ".extract-complete").writeText(wantSha.ifBlank { "ok" })
                                        val movedOld = if (targetSlotDir.exists()) targetSlotDir.renameTo(oldSlotBackup) else false
                                        if (targetSlotDir.exists() && !movedOld) {
                                            error("无法原子切换旧引擎槽位目录，已保留原槽位")
                                        }
                                        if (!stageSlot.renameTo(targetSlotDir)) {
                                            if (movedOld && oldSlotBackup.exists() && !targetSlotDir.exists()) {
                                                oldSlotBackup.renameTo(targetSlotDir)
                                            }
                                            error("激活新引擎槽位失败，已自动回退到原槽位")
                                        }
                                        if (movedOld) {
                                            runCatching { TarGzExtractor.deleteTreeNoFollow(oldSlotBackup) }
                                        }
                                    } catch (t: Throwable) {
                                        runCatching { TarGzExtractor.deleteTreeNoFollow(stageSlot) }
                                        if (!targetSlotDir.exists() && oldSlotBackup.exists()) {
                                            runCatching { oldSlotBackup.renameTo(targetSlotDir) }
                                        }
                                        throw t
                                    }
                                    // Immediately reclaim compressed archive (~116MB) once extracted & activated!
                                    downloadedFile?.let { runCatching { it.delete() } }
                                    if (wantSha.isNotEmpty()) {
                                        st.put("engineInitSha256", wantSha)
                                        updateMeta { it.put("engineInitSha256", wantSha) }
                                    }
                                    st.put("bundledDshVersion", manifestDshVer)
                                    st.put("dshVersion", manifestDshVer)
                                } else {
                                    sendProgress("engine", 88, "DSH 引擎槽位 $activeSlot 核心已就绪")
                                    if (engineInstallPolicy != BootstrapEngineSeed.FRESH_ONLY &&
                                        st.optString("bundledDshVersion", "").isEmpty()) {
                                        st.put("bundledDshVersion", manifestDshVer)
                                    }
                                }
                            }
                        }

                        updateRelativeSymlink(File(containersRoot, "current"), ubuntuRoot.name)
                        ensureContainerEtcFiles(force = true)
                        ensureContainerAdbOverlaySync()
                        sendProgress("toolkits", 89, "部署预装 Agent 常用命令行工具链（zstd / rg / fd / jq / git / curl / ssh…）…")
                        ensureContainerAgentCliOverlaySync()

                        // 3b. Always apply tiny ~102KB APK-bundled dsh-gbridge overlay on top of target slot
                        arts.optJSONObject("gbridge")?.let { art ->
                            val wantSha = art.optString("sha256", "")
                            val prevSha = st.optString("gbridgeSha256_$activeSlot", st.optString("gbridgeSha256", ""))
                            val bridgeDir = File(targetSlotDir, "dsh-gbridge")
                            val needBridge = needEngineCheck ||
                                !File(bridgeDir, "lib/index.js").exists() ||
                                (wantSha.isNotEmpty() && wantSha != prevSha)
                            if (needBridge) {
                                sendProgress("gbridge", 90, "增量更新零侵入桥 dsh-gbridge…")
                                val stageBridge = File(targetSlotDir, "dsh-gbridge.stage-${System.currentTimeMillis()}")
                                TarGzExtractor.deleteTreeNoFollow(stageBridge)
                                bundled.openStream(art.optString("asset"))?.use { ins ->
                                    TarGzExtractor.extractStream(ins, stageBridge, wantSha, art.optLong("bytes", 0L), freshDir = true)
                                } ?: error("无法读取 ${art.optString("asset")}")
                                val backupBridge = File(targetSlotDir, "dsh-gbridge.old-${System.currentTimeMillis()}")
                                TarGzExtractor.deleteTreeNoFollow(backupBridge)
                                val movedOld = if (bridgeDir.exists()) bridgeDir.renameTo(backupBridge) else false
                                if (!stageBridge.renameTo(bridgeDir)) {
                                    TarGzExtractor.deleteTreeNoFollow(bridgeDir)
                                    try {
                                        stageBridge.copyRecursively(bridgeDir, overwrite = true)
                                        TarGzExtractor.deleteTreeNoFollow(stageBridge)
                                    } catch (t: Throwable) {
                                        if (movedOld && !bridgeDir.exists()) backupBridge.renameTo(bridgeDir)
                                        throw t
                                    }
                                }
                                if (movedOld) TarGzExtractor.deleteTreeNoFollow(backupBridge)
                                overlaysUpdated = true
                                if (wantSha.isNotEmpty()) {
                                    st.put("gbridgeSha256", wantSha)
                                    st.put("gbridgeSha256_$activeSlot", wantSha)
                                }
                            }
                        }

                        updateRelativeSymlink(File(slotsRoot, "current"), activeSlot)
                        updateRelativeSymlink(File(slotsRoot, "lkg"), st.optString("lkgSlot", activeSlot))

                        writeAllAndroidCordisPatches(File(targetSlotDir, "dsh-gbridge"), activeSlot)

                        sendProgress("daemons", 91, "启动 0600 UDS 安全守护进程与本机 DSH 引擎…")
                        phoneDaemon.start()
                        droidDaemon.start()

                        updateMeta { fresh ->
                            fresh.put("initialized", true)
                            fresh.put("activeSlot", activeSlot)
                            fresh.put("lkgSlot", fresh.optString("lkgSlot", st.optString("lkgSlot", activeSlot)))
                            fresh.put("containerVersion", manifest.optString("containerVersion", "Ubuntu 24.04.5 · Node 24.22.3"))
                            val shimsSha = st.optString("shimsSha256", "")
                            if (shimsSha.isNotEmpty()) fresh.put("shimsSha256", shimsSha)
                            val baseSha = st.optString("baseRootfsSha256", "")
                            if (baseSha.isNotEmpty()) fresh.put("baseRootfsSha256", baseSha)
                            val engSha = st.optString("engineInitSha256", "")
                            if (engSha.isNotEmpty()) fresh.put("engineInitSha256", engSha)
                            val gbSha = st.optString("gbridgeSha256", "")
                            if (gbSha.isNotEmpty()) fresh.put("gbridgeSha256", gbSha)
                            val gbSlotSha = st.optString("gbridgeSha256_$activeSlot", "")
                            if (gbSlotSha.isNotEmpty()) fresh.put("gbridgeSha256_$activeSlot", gbSlotSha)
                            val bundledVer = st.optString("bundledDshVersion", "")
                            if (bundledVer.isNotEmpty()) fresh.put("bundledDshVersion", bundledVer)
                            val dshVer = st.optString("dshVersion", "")
                            if (dshVer.isNotEmpty()) {
                                fresh.put("dshVersion", dshVer)
                            } else if (fresh.optString("dshVersion", "").isEmpty()) {
                                fresh.put("dshVersion", manifestDshVer)
                            }
                            fresh.put("bridgeVersion", manifest.optString("bridgeVersion", "0.2.0"))
                            if (!fresh.optBoolean("executorModePinned", false)) {
                                fresh.put("executorMode", detectExecutor())
                            }
                        }
                        lastEngineError = null
                        true
                    } catch (c: BootstrapCancelledException) {
                        bootstrapCancelled = true
                        if ((startedFgForBootstrap || alreadyAcquiredLock) &&
                            !isEngineAlive() &&
                            activeToolkitInstalls.get() <= 0 &&
                            !upgradeInProgress.get()
                        ) {
                            GrassBagEngineService.stop(ctx)
                        }
                        sendProgress("cancelled", 0, c.message ?: "已暂停下载，断点进度已保留")
                        false
                    } catch (err: Throwable) {
                        Log.e(TAG, "bootstrapRuntime failed", err)
                        bootstrapErr = err.message ?: "bootstrap_failed"
                        lastEngineError = bootstrapErr
                        if ((startedFgForBootstrap || alreadyAcquiredLock) &&
                            !isEngineAlive() &&
                            activeToolkitInstalls.get() <= 0 &&
                            !upgradeInProgress.get()
                        ) {
                            GrassBagEngineService.stop(ctx)
                        }
                        sendProgress("error", 0, "本机环境部署失败：${bootstrapErr}")
                        false
                    }
                }

                if (!extractedOk) {
                    terminal = if (bootstrapCancelled) {
                        mapOf("ok" to false, "cancelled" to true)
                    } else {
                        mapOf("ok" to false, "error" to (bootstrapErr ?: "bootstrap_failed"))
                    }
                    return@execute
                }
                cachedInstalledToolkits = null
                invalidateExtractionCaches()

                // Release bootstrapLock BEFORE starting DSH engine so status/start calls never stall!
                if (bootstrapCancelRequested.get()) {
                    if ((startedFgForBootstrap || alreadyAcquiredLock) &&
                        !isEngineAlive() &&
                        activeToolkitInstalls.get() <= 0 &&
                        !upgradeInProgress.get()
                    ) {
                        GrassBagEngineService.stop(ctx)
                    }
                    sendProgress("cancelled", 0, "已暂停部署，容器环境已保留", mapOf("canCancel" to false), force = true)
                    terminal = mapOf("ok" to false, "cancelled" to true)
                    return@execute
                }
                if (overlaysUpdated && isEngineAlive()) {
                    appendLog("[runtime] overlays updated during bootstrap; restarting DSH engine to apply updates...")
                    stopEngineSync(keepForegroundService = true, emitStoppedEvent = false)
                }
                sendProgress("engine_boot", 92, "正在高速拉起本机 DSH 引擎（首次编译缓存约需 6-15 秒）…", mapOf("canCancel" to false), force = true)
                val engineRes = try {
                    startEngineSync()
                } catch (t: Throwable) {
                    mapOf("ok" to false, "error" to (t.message ?: t.javaClass.simpleName))
                }
                val ok = engineRes["ok"] == true
                if (ok) {
                    val bootMs = (engineRes["bootMs"] as? Number)?.toLong() ?: 0L
                    val execTag = engineRes["executorMode"]?.toString() ?: "tawcroot"
                    val sec = if (bootMs > 0) String.format(Locale.US, "%.1fs", bootMs / 1000.0) else ""
                    sendProgress("ready", 100, "本机 Ubuntu + Node 24 + DSH 引擎已就绪 ($execTag${if (sec.isNotEmpty()) " · $sec" else ""})")
                    terminal = mapOf("ok" to true, "engineStarted" to true, "bootMs" to bootMs)
                } else {
                    val errStr = engineRes["error"]?.toString() ?: "engine_start_failed"
                    if (startedFgForBootstrap && !isEngineAlive() && activeToolkitInstalls.get() <= 0) {
                        GrassBagEngineService.stop(ctx)
                    }
                    sendProgress("error", 0, "容器已部署，但 DSH 启动失败：$errStr")
                    terminal = mapOf("ok" to false, "engineStarted" to false, "error" to errStr)
                }
            } catch (outerErr: Throwable) {
                val msg = outerErr.message ?: outerErr.javaClass.simpleName
                terminal = mapOf("ok" to false, "error" to msg)
                Log.e(TAG, "bootstrapRuntime outer worker failed", outerErr)
                if (startedFgForBootstrap && !isEngineAlive() && activeToolkitInstalls.get() <= 0 && !upgradeInProgress.get()) {
                    GrassBagEngineService.stop(ctx)
                }
                sendProgress("error", 0, "本机环境部署失败：$msg")
            } finally {
                finishRuntimeBootstrap(terminal, done)
            }
        }
    }

    fun startEngine(done: (Map<String, Any?>) -> Unit) {
        worker.execute {
            val res = try {
                startEngineSync()
            } catch (t: Throwable) {
                mapOf("ok" to false, "error" to (t.message ?: t.javaClass.simpleName), "status" to getStatus())
            }
            done(res)
        }
    }

    fun restartEngine(done: (Map<String, Any?>) -> Unit) {
        worker.execute {
            val res = try {
                // Keep FGS alive across stop -> start so Android 12+ never rejects re-foregrounding if backgrounded!
                stopEngineSync(keepForegroundService = true, emitStoppedEvent = false)
                startEngineSync()
            } catch (t: Throwable) {
                mapOf("ok" to false, "error" to (t.message ?: t.javaClass.simpleName), "status" to getStatus())
            }
            done(res)
        }
    }

    /**
     * Switches local DSH from fast slim native mode to full browser WebUI mode (`dsh-client-modules`
     * + browser UI plugins) on demand when the user opens Official WebUI on local Android.
     */
    fun enableLocalWebUi(done: (Map<String, Any?>) -> Unit) {
        worker.execute {
            try {
                val alreadyFull = localWebUiEnabled && isEngineAlive() && engineState == "running" && runCatching {
                    probeLocalCapabilities()
                        ?.optJSONObject("domains")
                        ?.optJSONObject("webTicket")
                        ?.optBoolean("clientModulesMounted", false) == true
                }.getOrDefault(false)
                if (alreadyFull) {
                    done(mapOf("ok" to true, "alreadyEnabled" to true, "status" to getStatus()))
                    return@execute
                }
                localWebUiEnabled = true
                val activeSlot = readMeta().optString("activeSlot", "slot-a")
                runCatching { ensureAndroidCordisPatchForCurrentMode(activeSlot) }
                stopEngineSync(keepForegroundService = true, emitStoppedEvent = false)
                val res = startEngineSync()
                done(res)
            } catch (t: Throwable) {
                done(mapOf("ok" to false, "error" to (t.message ?: t.javaClass.simpleName), "status" to getStatus()))
            }
        }
    }

    fun stopEngine(): Map<String, Any?> {
        stopEngineSync()
        return mapOf("ok" to true, "status" to getStatus())
    }

    private fun extractProcessPid(proc: Process): Int? {
        Regex("""pid=(\d+)""").find(proc.toString())?.groupValues?.getOrNull(1)?.toIntOrNull()?.let {
            if (it > 1) return it
        }
        runCatching {
            val m = proc.javaClass.getMethod("pid")
            (m.invoke(proc) as? Number)?.toInt()
        }.getOrNull()?.let { if (it > 1) return it }
        return runCatching {
            val field = proc.javaClass.getDeclaredField("pid")
            field.isAccessible = true
            (field.get(proc) as? Number)?.toInt()
        }.getOrNull()
    }

    private fun findDescendantPids(rootPid: Int): List<Int> {
        val myPid = android.os.Process.myPid()
        val ppidByPid = HashMap<Int, Int>()
        runCatching {
            File("/proc").listFiles()?.forEach { entry ->
                val p = entry.name.toIntOrNull() ?: return@forEach
                if (p <= 1 || p == myPid) return@forEach
                val statText = runCatching { File(entry, "stat").readText() }.getOrNull() ?: return@forEach
                val closeIdx = statText.lastIndexOf(')')
                if (closeIdx < 0 || closeIdx + 2 >= statText.length) return@forEach
                val fields = statText.substring(closeIdx + 2).trim().split(WHITESPACE_REGEX)
                val ppid = fields.getOrNull(1)?.toIntOrNull() ?: return@forEach
                ppidByPid[p] = ppid
            }
        }
        val descendants = mutableListOf<Int>()
        val queue = ArrayDeque<Int>()
        queue.add(rootPid)
        val visited = HashSet<Int>().apply { add(rootPid) }
        while (queue.isNotEmpty()) {
            val cur = queue.removeFirst()
            for ((child, parent) in ppidByPid) {
                if (parent == cur && visited.add(child)) {
                    descendants.add(child)
                    queue.add(child)
                }
            }
        }
        return descendants
    }

    private fun killProcessGroupSafe(pid: Int) {
        if (pid <= 1 || pid == android.os.Process.myPid()) return
        val stat = readProcStat(pid)
        val isZombie = stat?.first == "Z" || stat?.first == "X"
        if (!isZombie && !isValidEnginePid(pid)) return
        val myPgid = readProcStat(android.os.Process.myPid())?.second ?: -1
        val targetPgid = stat?.second ?: -1
        val canKillGroup = targetPgid > 1 && targetPgid != myPgid
        // When PRoot shares the Android app's PGID (`canKillGroup == false`), collect its same-UID
        // `/proc` descendant tree (node/bash/MCP children) so SIGKILLing PRoot never leaks orphans on :13080!
        val descendants = if (!canKillGroup) findDescendantPids(pid) else emptyList()
        if (canKillGroup) {
            runCatching { Os.kill(-targetPgid, 15) } // SIGTERM whole container session/process group
        } else {
            for (child in descendants.asReversed()) {
                runCatching { Os.kill(child, 15) }
            }
        }
        if (!isZombie) {
            runCatching { Os.kill(pid, 15) }
        }
        runCatching { Thread.sleep(150) }
        if (canKillGroup) {
            runCatching { Os.kill(-targetPgid, 9) } // SIGKILL remaining children (bash/MCP/dev servers)
        } else {
            for (child in descendants.asReversed()) {
                runCatching { Os.kill(child, 9) }
            }
        }
        if (!isZombie) {
            runCatching { Os.kill(pid, 9) }
        }
    }

    /**
     * Kills a spawned subprocess AND its entire process group (`-pgid`) so timed-out `npm`/`apt-get`
     * runs or closed terminal tabs never leave orphan grandchild processes holding ports or pipe FDs.
     */
    private fun killSubprocessGroup(proc: Process, graceMs: Long = 200L) {
        val pid = extractProcessPid(proc)
        val myPgid = readProcStat(android.os.Process.myPid())?.second ?: -1
        val targetPgid = if (pid != null && pid > 1) readProcStat(pid)?.second ?: -1 else -1
        val canKillGroup = targetPgid > 1 && targetPgid != myPgid
        val descendants = if (!canKillGroup && pid != null && pid > 1) findDescendantPids(pid) else emptyList()
        if (canKillGroup) {
            runCatching { Os.kill(-targetPgid, 15) }
        } else {
            for (child in descendants.asReversed()) {
                runCatching { Os.kill(child, 15) }
            }
        }
        runCatching { proc.destroy() }
        if (graceMs > 0L) {
            runCatching { proc.waitFor(graceMs, TimeUnit.MILLISECONDS) }
        }
        if (canKillGroup) {
            runCatching { Os.kill(-targetPgid, 9) }
        } else {
            for (child in descendants.asReversed()) {
                runCatching { Os.kill(child, 9) }
            }
        }
        runCatching { proc.destroyForcibly() }
    }

    /**
     * Sweeps any orphaned same-UID DSH engine processes (`@deepseek-ai/dsh` / `--port 13080`)
     * that escaped `dsh-engine.pid` recording (e.g. cold-boot timeout before V8 wrote the PID file).
     */
    private fun sweepOrphanedEngineProcesses() {
        val myPid = android.os.Process.myPid()
        val myUid = Os.getuid()
        runCatching {
            File("/proc").listFiles()?.forEach { entry ->
                val p = entry.name.toIntOrNull() ?: return@forEach
                if (p <= 1 || p == myPid) return@forEach
                val st = runCatching { Os.lstat(entry.absolutePath) }.getOrNull() ?: return@forEach
                if (st.st_uid != myUid) return@forEach
                val cmdBytes = runCatching { File(entry, "cmdline").readBytes() }.getOrNull() ?: return@forEach
                if (cmdBytes.isEmpty()) return@forEach
                val cmdline = cmdBytes.toString(Charsets.UTF_8).replace('\u0000', ' ')
                if ((cmdline.contains("@deepseek-ai/dsh") || cmdline.contains("android-shim.mjs")) &&
                    (cmdline.contains("13080") || cmdline.contains("dsh web"))
                ) {
                    killProcessGroupSafe(p)
                }
            }
        }
    }

    private fun killRecordedEnginePid() {
        runCatching {
            if (pidFile.exists()) {
                val pid = pidFile.readText().trim().toIntOrNull()
                if (pid != null && pid > 1) {
                    killProcessGroupSafe(pid)
                }
                pidFile.delete()
            }
        }
    }

    private fun stopEngineSync(
        keepForegroundService: Boolean = false,
        emitStoppedEvent: Boolean = true,
        cancelStartup: Boolean = true,
        nextState: String = "stopped"
    ) {
        if (keepForegroundService) {
            keepFgsAcrossStop.set(true)
        }
        if (cancelStartup) {
            autoRecoverPending.set(false)
            stopEpoch.incrementAndGet()
            synchronized(readinessSignal) { readinessSignal.notifyAll() }
            val inFlightLatch = synchronized(engineLock) { activeStartupLatch }
            if (inFlightLatch != null) {
                runCatching { inFlightLatch.await(2500, TimeUnit.MILLISECONDS) }
            }
        }
        var shouldDismissOverlay = false
        synchronized(engineLock) {
            dshProcess?.let { proc ->
                appendLog("[runtime] stopping DSH engine...")
                // Terminate child process group first (via recorded PID from setsid session, or direct
                // proc PID if killed before pidFile was written) so no orphan worker survives stop/fallback.
                killRecordedEnginePid()
                extractProcessPid(proc)?.let { procPid ->
                    if (procPid > 1) killProcessGroupSafe(procPid)
                }
                runCatching { proc.destroy() }
                runCatching { proc.waitFor(1200, TimeUnit.MILLISECONDS) }
                runCatching { proc.destroyForcibly() }
                runCatching { proc.waitFor(500, TimeUnit.MILLISECONDS) }
                // Close stdout pipe so any blocked log reader thread exits immediately even if a grandchild held fd 1/2.
                runCatching { proc.inputStream.close() }
                extractProcessPid(proc)?.let { procPid ->
                    if (procPid > 1) killProcessGroupSafe(procPid)
                }
            }
            killRecordedEnginePid()
            sweepOrphanedEngineProcesses()
            dshProcess = null
            adoptedRunning = false
            dshWebUrl = null
            activeExecutorUsed = null
            engineState = nextState
            SafetyGate.endTurn()
            GrassBagEngineService.clearNativeActiveWork()
            shouldDismissOverlay = true
            runCatching { if (bridgeSocket.exists()) bridgeSocket.delete() }
            if (!keepForegroundService) {
                keepFgsAcrossStop.set(false)
                GrassBagEngineService.stop(ctx)
            }
            if (emitStoppedEvent) {
                emit("engine_state", mapOf("state" to nextState))
            }
        }
        if (shouldDismissOverlay) {
            PhoneOverlayController.peekInstance()?.dismissAll()
        }
    }

    @SuppressLint("SdCardPath")
    private fun mapContainerWorkdirToHost(workDirInsideContainer: String): File {
        val clean = workDirInsideContainer.trim().trimEnd('/').ifEmpty { "/root/workspace" }
        val fallback = File(homeDir, "workspace")
        if (clean.indexOf('\u0000') >= 0) return fallback
        fun confinedChild(base: File, rel: String): File {
            val baseCanon = runCatching { base.canonicalFile }.getOrNull() ?: return fallback
            val candCanon = runCatching { File(baseCanon, rel).canonicalFile }.getOrNull() ?: return fallback
            val prefix = baseCanon.path.trimEnd(File.separatorChar) + File.separator
            return if (candCanon.path == baseCanon.path || candCanon.path.startsWith(prefix)) candCanon else fallback
        }
        return when {
            clean == "/root" -> homeDir
            clean.startsWith("/root/") -> confinedChild(homeDir, clean.removePrefix("/root/"))
            clean == "/opt/dsh-slots" -> slotsRoot
            clean.startsWith("/opt/dsh-slots/") -> confinedChild(slotsRoot, clean.removePrefix("/opt/dsh-slots/"))
            clean == "/sdcard" -> Environment.getExternalStorageDirectory()
            clean.startsWith("/sdcard/") -> confinedChild(Environment.getExternalStorageDirectory(), clean.removePrefix("/sdcard/"))
            clean == "/tmp" -> File(ubuntuRoot, "tmp")
            clean.startsWith("/") -> confinedChild(ubuntuRoot, clean.removePrefix("/"))
            else -> fallback
        }
    }

    private fun resolveHostDirForContainerWorkdir(workDirInsideContainer: String): File {
        val candidate = mapContainerWorkdirToHost(workDirInsideContainer)
        return if (candidate.isDirectory) candidate else File(homeDir, "workspace").also { it.mkdirs() }
    }

    private fun canOpenDirForBind(path: String): Boolean {
        return runCatching {
            val fd = Os.open(path, OsConstants.O_RDONLY, 0)
            runCatching { Os.close(fd) }
            true
        }.getOrDefault(false)
    }

    private fun buildProotProcess(
        commandArgs: List<String>,
        workDirInsideContainer: String = "/root",
        includeBridgeSecrets: Boolean = false,
        forceProot: Boolean? = null,
        disableProotSeccomp: Boolean? = null,
        compileCacheEmpty: Boolean = false,
        allowBackgroundDaemon: Boolean = false,
        mergeStderr: Boolean = true
    ): Pair<ProcessBuilder, String> {
        val nativeLibDir = File(ctx.applicationInfo.nativeLibraryDir)
        val tawcBin = File(nativeLibDir, "libtawcroot.so")
        val prootBin = File(nativeLibDir, "libproot.so")
        val prootLoader = File(nativeLibDir, "libproot_loader.so")

        val meta = readMeta()
        val cachedDisableProotSeccomp =
            meta.optString("prootSeccompUnsupportedFingerprint", "") == Build.FINGERPRINT
        val effectiveForceProot = forceProot ?: (activeExecutorUsed == "proot" || activeExecutorUsed == "proot-legacy")
        val effectiveDisableSeccomp =
            disableProotSeccomp ?: (activeExecutorUsed == "proot-legacy" || cachedDisableProotSeccomp)
        val wantTawc = !effectiveForceProot && tawcBin.exists() && effectiveExecutorMode(meta) == "tawcroot"
        if (!wantTawc) {
            check(prootBin.exists()) { "libproot.so not found in ${nativeLibDir.absolutePath}" }
        }

        prootTmpDir.mkdirs()
        tawcTmpDir.mkdirs()
        File(homeDir, ".cache/node-compile-cache").mkdirs()
        if (!etcPrepared) {
            ensureContainerEtcFiles(force = false)
        }

        // Never fall back to `homeDir` for `/root/shared` (that would bind `/root` recursively inside itself!).
        // Cache resolved sharedDir in memory & meta so warm boots skip a cold `getExternalFilesDir` Binder IPC!
        val sharedDir = cachedSharedDir?.takeIf { it.isDirectory } ?: run {
            val savedPath = meta.optString("cachedSharedDirPath", "")
            val fromSaved = if (savedPath.isNotEmpty()) File(savedPath).takeIf { it.isDirectory && it.path != homeDir.path } else null
            val resolved = fromSaved ?: run {
                val extShared = ctx.getExternalFilesDir(null)
                if (extShared != null && extShared.canonicalPath != homeDir.canonicalPath) {
                    extShared
                } else {
                    File(ctx.filesDir, "volumes/shared")
                }
            }
            resolved.mkdirs()
            cachedSharedDir = resolved
            if (savedPath != resolved.absolutePath) {
                worker.execute { runCatching { updateMeta { it.put("cachedSharedDirPath", resolved.absolutePath) } } }
            }
            resolved
        }
        val hostExternalStorage = Environment.getExternalStorageDirectory().absolutePath
        val mountSdcard = meta.optBoolean("sdcardMounted", false) && canOpenDirForBind(hostExternalStorage)

        val executorTag: String
        val pb: ProcessBuilder
        if (wantTawc) {
            executorTag = "tawcroot"
            // CRITICAL: Do NOT `-b` bind `/tmp`! In tawcroot (`path_orchestrate.c`), paths matched
            // by a bind bypass the rootfs symlink resolver & linkstore, causing apt's staged symlinks
            // (`/tmp/apt-dpkg-install-*/0-*.deb -> /var/cache/apt/archives/*.deb`) and python/pip/gcc
            // guest symlinks in `/tmp` to fail with ENOENT! Use the native rootfs `ubuntuRoot/tmp`.
            val args = mutableListOf(
                tawcBin.absolutePath,
                "-s", // Create an isolated POSIX session/PGID so stop/restart cleanly reaps all child trees
                "-r", ubuntuRoot.absolutePath,
                "-b", "/dev:/dev",
                "-b", "/proc:/proc",
                "-b", "${homeDir.absolutePath}:/root",
                "-b", "${sharedDir.absolutePath}:/root/shared",
                "-b", "${slotsRoot.absolutePath}:/opt/dsh-slots",
                "-b", "${shimsRoot.absolutePath}:/opt/shims",
                "-b", "${runRoot.absolutePath}:/run/grassbag"
            )
            // Only bind /dev/pts separately if SELinux permits opening /dev/pts directly (cached once).
            val canPts = cachedCanBindDevPts ?: canOpenDirForBind("/dev/pts").also { cachedCanBindDevPts = it }
            if (canPts) {
                args.addAll(listOf("-b", "/dev/pts:/dev/pts"))
            }
            if (mountSdcard) {
                args.addAll(listOf("-b", "$hostExternalStorage:/sdcard"))
            }
            args.add("--")
            args.addAll(commandArgs)
            pb = ProcessBuilder(args)
                .directory(resolveHostDirForContainerWorkdir(workDirInsideContainer))
                .redirectErrorStream(mergeStderr)
        } else {
            executorTag = if (effectiveDisableSeccomp) "proot-legacy" else "proot"
            // Keep `/tmp` inside `ubuntuRoot/tmp` for uniform rootfs semantics; `PROOT_TMP_DIR`
            // env var still points to host `prootTmpDir` for PRoot's internal loader stubs.
            val args = mutableListOf(
                prootBin.absolutePath,
                "-0",
            )
            if (!allowBackgroundDaemon) {
                args.add("--kill-on-exit")
            }
            args.addAll(
                listOf(
                    "--link2symlink",
                    "-r", ubuntuRoot.absolutePath,
                    "-b", "/dev",
                    "-b", "/proc",
                    "-b", "${homeDir.absolutePath}:/root",
                    "-b", "${sharedDir.absolutePath}:/root/shared",
                    "-b", "${slotsRoot.absolutePath}:/opt/dsh-slots",
                    "-b", "${shimsRoot.absolutePath}:/opt/shims",
                    "-b", "${runRoot.absolutePath}:/run/grassbag",
                    "-w", workDirInsideContainer
                )
            )
            if (File("/dev/pts").exists()) {
                args.addAll(listOf("-b", "/dev/pts"))
            }
            if (mountSdcard) {
                args.addAll(listOf("-b", "$hostExternalStorage:/sdcard"))
            }
            // Strip Android Bionic LD_LIBRARY_PATH inside PRoot guest so Ubuntu glibc binaries never load host .so files!
            if (File(ubuntuRoot, "usr/bin/env").exists()) {
                args.addAll(listOf("/usr/bin/env", "-u", "LD_LIBRARY_PATH"))
            }
            args.addAll(commandArgs)
            pb = ProcessBuilder(args).redirectErrorStream(mergeStderr)
        }

        // Avoid blocking `spawnProcess()` behind a cold `ConnectivityManager.getLinkProperties` Binder IPC:
        // use warm cached DNS if already populated, otherwise fall back immediately while `refreshContainerDns()`
        // updates `/etc/resolv.conf` asynchronously (`android-shim.mjs` reads `/etc/resolv.conf` directly).
        val dnsServers = (cachedDnsServers ?: listOf("223.5.5.5", "8.8.8.8", "1.1.1.1")).joinToString(",")
        val containerShell = if (File(ubuntuRoot, "bin/bash").exists()) "/bin/bash" else "/bin/sh"
        val caCertExists = File(ubuntuRoot, "etc/ssl/certs/ca-certificates.crt").exists()
        val proxyInfo = if (meta.optBoolean("useSystemProxy", false)) resolveSystemProxyInfo() else null
        pb.environment().apply {
            clear()
            if (!wantTawc) {
                put("LD_LIBRARY_PATH", nativeLibDir.absolutePath)
                if (prootLoader.exists()) put("PROOT_LOADER", prootLoader.absolutePath)
                put("PROOT_TMP_DIR", prootTmpDir.absolutePath)
                if (effectiveDisableSeccomp) {
                    put("PROOT_NO_SECCOMP", "1")
                } else {
                    // Android 9+ kernels are Linux >= 4.8; skip PRoot's startup seccomp probe fork!
                    val rel = runCatching { Os.uname().release }.getOrDefault("")
                    val parts = rel.split('.')
                    val maj = parts.getOrNull(0)?.toIntOrNull() ?: 0
                    val min = parts.getOrNull(1)?.takeWhile { it.isDigit() }?.toIntOrNull() ?: 0
                    if (maj > 4 || (maj == 4 && min >= 8)) {
                        put("PROOT_ASSUME_NEW_SECCOMP", "1")
                    }
                }
            }
            put("HOME", "/root")
            put("USER", "root")
            put("LOGNAME", "root")
            put("SHELL", containerShell)
            put("TZ", TimeZone.getDefault().id)
            put("TERM", "xterm-256color")
            put("LANG", "C.UTF-8")
            put("TMPDIR", "/tmp")
            put("DEBIAN_FRONTEND", "noninteractive")
            put("UCF_FORCE_CONFFOLD", "1")
            put("NEEDRESTART_SUSPEND", "1")
            put("PIP_BREAK_SYSTEM_PACKAGES", "1")
            put("PS1", "\\u@grassbag:\\w\\$ ")
            put("PATH", "/usr/local/bin:/opt/shims/droid-bin:/root/.local/bin:/usr/sbin:/usr/bin:/sbin:/bin")
            put("DSH_HOME", "/root/.dsh")
            put("DSH_VERSION", meta.optString("dshVersion", "0.2.2-rc.5"))
            put("DSH_PERMISSION_MODE", "danger-full-access")
            put("DSH_TELEMETRY_DISABLED", "1")
            put("GBRIDGE_DNS_SERVERS", dnsServers)
            put("GBRIDGE_LOCAL_ANDROID", "1")
            put("GBRIDGE_DEFAULT_WORKSPACE", "/root/workspace")
            if (caCertExists) {
                put("SSL_CERT_FILE", "/etc/ssl/certs/ca-certificates.crt")
                put("CURL_CA_BUNDLE", "/etc/ssl/certs/ca-certificates.crt")
                put("REQUESTS_CA_BUNDLE", "/etc/ssl/certs/ca-certificates.crt")
                put("GIT_SSL_CAINFO", "/etc/ssl/certs/ca-certificates.crt")
            }
            if (proxyInfo != null) {
                val (proxyUrl, noProxyList) = proxyInfo
                put("HTTP_PROXY", proxyUrl)
                put("HTTPS_PROXY", proxyUrl)
                put("http_proxy", proxyUrl)
                put("https_proxy", proxyUrl)
                put("NO_PROXY", noProxyList)
                put("no_proxy", noProxyList)
            }
            // Always set NODE_USE_ENV_PROXY=1 on Node 24 so built-in `fetch()`/`undici` initializes
            // with `EnvHttpProxyAgent` from boot, enabling hot proxy toggle via `/run/grassbag/net-gen`!
            put("NODE_USE_ENV_PROXY", "1")
            put("GBRIDGE_NET_GEN_FILE", "/run/grassbag/net-gen")
            if (includeBridgeSecrets) {
                // Scope shim + V8 compile cache strictly to the DSH engine process (not shells/npm/droid scripts).
                // Cap libuv threadpool & glibc malloc arenas inside PRoot/Tawcroot so long sessions never
                // spawn 8+ syscall-intercepted worker threads or bloat native RSS with per-thread arenas.
                put("UV_THREADPOOL_SIZE", "2")
                put("MALLOC_ARENA_MAX", "2")
                put("GBRIDGE_DSH_BOOT", "1")
                put("GBRIDGE_BOOT_CACHE_TIMEOUT_MS", if (forceProot == true) "120000" else "90000")
                put("GBRIDGE_BOOT_CACHE_GRACE_MS", "500")
                if (compileCacheEmpty) {
                    put("GBRIDGE_COMPILE_CACHE_EMPTY", "1")
                }
                put("NODE_COMPILE_CACHE", "/root/.cache/node-compile-cache")
                put("GBRIDGE_UNIX_SOCKET", "/run/grassbag/bridge.sock")
                put("GBRIDGE_PHONE_SOCKET", "/run/grassbag/phone-control.sock")
                put("GBRIDGE_PID_FILE", "/run/grassbag/dsh-engine.pid")
                // Deliver bearer tokens via a one-time 0600 file that dsh-gbridge immediately unlinks on import,
                // so `/proc/<pid>/environ` never exposes privileged tokens to same-UID terminal/agent processes.
                // Use UUID instead of `vault` so local cold boot never touches KeystoreVault / gb_vault_v1 XML!
                val secretFileName = ".boot-${UUID.randomUUID().toString().replace("-", "").take(24)}.json"
                val secretHostFile = File(runRoot, secretFileName)
                val wroteSecretsFile = runCatching {
                    if (!runRoot.isDirectory) runRoot.mkdirs()
                    // Clean up stale unconsumed bootstrap files synchronously BEFORE writing the new file
                    // (inside engineLock) so a prior executor attempt's async cleanup can NEVER race and
                    // delete the active fallback attempt's secrets file!
                    runRoot.listFiles()?.forEach { f ->
                        if (f.name.startsWith(".boot-") && f.name.endsWith(".json")) {
                            runCatching { f.delete() }
                        }
                    }
                    val fd = Os.open(
                        secretHostFile.absolutePath,
                        OsConstants.O_CREAT or OsConstants.O_WRONLY or OsConstants.O_TRUNC,
                        0x180 // 0600
                    )
                    try {
                        val payload = JSONObject()
                            .put("token", bridgeToken)
                            .put("phoneToken", phoneDaemon.bearerToken)
                            .toString()
                            .toByteArray(Charsets.UTF_8)
                        Os.write(fd, payload, 0, payload.size)
                    } finally {
                        Os.close(fd)
                    }
                    true
                }.getOrDefault(false)
                if (wroteSecretsFile) {
                    put("GBRIDGE_SECRETS_FILE", "/run/grassbag/$secretFileName")
                } else {
                    put("GBRIDGE_TOKEN", bridgeToken)
                    put("GBRIDGE_PHONE_TOKEN", phoneDaemon.bearerToken)
                }
            }
            put("DROID_BRIDGE_SOCKET", "/run/grassbag/droid.sock")
            put("DROID_BRIDGE_TOKEN", droidDaemon.bearerToken)
        }
        return pb to executorTag
    }

    private fun startEngineSync(): Map<String, Any?> {
        var myStartEpoch = stopEpoch.get()
        // Coalesce concurrent startup attempts atomically, but NEVER coalesce onto an aborted
        // startup whose epoch was already superseded by stopEngineSync()!
        while (true) {
            var existingEpoch = -1
            val waitLatch: CountDownLatch? = synchronized(engineLock) {
                if (isEngineAlive() && engineState == "running") {
                    return mapOf("ok" to true, "alreadyRunning" to true, "status" to getStatus())
                }
                val existingLatch = activeStartupLatch
                if (existingLatch != null) {
                    existingEpoch = activeStartupEpoch
                    existingLatch
                } else {
                    myStartEpoch = stopEpoch.get()
                    activeStartupEpoch = myStartEpoch
                    activeStartupLatch = CountDownLatch(1)
                    engineState = "starting"
                    lastEngineError = null
                    null
                }
            }
            if (waitLatch == null) break
            runCatching { waitLatch.await(360, TimeUnit.SECONDS) }
            val currentStopEpoch = stopEpoch.get()
            if (currentStopEpoch != existingEpoch) {
                // Previous startup was cancelled by an earlier stopEngineSync(); if our own caller
                // hasn't been cancelled since entry, loop and initiate a fresh startup cleanly!
                if (currentStopEpoch == myStartEpoch) {
                    continue
                }
                return mapOf("ok" to false, "error" to "engine_stopped", "status" to getStatus())
            }
            val ok = isEngineAlive() && engineState == "running"
            return mapOf(
                "ok" to ok,
                "alreadyRunning" to ok,
                "error" to (if (ok) null else lastEngineError),
                "status" to getStatus()
            )
        }

        try {
            val bootStartMs = SystemClock.elapsedRealtime()
            // Re-ensure local UDS daemons concurrently on background threads so they overlap
            // metadata/extraction/overlay/etc checks before DSH spawns!
            val daemonsLatch = CountDownLatch(2)
            worker.execute {
                try {
                    runCatching { phoneDaemon.start() }
                } finally {
                    daemonsLatch.countDown()
                }
            }
            worker.execute {
                try {
                    runCatching { droidDaemon.start() }
                } finally {
                    daemonsLatch.countDown()
                }
            }

            val st = readMeta()
            val activeSlot = st.optString("activeSlot", "slot-a")
            if (!isContainerExtracted() || !isSlotExtracted(activeSlot)) {
                synchronized(engineLock) {
                    if (engineState == "starting") engineState = "stopped"
                }
                emit("engine_state", mapOf("state" to "stopped"))
                return mapOf("ok" to false, "error" to "runtime_not_initialized", "status" to getStatus())
            }

            // Adopt an already-healthy local DSH instance via fast UDS probe (adaptive millisecond retry on 503
            // reloading / brief GC pause). NEVER delete a live `bridge.sock` while `recordedPid` is
            // still alive without first killing `recordedPid` — otherwise `:13080` wedges on EADDRINUSE!
            val adoptStartMs = SystemClock.elapsedRealtime()
            val hadPriorRuntimeMarkers = pidFile.exists() || bridgeSocket.exists()
            var adoptedPid: Int? = null
            val existingCaps = if (hadPriorRuntimeMarkers) {
                val recordedPid = runCatching {
                    if (pidFile.isFile) pidFile.readText().trim().toIntOrNull() else null
                }.getOrNull()
                if (recordedPid != null && !isValidEnginePid(recordedPid)) {
                    runCatching { pidFile.delete() }
                    runCatching { if (bridgeSocket.exists()) bridgeSocket.delete() }
                    null
                } else if (bridgeSocket.exists()) {
                    var udsProbe = probeUdsCapabilitiesWithStatus(timeoutMs = 900)
                    if (udsProbe.first == null && (udsProbe.second == 503 || recordedPid != null)) {
                        for (retryIdx in 0 until 4) {
                            runCatching { Thread.sleep(adaptiveProbeBackoffMs(retryIdx)) }
                            udsProbe = probeUdsCapabilitiesWithStatus(timeoutMs = 1200)
                            if (udsProbe.first != null) break
                        }
                    }
                    val udsCaps = udsProbe.first
                    if (udsCaps != null) {
                        adoptedPid = recordedPid
                        udsCaps
                    } else if (recordedPid != null) {
                        // Living recorded PID failed UDS adoption (deadlocked / 401 token mismatch / broken socket):
                        // terminate it cleanly BEFORE deleting `bridge.sock` so `:13080` is guaranteed free!
                        appendLog("[runtime] stale/unresponsive recorded engine pid=$recordedPid (udsStatus=${udsProbe.second}); terminating before respawn")
                        killRecordedEnginePid()
                        runCatching { bridgeSocket.delete() }
                        null
                    } else {
                        runCatching { bridgeSocket.delete() }
                        null
                    }
                } else if (recordedPid != null) {
                    val tcpCaps = probeLocalCapabilities()
                    if (tcpCaps != null) {
                        adoptedPid = recordedPid
                        tcpCaps
                    } else {
                        appendLog("[runtime] unresponsive recorded engine pid=$recordedPid without bridge.sock; terminating before respawn")
                        killRecordedEnginePid()
                        null
                    }
                } else {
                    null
                }
            } else {
                null
            }
            if (existingCaps != null) {
                if (hasPendingFastOverlayUpdate(activeSlot)) {
                    appendLog("[runtime] APK overlays updated; restarting previously running DSH to apply updates...")
                    stopEngineSync(keepForegroundService = true, emitStoppedEvent = false, cancelStartup = false)
                    synchronized(engineLock) {
                        engineState = "starting"
                        lastEngineError = null
                    }
                } else {
                    synchronized(engineLock) {
                        adoptedRunning = true
                        activeExecutorUsed = activeExecutorUsed ?: effectiveExecutorMode()
                        lastCapabilitiesDshVersion = existingCaps.optString("dshVersion", "0.2.2-rc.5")
                        lastEngineEndpointsCount = existingCaps.optInt("endpointsCount", 0)
                        engineState = "running"
                        lastEngineError = null
                    }
                    keepFgsAcrossStop.set(false)
                    adoptedPid?.let { startAdoptedPidMonitor(it) }
                    fgsExecutor.execute {
                        if (stopEpoch.get() == myStartEpoch && isEngineAlive()) {
                            runCatching {
                                GrassBagEngineService.startOrUpdate(
                                    ctx,
                                    "GrassBag 本机引擎运行中",
                                    formatIdleEngineBannerDetail(lastCapabilitiesDshVersion),
                                    releaseWakeLock = true
                                )
                            }
                        }
                    }
                    appendLog("[runtime] adopted existing healthy DSH on :$LOCAL_DSH_PORT (version=$lastCapabilitiesDshVersion)")
                    worker.execute {
                        runCatching { ensureContainerAdbOverlaySync() }
                        runCatching { ensureContainerAgentCliOverlaySync() }
                    }
                    emit("engine_ready", currentEngineReadyEvent() + ("capabilities" to existingCaps.toString()))
                    return mapOf("ok" to true, "alreadyRunning" to true, "capabilities" to existingCaps.toString(), "status" to getStatus())
                }
            }

            // Fast ~20ms atomic sync if APK shipped updated shims or dsh-gbridge.
            if (stopEpoch.get() != myStartEpoch) {
                appendLog("[runtime] startup cancelled before overlay sync")
                return mapOf("ok" to false, "error" to "engine_stopped", "status" to getStatus())
            }
            val overlayStartMs = SystemClock.elapsedRealtime()
            val adoptionMs = overlayStartMs - adoptStartMs
            if (hadPriorRuntimeMarkers) {
                logBootTiming("adoption_probe", adoptionMs, overlayStartMs - bootStartMs)
            }
            if (hasPendingFastOverlayUpdate(activeSlot)) {
                runCatching { syncFastOverlaysIfNeeded(activeSlot) }.onFailure { err ->
                    Log.w(TAG, "syncFastOverlaysIfNeeded failed: ${err.message}", err)
                    appendLog("[runtime] WARN: fast overlay sync failed: ${err.message}")
                }
            }
            runCatching { ensureAndroidCordisPatchForCurrentMode(activeSlot) }
            val afterOverlayMs = SystemClock.elapsedRealtime()
            logBootTiming("overlay_and_patch", afterOverlayMs - overlayStartMs, afterOverlayMs - bootStartMs)

            val nativeLibDir = File(ctx.applicationInfo.nativeLibraryDir)
            val hasTawc = File(nativeLibDir, "libtawcroot.so").exists()
            val hasProot = File(nativeLibDir, "libproot.so").exists()
            if (!hasTawc && !hasProot) {
                val errMsg = "neither libtawcroot.so nor libproot.so found in ${nativeLibDir.absolutePath}"
                synchronized(engineLock) {
                    engineState = "error"
                    lastEngineError = errMsg
                }
                emit("engine_state", mapOf("state" to "error", "error" to errMsg))
                return mapOf("ok" to false, "error" to errMsg, "status" to getStatus())
            }

            if (stopEpoch.get() != myStartEpoch) {
                appendLog("[runtime] startup cancelled by stop request before launching FGS")
                return mapOf("ok" to false, "error" to "engine_stopped", "status" to getStatus())
            }

            // Keep Android 12-16 cached-app freezer & Doze from stalling cold V8 boot,
            // serialized on `fgsExecutor` so startup/ready FGS updates can NEVER reorder or outlive stop!
            fgsExecutor.execute {
                if (stopEpoch.get() == myStartEpoch && engineState == "starting") {
                    runCatching {
                        GrassBagEngineService.startOrUpdate(
                            ctx,
                            "GrassBag 正在启动本机引擎…",
                            "正在启动 DSH，完成后自动保活",
                            wakeLockMs = 180_000L
                        )
                    }
                }
            }

            val etcStartMs = SystemClock.elapsedRealtime()
            updateRelativeSymlink(File(containersRoot, "current"), ubuntuRoot.name)
            updateRelativeSymlink(File(slotsRoot, "current"), activeSlot)
            if (!etcPrepared) {
                ensureContainerEtcFiles(force = false)
            } else if (!File(ubuntuRoot, "etc/resolv.conf").isFile) {
                refreshContainerDns()
            }
            // Wait briefly for concurrent UDS daemons (phoneDaemon + droidDaemon) before spawning DSH.
            runCatching { daemonsLatch.await(1500, TimeUnit.MILLISECONDS) }
            val afterEtcMs = SystemClock.elapsedRealtime()
            logBootTiming("etc_dns_and_daemons", afterEtcMs - etcStartMs, afterEtcMs - bootStartMs)

            // Try fast path first (`tawcroot`), automatically falling back to `proot` (seccomp) -> `proot-legacy` if needed.
            val freshMeta = readMeta()
            val wantTawcFirst = hasTawc && effectiveExecutorMode(freshMeta) == "tawcroot"
            val skipProotSeccomp =
                freshMeta.optString("prootSeccompUnsupportedFingerprint", "") == Build.FINGERPRINT
            val attempts = mutableListOf<Pair<Boolean, Boolean>>() // (forceProot, disableProotSeccomp)
            if (wantTawcFirst) {
                attempts.add(false to false)
            }
            if (hasProot) {
                if (!skipProotSeccomp) {
                    attempts.add(true to false)
                }
                attempts.add(true to true)
            }

            val attemptErrors = mutableListOf<String>()
            var lastAttemptErr: String? = null
            var tawcTimedOutNoOutput = false
            var prootSeccompTimedOutNoOutput = false
            for ((idx, attempt) in attempts.withIndex()) {
                if (stopEpoch.get() != myStartEpoch) {
                    appendLog("[runtime] startup cancelled by stop request before attempt #${idx + 1}")
                    if (!ownsForegroundService() && !keepFgsAcrossStop.get()) {
                        GrassBagEngineService.stop(ctx)
                    }
                    return mapOf("ok" to false, "error" to "engine_stopped", "status" to getStatus())
                }
                val (forceProot, disableSeccomp) = attempt
                if (idx > 0) {
                    // Renew WakeLock per fallback attempt so slower PRoot cold boots stay unthrottled!
                    GrassBagEngineService.startOrUpdate(
                        ctx,
                        "GrassBag 正在切换兼容模式启动引擎…",
                        "兼容执行器加载中，完成后自动保活",
                        wakeLockMs = 180_000L
                    )
                }
                val res = launchAndWaitForEngine(
                    activeSlot = activeSlot,
                    forceProot = forceProot,
                    disableProotSeccomp = disableSeccomp,
                    startEpoch = myStartEpoch,
                    needsOrphanSweep = hadPriorRuntimeMarkers || idx > 0,
                    bootStartMs = bootStartMs
                )
                if (res["ok"] == true) {
                    // If tawcroot or proot (seccomp) hung silently while a fallback succeeded,
                    // remember fallback for this OS fingerprint so subsequent launches skip the hang!
                    if (forceProot && tawcTimedOutNoOutput) {
                        runCatching {
                            updateMeta { it.put("tawcUnsupportedFingerprint", Build.FINGERPRINT) }
                        }
                        appendLog("[runtime] cached proot fallback for fingerprint after silent tawcroot hang")
                    }
                    if (forceProot && disableSeccomp && prootSeccompTimedOutNoOutput) {
                        runCatching {
                            updateMeta { it.put("prootSeccompUnsupportedFingerprint", Build.FINGERPRINT) }
                        }
                        appendLog("[runtime] cached proot-legacy (NO_SECCOMP) fallback for fingerprint after silent proot seccomp hang")
                    }
                    return res
                }
                if (stopEpoch.get() != myStartEpoch) {
                    appendLog("[runtime] startup aborted by stop request")
                    if (!ownsForegroundService() && !keepFgsAcrossStop.get()) {
                        GrassBagEngineService.stop(ctx)
                    }
                    return mapOf("ok" to false, "error" to "engine_stopped", "status" to getStatus())
                }
                lastAttemptErr = res["error"]?.toString()
                if (!lastAttemptErr.isNullOrBlank()) {
                    attemptErrors.add("#${idx + 1}: $lastAttemptErr")
                }
                // Cache tawcroot fallback on kernel/seccomp/loader/signal crash codes (60..79, 86/88/89/91/92/94/95,
                // SIGILL=132, SIGABRT=134, SIGBUS=135, SIGSEGV=139, SIGSYS=159); never on transient rootfs/bind errors (90/93).
                var skipFurtherFallback = false
                if (!forceProot && lastAttemptErr != null) {
                    val isHardTawcCrash = Regex("""code (6\d|7\d|86|88|89|91|92|94|95|132|134|135|139|159)\b""")
                        .containsMatchIn(lastAttemptErr)
                    if (isHardTawcCrash) {
                        runCatching {
                            updateMeta { it.put("tawcUnsupportedFingerprint", Build.FINGERPRINT) }
                        }
                    } else if (res["timedOutNoOutput"] == true) {
                        tawcTimedOutNoOutput = true
                    } else if (res["reachedUserland"] == true && res["timedOut"] != true) {
                        // tawcroot successfully entered Node/JS userland and exited with an application-level
                        // error (e.g. invalid config or EADDRINUSE) — retrying under slower PRoot won't fix it.
                        skipFurtherFallback = true
                        appendLog("[runtime] tawcroot reached Node/JS userland before exiting; skipping redundant proot fallback")
                    }
                } else if (forceProot && !disableSeccomp && res["timedOutNoOutput"] == true) {
                    prootSeccompTimedOutNoOutput = true
                }
                // Clean up failed/timed-out attempt; keep FGS & keep engineState="starting" while falling back!
                val hasMoreAttempts = !skipFurtherFallback && idx + 1 < attempts.size
                stopEngineSync(
                    keepForegroundService = hasMoreAttempts,
                    emitStoppedEvent = false,
                    cancelStartup = false,
                    nextState = if (hasMoreAttempts) "starting" else "stopped"
                )
                if (skipFurtherFallback) {
                    break
                }
                if (hasMoreAttempts) {
                    appendLog("[runtime] startup attempt #${idx + 1} failed ($lastAttemptErr); retrying with fallback executor...")
                }
            }

            val combinedErr = if (attemptErrors.size > 1) {
                attemptErrors.joinToString(" || ")
            } else {
                lastAttemptErr ?: "DSH startup failed"
            }
            synchronized(engineLock) {
                engineState = "error"
                lastEngineError = combinedErr
            }
            keepFgsAcrossStop.set(false)
            if (!ownsForegroundService()) {
                GrassBagEngineService.stop(ctx)
            }
            emit("engine_state", mapOf("state" to "error", "error" to lastEngineError))
            return mapOf("ok" to false, "error" to lastEngineError, "status" to getStatus())
        } catch (t: Throwable) {
            val errMsg = t.message ?: t.javaClass.simpleName
            Log.e(TAG, "startEngineSync crashed: $errMsg", t)
            appendLog("[runtime] ERROR: startEngineSync exception: $errMsg")
            synchronized(engineLock) {
                engineState = "error"
                lastEngineError = errMsg
            }
            keepFgsAcrossStop.set(false)
            if (!ownsForegroundService()) {
                GrassBagEngineService.stop(ctx)
            }
            emit("engine_state", mapOf("state" to "error", "error" to errMsg))
            return mapOf("ok" to false, "error" to errMsg, "status" to getStatus())
        } finally {
            keepFgsAcrossStop.set(false)
            synchronized(engineLock) {
                if (engineState == "starting") {
                    engineState = if (lastEngineError != null) "error" else "stopped"
                }
                activeStartupEpoch = -1
                activeStartupLatch?.countDown()
                activeStartupLatch = null
            }
        }
    }

    /**
     * Dynamically sizes V8 old-space & semi-space limits for the local Android Node 24 container
     * based on physical device RAM so long chats trigger incremental GC well before V8 balloons
     * to 1.5-4 GB and trips Android kswapd / LMKD freezes or SoC thermal runaway.
     */
    private fun computeNodeHeapLimitsMb(): Pair<Int, Int> {
        val totalMemGb = runCatching {
            val am = ctx.getSystemService(Context.ACTIVITY_SERVICE) as? ActivityManager
            val mi = ActivityManager.MemoryInfo()
            am?.getMemoryInfo(mi)
            mi.totalMem / (1024.0 * 1024.0 * 1024.0)
        }.getOrDefault(6.0)
        return when {
            totalMemGb <= 4.5 -> 256 to 4
            totalMemGb <= 6.5 -> 384 to 6
            totalMemGb <= 8.5 -> 512 to 8
            else -> 640 to 8
        }
    }

    private fun launchAndWaitForEngine(
        activeSlot: String,
        forceProot: Boolean,
        disableProotSeccomp: Boolean,
        startEpoch: Int,
        needsOrphanSweep: Boolean = true,
        bootStartMs: Long = SystemClock.elapsedRealtime()
    ): Map<String, Any?> {
        val t0 = SystemClock.elapsedRealtime()
        val proc: Process
        val executorTag: String
        val sawAnyStdout = AtomicBoolean(false)
        val sawUserlandOutput = AtomicBoolean(false)
        val udsEndpointsReady = AtomicBoolean(false)
        val dshWebUrlAtMs = AtomicLong(0L)
        val stdoutDrainedLatch = CountDownLatch(1)
        val compileCacheEmpty = isCompileCacheEmpty(File(homeDir, ".cache/node-compile-cache"))
        synchronized(engineLock) {
            if (stopEpoch.get() != startEpoch) {
                return mapOf("ok" to false, "error" to "engine_stopped", "status" to getStatus())
            }
            // Always kill any lingering recorded engine PID BEFORE removing `pidFile` / `bridge.sock`
            // so a surviving orphan can NEVER hold `:13080` and trigger permanent EADDRINUSE!
            // On a clean cold boot with no pidFile/socket and port 13080 free, skip the costly full `/proc` scan.
            val sweepStartMs = SystemClock.elapsedRealtime()
            val hadPidFile = pidFile.exists()
            killRecordedEnginePid()
            val shouldSweepProc = needsOrphanSweep || hadPidFile || bridgeSocket.exists() || isLocalDshPortOccupied()
            if (shouldSweepProc) {
                sweepOrphanedEngineProcesses()
            }
            val afterSweepMs = SystemClock.elapsedRealtime()
            logBootTiming(
                "orphan_sweep",
                afterSweepMs - sweepStartMs,
                afterSweepMs - bootStartMs,
                "scanned=$shouldSweepProc"
            )
            runCatching { if (bridgeSocket.exists()) bridgeSocket.delete() }
            runCatching { if (pidFile.exists()) pidFile.delete() }
            engineState = "starting"
            adoptedRunning = false
            dshWebUrl = null
            lastEngineError = null
            emit("engine_state", mapOf("state" to "starting"))

            val resolvedSlotName = if (activeSlot == "slot-b") "slot-b" else "slot-a"
            val patchFileName = cordisPatchFileName(localWebUiEnabled)
            val (nodeOldSpaceMb, nodeSemiSpaceMb) = computeNodeHeapLimitsMb()
            val (pb, tag) = buildProotProcess(
                listOf(
                    "/usr/local/bin/node",
                    "--no-warnings",
                    "--max-old-space-size=$nodeOldSpaceMb",
                    "--max-semi-space-size=$nodeSemiSpaceMb",
                    "--v8-pool-size=2",
                    "--import=/opt/shims/android-shim.mjs",
                    "/opt/dsh-slots/$resolvedSlotName/node_modules/@deepseek-ai/dsh/lib/bin.js",
                    "web",
                    "--patch", "/opt/dsh-slots/$resolvedSlotName/dsh-gbridge/$patchFileName",
                    "--",
                    "--no-open",
                    "--host", "127.0.0.1",
                    "--port", "$LOCAL_DSH_PORT"
                ),
                "/root/workspace",
                includeBridgeSecrets = true,
                forceProot = forceProot,
                disableProotSeccomp = disableProotSeccomp,
                compileCacheEmpty = compileCacheEmpty
            )
            executorTag = tag
            activeExecutorUsed = tag
            appendLog("[runtime] starting REAL DSH engine via $tag (slot=$activeSlot port=$LOCAL_DSH_PORT heap=${nodeOldSpaceMb}MB/${nodeSemiSpaceMb}MB)...")

            proc = try {
                spawnProcess(pb)
            } catch (e: Throwable) {
                engineState = "error"
                lastEngineError = "failed to spawn $tag: ${e.message}"
                appendLog("[runtime] ERROR: $lastEngineError")
                return mapOf("ok" to false, "error" to lastEngineError, "status" to getStatus())
            }
            dshProcess = proc
            // Run one-time legacy attachment symlink repair off the startup critical path
            // AFTER spawning DSH so cold start spends 0ms walking `~/.dsh/attachments/v1`.
            if (attachmentSymlinkSweepScheduled.compareAndSet(false, true)) {
                worker.execute {
                    runCatching {
                        val m = readMeta()
                        if (!m.optBoolean("attachmentSymlinksRepairedV1", false)) {
                            repairBrokenAttachmentSymlinks()
                            updateMeta { it.put("attachmentSymlinksRepairedV1", true) }
                        }
                    }
                }
            }

            // 1) Stdout/stderr log drainer (decoupled from process exit so a grandchild inheriting fd 1/2
            //    can NEVER freeze crash detection or auto-recovery!)
            worker.execute {
                try {
                    runCatching {
                        BufferedReader(InputStreamReader(proc.inputStream, Charsets.UTF_8)).use { br ->
                            while (true) {
                                val line = br.readLine() ?: break
                                sawAnyStdout.set(true)
                                if (!sawUserlandOutput.get() &&
                                    (line.contains("dsh web:") ||
                                        line.contains("?token=") ||
                                        line.contains("gbridge") ||
                                        line.contains("cordis") ||
                                        line.contains("UDS listener") ||
                                        line.contains("EADDRINUSE") ||
                                        line.contains("SyntaxError:") ||
                                        line.contains("TypeError:") ||
                                        line.contains("ReferenceError:") ||
                                        line.contains("Error:") ||
                                        line.contains("node:internal"))
                                ) {
                                    sawUserlandOutput.set(true)
                                }
                                var wake = false
                                DSH_WEB_URL_REGEX.find(line)?.value?.let { foundUrl ->
                                    dshWebUrl = foundUrl
                                    dshWebUrlAtMs.compareAndSet(0L, SystemClock.elapsedRealtime())
                                    emit("engine_web_url", mapOf("dshWebUrl" to foundUrl))
                                    wake = true
                                }
                                if (line.contains("[gbridge] UDS endpoints ready")) {
                                    udsEndpointsReady.set(true)
                                    wake = true
                                } else if (line.contains("UDS listener ready") || line.contains("gbridge")) {
                                    wake = true
                                }
                                appendLog("[dsh] ${if (line.length > 4096) line.take(4096) + "…" else line}")
                                if (wake) {
                                    synchronized(readinessSignal) { readinessSignal.notifyAll() }
                                }
                            }
                        }
                    }
                } finally {
                    stdoutDrainedLatch.countDown()
                }
            }

            // 2) Dedicated process-exit monitor (triggers immediately on `proc.waitFor()` regardless of stdio EOF!)
            worker.execute {
                val code = runCatching { proc.waitFor() }.getOrDefault(-1)
                // Give stdout reader a brief 250ms grace to flush final stderr lines, then close pipe if a grandchild held it open.
                if (!runCatching { stdoutDrainedLatch.await(250, TimeUnit.MILLISECONDS) }.getOrDefault(true)) {
                    runCatching { proc.inputStream.close() }
                }
                appendLog("[runtime] DSH process ($tag) exited with code $code")
                synchronized(readinessSignal) { readinessSignal.notifyAll() }
                var shouldDismissOverlay = false
                synchronized(engineLock) {
                    if (dshProcess === proc) {
                        SafetyGate.endTurn()
                        GrassBagEngineService.clearNativeActiveWork()
                        shouldDismissOverlay = true
                        dshProcess = null
                        runCatching { if (bridgeSocket.exists()) bridgeSocket.delete() }
                        runCatching { if (pidFile.exists()) pidFile.delete() }
                        // During "starting", startEngineSync() owns fallback retries (tawcroot -> proot) and final
                        // error reporting; preserve the stderr tail so crash diagnostics are never discarded!
                        val tail = getEngineLogs().takeLast(6).joinToString(" | ")
                        val formattedErr = if (tail.isNotEmpty()) "DSH ($tag) exited with code $code: $tail" else "DSH ($tag) exited with code $code"
                        if (engineState == "starting") {
                            lastEngineError = formattedErr
                        } else if (engineState != "stopped") {
                            // If `tawcroot` crashed post-boot with a hard kernel/seccomp signal (SIGILL/SIGABRT/SIGBUS/SIGSEGV/SIGSYS),
                            // cache PRoot fallback before auto-recovery so we don't loop crashing in tawcroot!
                            if (tag == "tawcroot" && code in setOf(132, 134, 135, 139, 159)) {
                                runCatching {
                                    updateMeta { it.put("tawcUnsupportedFingerprint", Build.FINGERPRINT) }
                                }
                                appendLog("[runtime] cached proot fallback after post-boot tawcroot hard signal ($code)")
                            }
                            val canAutoRecover = stopEpoch.get() == startEpoch &&
                                !bootstrapRunning.get() &&
                                !upgradeInProgress.get() &&
                                tryReserveAutoRestartSlot()
                            if (canAutoRecover) {
                                autoRecoverPending.set(true)
                                engineState = "starting"
                                lastEngineError = null
                                appendLog("[runtime] unexpected DSH exit (code=$code); keeping FGS alive and auto-recovering...")
                                fgsExecutor.execute {
                                    if (stopEpoch.get() == startEpoch) {
                                        runCatching {
                                            GrassBagEngineService.startOrUpdate(
                                                ctx,
                                                "GrassBag 正在自动恢复本机引擎…",
                                                "检测到后台进程中断，正在自动重启 DSH 核心",
                                                wakeLockMs = 180_000L,
                                                holdWifiLock = true
                                            )
                                        }
                                    }
                                }
                                emit("engine_state", mapOf("state" to "starting", "exitCode" to code, "recovering" to true))
                                val backoffMs = nextAutoRestartBackoffMs()
                                worker.execute {
                                    try {
                                        runCatching { Thread.sleep(backoffMs) }
                                        if (stopEpoch.get() == startEpoch && !bootstrapRunning.get() && !upgradeInProgress.get()) {
                                            startEngineSync()
                                        } else {
                                            synchronized(engineLock) {
                                                if (engineState == "starting" && activeStartupLatch == null && !isEngineAlive()) {
                                                    engineState = "stopped"
                                                    emit("engine_state", mapOf("state" to "stopped"))
                                                }
                                            }
                                        }
                                    } finally {
                                        autoRecoverPending.set(false)
                                    }
                                }
                            } else {
                                engineState = "error"
                                lastEngineError = formattedErr
                                if (!ownsForegroundService() && !keepFgsAcrossStop.get()) {
                                    GrassBagEngineService.stop(ctx)
                                }
                                emit("engine_state", mapOf("state" to engineState, "exitCode" to code, "error" to lastEngineError))
                            }
                        }
                    }
                }
                if (shouldDismissOverlay) {
                    PhoneOverlayController.peekInstance()?.dismissAll()
                }
            }
        }

        // Executor-aware monotonic startup budget: allow 75s on cold V8 compile-cache miss for tawcroot,
        // 60s on warm tawcroot, and 120s for slower PRoot on older phones.
        val timeoutMs = when {
            forceProot -> 120_000L
            compileCacheEmpty -> 75_000L
            else -> 60_000L
        }
        val deadline = t0 + timeoutMs
        var consecutive401AfterWebUrl = 0
        var lastBlindTcpProbeAt = 0L
        var blindTcpProbeAttempt = 0
        var pollAttempt = 0
        var firstCapsAtMs = 0L
        logBootTiming("spawn_ready_wait", SystemClock.elapsedRealtime() - t0, SystemClock.elapsedRealtime() - bootStartMs, "executor=$executorTag")
        while (SystemClock.elapsedRealtime() < deadline) {
            if (stopEpoch.get() != startEpoch) {
                return mapOf("ok" to false, "error" to "engine_stopped", "status" to getStatus())
            }
            if (!isEngineAlive()) {
                runCatching { proc.waitFor(500, java.util.concurrent.TimeUnit.MILLISECONDS) }
                // Wait briefly for stdout/stderr reader to drain final crash lines before capturing tail logs!
                runCatching { stdoutDrainedLatch.await(300, TimeUnit.MILLISECONDS) }
                val exitCode = runCatching { proc.exitValue() }.getOrNull()
                val tail = getEngineLogs().takeLast(6).joinToString(" | ")
                lastEngineError = lastEngineError ?: (
                    if (exitCode != null) "DSH ($executorTag) exited with code $exitCode: $tail"
                    else "DSH ($executorTag) exited early: $tail"
                )
                return mapOf(
                    "ok" to false,
                    "error" to lastEngineError,
                    "reachedUserland" to (sawUserlandOutput.get() || dshWebUrl != null),
                    "timedOut" to false,
                    "status" to getStatus()
                )
            }
            val nowMs = SystemClock.elapsedRealtime()
            val elapsed = nowMs - t0
            val udsExists = bridgeSocket.exists()
            var probe: Pair<JSONObject?, Int> = null to -1
            var readyViaUds = false
            if (udsExists) {
                probe = probeUdsCapabilitiesWithStatus()
                if (probe.first != null) {
                    readyViaUds = true
                }
            }
            // Only fire fallback TCP HTTP probe if UDS still hasn't responded 3.5s after `dshWebUrl`
            // or after 6s total (avoids cold HttpURLConnection/OkHttp classload on normal UDS boots!).
            val webUrlAgeMs = dshWebUrlAtMs.get().let { if (it > 0L) nowMs - it else 0L }
            val tcpRetryGapMs = adaptiveProbeBackoffMs(blindTcpProbeAttempt + 3) // 100 -> 150 -> 200 -> 275 -> 350ms
            if (probe.first == null &&
                ((webUrlAgeMs >= 3500L || elapsed >= 6000L) && nowMs - lastBlindTcpProbeAt >= tcpRetryGapMs)
            ) {
                lastBlindTcpProbeAt = nowMs
                blindTcpProbeAttempt++
                probe = probeLocalCapabilitiesWithStatus()
            }
            val caps = probe.first
            if (probe.second == 401 && dshWebUrl != null) {
                consecutive401AfterWebUrl++
                if (consecutive401AfterWebUrl == 1 || consecutive401AfterWebUrl == 10) {
                    appendLog("[runtime] WARN: capabilities probe returned HTTP 401 after dshWebUrl appeared (token mismatch / legacy plugin)")
                }
            }
            if (caps != null) {
                if (firstCapsAtMs == 0L) {
                    firstCapsAtMs = nowMs
                    logBootTiming("first_caps", nowMs - t0, nowMs - bootStartMs, "via_uds=$readyViaUds")
                }
                val readyForClients = isCapabilitiesEngineReady(caps, firstCapsAtMs, nowMs)
                if (!readyForClients) {
                    synchronized(readinessSignal) {
                        runCatching { readinessSignal.wait(15L) }
                    }
                    continue
                }
                if (!readyViaUds && !bridgeSocket.exists()) {
                    // Brief adaptive grace (up to 75ms) only if TCP responded before bridge.sock appeared.
                    for (i in 0 until 3) {
                        if (bridgeSocket.exists()) break
                        runCatching { Thread.sleep(if (i == 0) 15L else if (i == 1) 25L else 35L) }
                    }
                }
                if (bridgeSocket.exists()) {
                    runCatching { Os.chmod(bridgeSocket.absolutePath, 0x180) }
                }
                val stillValid = synchronized(engineLock) {
                    if (dshProcess === proc && engineState == "starting") {
                        lastCapabilitiesDshVersion = caps.optString("dshVersion", "0.2.2-rc.5")
                        engineState = "running"
                        lastEngineError = null
                        true
                    } else {
                        false
                    }
                }
                if (!stillValid) {
                    return mapOf("ok" to false, "error" to "engine_stopped_during_startup", "status" to getStatus())
                }
                val bootMs = SystemClock.elapsedRealtime() - t0
                val totalBootMs = SystemClock.elapsedRealtime() - bootStartMs
                val endpointsCount = caps.optInt("endpointsCount", 0)
                lastEngineBootMs = bootMs
                lastEngineEndpointsCount = endpointsCount
                keepFgsAcrossStop.set(false)
                logBootTiming("ready", bootMs, totalBootMs, "executor=$executorTag via_uds=$readyViaUds endpoints=$endpointsCount")
                appendLog("[runtime] DSH READY in ${bootMs}ms! executor=$executorTag version=$lastCapabilitiesDshVersion endpoints=$endpointsCount uds=${bridgeSocket.exists()} readyViaUds=$readyViaUds webUrl=${dshWebUrl != null} slim=${!localWebUiEnabled} port=$LOCAL_DSH_PORT")
                // Emit `engine_ready` BEFORE FGS notification Binder IPCs so Flutter starts `/bootstrap`
                // and WS immediately with zero NotificationManager wait!
                emit("engine_ready", currentEngineReadyEvent() + ("capabilities" to caps.toString()))
                val readyVersion = lastCapabilitiesDshVersion
                fgsExecutor.execute {
                    if (stopEpoch.get() == startEpoch && isEngineAlive() && engineState == "running") {
                        runCatching {
                            GrassBagEngineService.startOrUpdate(
                                ctx,
                                "GrassBag 本机引擎运行中",
                                formatIdleEngineBannerDetail(readyVersion),
                                releaseWakeLock = activeToolkitInstalls.get() <= 0 && !GrassBagEngineService.hasNativeActiveWork()
                            )
                        }
                    }
                }
                return mapOf("ok" to true, "bootMs" to bootMs, "executorMode" to executorTag, "capabilities" to caps.toString(), "status" to getStatus())
            }
            val waitMs = when {
                udsEndpointsReady.get() || udsExists -> 15L
                dshWebUrl != null -> 25L
                pollAttempt < 4 -> adaptiveProbeBackoffMs(pollAttempt)
                elapsed < 4_000L -> 50L
                else -> 75L
            }
            pollAttempt++
            synchronized(readinessSignal) {
                runCatching { readinessSignal.wait(waitMs) }
            }
        }

        val tail = getEngineLogs().takeLast(6).joinToString(" | ")
        lastEngineError = "DSH ($executorTag) startup timed out (${timeoutMs / 1000}s): $tail"
        appendLog("[runtime] TIMEOUT: $lastEngineError")
        return mapOf(
            "ok" to false,
            "error" to lastEngineError,
            "timedOut" to true,
            "timedOutNoOutput" to (!sawAnyStdout.get() && dshWebUrl == null && !bridgeSocket.exists()),
            "reachedUserland" to (sawUserlandOutput.get() || dshWebUrl != null),
            "status" to getStatus()
        )
    }

    private fun isCapabilitiesEngineReady(
        caps: JSONObject,
        firstCapsAtMs: Long,
        nowMs: Long
    ): Boolean {
        val domains = caps.optJSONObject("domains")
        val chatOk = domains?.optJSONObject("chat")?.optBoolean("ok", false) == true
        val settingsFeatures = domains?.optJSONObject("settings")?.optJSONArray("features")
        var hasModels = false
        if (settingsFeatures != null) {
            for (i in 0 until settingsFeatures.length()) {
                if (settingsFeatures.optString(i) == "models") {
                    hasModels = true
                    break
                }
            }
        }
        val endpointsCount = caps.optInt("endpointsCount", 0)
        val peerReady = !caps.has("peerReady") || caps.optBoolean("peerReady", true)
        // Wait briefly for BOTH `session-controller` / `llm` endpoints AND `connection` owner Peer
        // to mount (`BrowserAuth.create()` finishes asynchronously after `typertGateway`), so early
        // UDS `/bootstrap` RPCs never hit `assertPeerLive(undefined)` — with a 4s cap for custom profiles.
        if (peerReady && chatOk && (hasModels || endpointsCount >= 20)) return true
        return firstCapsAtMs > 0L && (nowMs - firstCapsAtMs) >= 4_000L
    }

    private fun probeLocalCapabilities(): JSONObject? {
        if (bridgeSocket.exists()) {
            probeUdsCapabilitiesWithStatus().first?.let { return it }
        }
        return probeLocalCapabilitiesWithStatus().first
    }

    private fun decodeHttpChunkedBytes(bodyBytes: ByteArray): ByteArray {
        val out = ByteArrayOutputStream(bodyBytes.size)
        var pos = 0
        while (pos < bodyBytes.size) {
            var lineEnd = -1
            var i = pos
            while (i + 1 < bodyBytes.size) {
                if (bodyBytes[i] == '\r'.code.toByte() && bodyBytes[i + 1] == '\n'.code.toByte()) {
                    lineEnd = i
                    break
                }
                i++
            }
            if (lineEnd < 0) break
            val sizeHex = String(bodyBytes, pos, lineEnd - pos, Charsets.US_ASCII).substringBefore(';').trim()
            val chunkLen = sizeHex.toIntOrNull(16) ?: break
            pos = lineEnd + 2
            if (chunkLen == 0) break
            val available = (bodyBytes.size - pos).coerceAtMost(chunkLen)
            if (available > 0) out.write(bodyBytes, pos, available)
            pos += available
            if (pos + 2 <= bodyBytes.size && bodyBytes[pos] == '\r'.code.toByte() && bodyBytes[pos + 1] == '\n'.code.toByte()) {
                pos += 2
            }
        }
        return if (out.size() > 0) out.toByteArray() else bodyBytes
    }

    private fun probeUdsJsonWithStatus(path: String, timeoutMs: Int = 600): Pair<JSONObject?, Int> = runCatching {
        if (!bridgeSocket.exists()) return@runCatching null to -1
        val sock = LocalSocket(LocalSocket.SOCKET_STREAM)
        try {
            sock.connect(LocalSocketAddress(bridgeSocket.absolutePath, LocalSocketAddress.Namespace.FILESYSTEM))
            sock.soTimeout = timeoutMs
            val req = "GET $path HTTP/1.1\r\n" +
                "Host: localhost\r\n" +
                "Authorization: Bearer $bridgeToken\r\n" +
                "Connection: close\r\n\r\n"
            sock.outputStream.write(req.toByteArray(Charsets.UTF_8))
            sock.outputStream.flush()
            val rawBytes = ByteArrayOutputStream()
            val buf = ByteArray(4096)
            var total = 0
            val maxProbeBytes = 128 * 1024
            while (true) {
                val n = sock.inputStream.read(buf)
                if (n <= 0) break
                val take = n.coerceAtMost(maxProbeBytes - total)
                if (take > 0) {
                    rawBytes.write(buf, 0, take)
                    total += take
                }
                if (total >= maxProbeBytes) break
            }
            val allBytes = rawBytes.toByteArray()
            var headerEnd = -1
            for (i in 0 until allBytes.size - 3) {
                if (allBytes[i] == '\r'.code.toByte() &&
                    allBytes[i + 1] == '\n'.code.toByte() &&
                    allBytes[i + 2] == '\r'.code.toByte() &&
                    allBytes[i + 3] == '\n'.code.toByte()
                ) {
                    headerEnd = i
                    break
                }
            }
            if (headerEnd < 0) return@runCatching null to -1
            val headerStr = String(allBytes, 0, headerEnd, Charsets.ISO_8859_1)
            val statusLine = headerStr.substringBefore("\r\n")
            val code = statusLine.split(' ').getOrNull(1)?.toIntOrNull() ?: -1
            if (code !in 200..299) return@runCatching null to code
            var bodyBytes = allBytes.copyOfRange(headerEnd + 4, allBytes.size)
            if (headerStr.contains("transfer-encoding: chunked", ignoreCase = true)) {
                bodyBytes = decodeHttpChunkedBytes(bodyBytes)
            }
            JSONObject(String(bodyBytes, Charsets.UTF_8)) to code
        } finally {
            runCatching { sock.close() }
        }
    }.getOrDefault(null to -1)

    private fun probeUdsCapabilitiesWithStatus(timeoutMs: Int = 600): Pair<JSONObject?, Int> =
        probeUdsJsonWithStatus("/gbridge/v1/capabilities", timeoutMs)

    private fun probeUdsHealthzWithStatus(timeoutMs: Int = 1500): Pair<JSONObject?, Int> {
        val h = probeUdsJsonWithStatus("/gbridge/v1/healthz", timeoutMs)
        if (h.first != null || h.second == 503 || h.second == 401) return h
        // Backward compatibility with older gbridge bundles lacking `/healthz`
        if (h.second == 404) return probeUdsCapabilitiesWithStatus(timeoutMs)
        return h
    }

    private fun probeLocalHealthzWithStatus(timeoutMs: Int = 1200): Pair<JSONObject?, Int> {
        val h = probeLocalPathWithStatus("/gbridge/v1/healthz", timeoutMs)
        if (h.first != null || h.second == 503 || h.second == 401) return h
        if (h.second == 404) return probeLocalCapabilitiesWithStatus(timeoutMs)
        return h
    }

    private fun probeLocalPathWithStatus(path: String, readTimeoutMs: Int = 800): Pair<JSONObject?, Int> = runCatching {
        val conn = openLocalLoopbackBearerConnection(
            port = LOCAL_DSH_PORT,
            path = path,
            bearerToken = bridgeToken,
            method = "GET",
            connectTimeoutMs = 350,
            readTimeoutMs = readTimeoutMs,
        )
        try {
            val code = conn.responseCode
            if (code in 200..299) {
                val maxProbeBytes = 512 * 1024
                val body = conn.inputStream.use { ins ->
                    val out = ByteArrayOutputStream()
                    val buf = ByteArray(4096)
                    var total = 0
                    while (total < maxProbeBytes) {
                        val n = ins.read(buf, 0, minOf(buf.size, maxProbeBytes - total))
                        if (n <= 0) break
                        out.write(buf, 0, n)
                        total += n
                    }
                    out.toString(Charsets.UTF_8.name())
                }
                val obj = JSONObject(body)
                obj to code
            } else {
                null to code
            }
        } finally {
            conn.disconnect()
        }
    }.getOrDefault(null to -1)

    private fun probeLocalCapabilitiesWithStatus(readTimeoutMs: Int = 800): Pair<JSONObject?, Int> =
        probeLocalPathWithStatus("/gbridge/v1/capabilities", readTimeoutMs)

    private fun cleanDirFilesNoFollow(dir: File, preservePrefix: String): Long {
        val st = runCatching { Os.lstat(dir.absolutePath) }.getOrNull() ?: return 0L
        if (!OsConstants.S_ISDIR(st.st_mode)) return 0L
        var freed = 0L
        val children = dir.listFiles() ?: return 0L
        for (child in children) {
            val cst = runCatching { Os.lstat(child.absolutePath) }.getOrNull() ?: continue
            if (OsConstants.S_ISLNK(cst.st_mode)) continue
            if (OsConstants.S_ISDIR(cst.st_mode)) {
                if (child.absolutePath == preservePrefix || child.absolutePath.startsWith("$preservePrefix/")) continue
                freed += cleanDirFilesNoFollow(child, preservePrefix)
            } else if (OsConstants.S_ISREG(cst.st_mode)) {
                if (child.absolutePath.startsWith("$preservePrefix/")) continue
                freed += cst.st_size
                runCatching { Os.remove(child.absolutePath) }
            }
        }
        return freed
    }

    private fun sweepOrphanedStagingDirs(): Long {
        var freed = 0L
        fun sweepMatching(parent: File, predicate: (String) -> Boolean) {
            val items = parent.listFiles() ?: return
            for (child in items) {
                if (!predicate(child.name)) continue
                val approx = runCatching { child.length() }.getOrDefault(0L)
                runCatching { TarGzExtractor.deleteTreeNoFollow(child) }
                freed += approx
            }
        }
        sweepMatching(ctx.filesDir) { it.startsWith("shims.stage-") || it.startsWith("shims.old-") }
        sweepMatching(slotsRoot) { it.contains(".stage-") || it.contains(".old-") }
        sweepMatching(slotA) { it.startsWith("dsh-gbridge.stage-") || it.startsWith("dsh-gbridge.old-") }
        sweepMatching(slotB) { it.startsWith("dsh-gbridge.stage-") || it.startsWith("dsh-gbridge.old-") }
        sweepMatching(containersRoot) { it.contains(".stage-") || it.contains(".old-") }
        sweepMatching(homeDir) { it.startsWith(".dsh.pre-restore-") }
        return freed
    }

    fun cleanCache(): Map<String, Any?> {
        var freedBytes = 0L
        if (!bootstrapRunning.get() && !upgradeInProgress.get()) {
            freedBytes += sweepOrphanedStagingDirs()
        }
        val compileCacheDir = File(homeDir, ".cache/node-compile-cache").absolutePath
        val dirs = mutableListOf(
            File(homeDir, ".npm/_cacache"),
            File(homeDir, ".cache")
        )
        // Avoid deleting active apt archives/lists while a toolkit installation is running!
        if (activeToolkitInstalls.get() == 0) {
            dirs.add(File(ubuntuRoot, "var/cache/apt/archives"))
            dirs.add(File(ubuntuRoot, "var/lib/apt/lists"))
        }
        // Only sweep active tmp dirs when no engine, shell, or toolkit install is using them!
        if (!isEngineAlive() && shells.isEmpty() && activeToolkitInstalls.get() == 0) {
            dirs.add(File(ubuntuRoot, "tmp"))
            dirs.add(prootTmpDir)
            dirs.add(tawcTmpDir)
        }
        if (!bootstrapRunning.get()) {
            dirs.add(runtimeDownloadsDir)
        }
        dirs.forEach { dir ->
            if (dir.exists()) {
                freedBytes += cleanDirFilesNoFollow(dir, compileCacheDir)
            }
        }
        runtimeDownloadsDir.mkdirs()
        prootTmpDir.mkdirs()
        tawcTmpDir.mkdirs()
        lastHomeSizeAtMs = 0L
        return mapOf("ok" to true, "freedKb" to (freedBytes / 1024L), "status" to getStatus())
    }

    private fun rebuildNetwork(): Pair<Long, Boolean>? {
        val cm = ctx.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager ?: return null
        val network = cm.activeNetwork ?: return null
        val caps = cm.getNetworkCapabilities(network) ?: return null
        if (!caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) ||
            !caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)) return null
        val metered = cm.isActiveNetworkMetered
        if (network != cm.activeNetwork) return null
        return network.networkHandle to metered
    }

    // A rebuild clears the rootfs hash even for a healthy container. The normal
    // startup estimate can therefore be zero while a rebuild needs both packages.
    fun getRebuildStatus(): Map<String, Any>? = runCatching {
        val manifest = bundled.loadManifest() ?: return null
        val arts = manifest.optJSONObject("artifacts") ?: return null
        val base = arts.optJSONObject("baseRootfs") ?: return null
        val engine = arts.optJSONObject("engineInit") ?: return null
        for (art in listOf(base, engine)) {
            if (!BootstrapEngineSeed.validArtifact(art.optLong("bytes"), art.optString("sha256"))) return null
        }
        val meta = readMeta()
        val slot = meta.optString("activeSlot", "slot-a")
        val slotOk = isSlotExtracted(slot)
        val budget = estimatePendingRemoteDownload(manifest, meta, slot, containerOk = false, slotOk = slotOk)
        val bundledOnly = budget.totalBytes == 0L
        val network = if (bundledOnly) null else rebuildNetwork()
        if (!bundledOnly && network == null) {
            if (budget.remainingBytes != 0L) return null
            val unverified = estimatePendingRemoteDownload(
                manifest, meta, slot, containerOk = false, slotOk = slotOk, verifyCompleteCache = true,
            )
            if (unverified.totalBytes != 0L) return null
        }
        val quote = linkedMapOf<String, Any>(
            "runtimeTotalBytes" to budget.totalBytes,
            "runtimeDownloadBytes" to budget.remainingBytes,
            "hasPartialDownload" to budget.hasPartial,
            "hasBundledRuntimePayloads" to bundledOnly,
            "runtimeDelivery" to when {
                bundledOnly -> "bundled"
                network == null -> "verified-cache"
                else -> "remote"
            },
            "isMeteredNetwork" to (network?.second ?: false),
            "runtimeReleaseTag" to manifest.optString("runtimeTag", ""),
            "customRuntimeMirrorUrl" to meta.optString("customRuntimeMirrorUrl", ""),
            "activeSlot" to slot,
            "slotExtracted" to slotOk,
        )
        // Opaque comparison only. Never persist or log network or mirror details.
        val identity = JSONArray(quote.values).put(network?.first ?: 0L)
            .put(base.optString("sha256")).put(engine.optString("sha256"))
        quote["rebuildToken"] = sha256Hex(identity.toString().toByteArray())
        quote["bootstrapActive"] = bootstrapRunning.get()
        quote
    }.getOrNull()

    fun rebuildContainerPreserveHome(rebuildToken: String?, done: (Map<String, Any?>) -> Unit) {
        worker.execute {
            admitRuntimeBootstrap()?.let { reason ->
                done(mapOf("ok" to false, "error" to reason, "status" to getStatus()))
                return@execute
            }
            var handedOffToBootstrap = false
            var terminal: Map<String, Any?> = mapOf("ok" to false, "error" to "rebuild_failed")
            try {
                if (upgradeInProgress.get()) {
                    terminal = mapOf("ok" to false, "error" to "当前有版本升级或回滚任务在进行中，请等待完成后再重建容器")
                    return@execute
                }
                if (activeToolkitInstalls.get() > 0) {
                    terminal = mapOf("ok" to false, "error" to "当前有工具包正在安装，请等待安装完成后再重建容器")
                    return@execute
                }
                // Recheck after admission, before closing terminals or touching the container.
                val current = getRebuildStatus()
                if (current == null || rebuildToken.isNullOrBlank() || current["rebuildToken"] != rebuildToken) {
                    terminal = mapOf("ok" to false, "error" to "网络或下载情况已变，请重新确认")
                    return@execute
                }
                shells.keys.toList().forEach { closeLocalShell(it) }
                // Keep FGS alive while deleting ubuntuRoot so Android 12-16 won't reject FGS re-start if backgrounded.
                // Stop engine OUTSIDE bootstrapLock to prevent AB-BA inversion with syncFastOverlaysIfNeeded().
                stopEngineSync(keepForegroundService = true)
                synchronized(bootstrapLock) {
                    sendProgress("rebuild", 15, "保留 /root 数据卷，准备非破坏式重部署容器根文件系统…")
                    // Clear baseRootfsSha256 without pre-deleting `ubuntuRoot` so `bootstrapRuntime`'s
                    // atomic download + `stageRoot` swap preserves the working container if offline or cancelled!
                    updateMeta {
                        it.remove("baseRootfsSha256")
                        it.remove("adbToolkitSha256")
                        it.remove("agentCliToolkitSha256")
                    }
                    TarGzExtractor.deleteTreeNoFollow(File(containersRoot, "tawcroot"))
                    etcPrepared = false
                    invalidateExtractionCaches()
                    ptySupportedCache = null
                    cachedInstalledToolkits = null
                }
                bootstrapRuntime(alreadyAcquiredLock = true, offlineOnly = current["runtimeDelivery"] != "remote", done = done)
                handedOffToBootstrap = true
            } catch (e: Throwable) {
                val msg = e.message ?: "rebuild_failed"
                terminal = mapOf("ok" to false, "error" to msg)
                if (!isEngineAlive() && activeToolkitInstalls.get() <= 0 && !upgradeInProgress.get()) {
                    GrassBagEngineService.stop(ctx)
                }
                sendProgress("error", 0, "重建容器失败：$msg")
            } finally {
                if (!handedOffToBootstrap) finishRuntimeBootstrap(terminal, done)
            }
        }
    }

    private fun verifyStagedCore(slot: File, expected: String): String {
        val packageDir = File(slot, "node_modules/@deepseek-ai/dsh")
        val pkgFile = File(packageDir, "package.json")
        check(pkgFile.isFile && pkgFile.length() in 1..262_144L &&
            File(packageDir, "lib/bin.js").isFile &&
            File(slot, "node_modules/@deepseek-ai/dsh-app-boot/lib/index.js").isFile) {
            "暂存的 DSH 引擎缺少启动文件，未切换当前版本"
        }
        val pkg = JSONObject(pkgFile.readText())
        val version = pkg.optString("version")
        check(pkg.optString("name") == "@deepseek-ai/dsh" && version == expected) {
            "暂存引擎不是指定的 DSH $expected，未切换当前版本"
        }
        return version
    }

    private fun installCoreFromNpm(candidate: File, version: String, control: CoreUpgradeControl) {
        val spec = "@deepseek-ai/dsh@$version"
        val prefix = "/opt/dsh-slots/${candidate.name}"
        val sources = listOf(
            "国内镜像" to "https://registry.npmmirror.com",
            "npm 官方源" to "https://registry.npmjs.org",
        )
        installCoreWithSourceFallback(sources, control) { index, source ->
            val error: String
            if (index > 0) {
                // The mirror can leave a lockfile pinned to its own URLs.
                TarGzExtractor.deleteTreeNoFollow(File(candidate, "node_modules"))
                for (name in listOf("package.json", "package-lock.json")) {
                    val file = File(candidate, name)
                    check(!file.exists() || file.delete()) { "无法清理前一路线的安装清单" }
                }
            }

            val (label, registry) = source
            val stageOrdinal = if (index == 0) 48 else 54
            val message = "线路 ${index + 1} / ${sources.size} · $label：正在下载并安装 DSH"
            sendProgress("upgrade_npm", stageOrdinal, message, mapOf("canCancel" to true), force = true)
            appendLog("[upgrade] staging $spec from $label")
            val pb = buildProotProcess(
                listOf(
                    "/usr/local/bin/npm", "install", "--registry=$registry",
                    "--no-audit", "--no-fund", "--ignore-scripts", "--loglevel=error", "--engine-strict",
                    "--fetch-retries=1", "--fetch-retry-mintimeout=2000",
                    "--fetch-retry-maxtimeout=6000", "--fetch-timeout=90000",
                    "--prefix", prefix, spec,
                ),
                prefix,
            ).first
            val process = spawnProcess(pb)
            val tail = LinkedList<String>()
            val reader = Thread({
                runCatching {
                    BufferedReader(InputStreamReader(process.inputStream, Charsets.UTF_8)).useLines { lines ->
                        lines.forEach { line ->
                            appendLog("[upgrade] $line")
                            synchronized(tail) {
                                tail.add(line)
                                while (tail.size > 12) tail.removeFirst()
                            }
                        }
                    }
                }
            }, "gb-upgrade-reader").apply { isDaemon = true; start() }
            val outcome = try {
                awaitCoreInstall(
                    waitForExit = { process.waitFor(it, TimeUnit.MILLISECONDS) },
                    isCancelled = control::isCancelled,
                    onWaiting = { elapsed ->
                        sendProgress(
                            "upgrade_npm", stageOrdinal, "$message（已进行 ${elapsed / 1000} 秒）",
                            mapOf("canCancel" to true),
                        )
                    },
                )
            } catch (t: Throwable) {
                killSubprocessGroup(process)
                runCatching { process.inputStream.close() }
                runCatching { reader.join(1000) }
                throw t
            }
            if (outcome != CoreInstallWait.EXITED) {
                killSubprocessGroup(process)
                runCatching { process.inputStream.close() }
                runCatching { reader.join(1000) }
                if (outcome == CoreInstallWait.CANCELLED) throw CoreUpgradeCancelled()
                error = "$label 安装 $spec 超时（超过 5 分钟）"
            } else {
                runCatching { reader.join(1500) }
                val code = process.exitValue()
                if (code == 0) {
                    try {
                        sendProgress("upgrade_verify", 70, "下载和安装已完成，正在校验备用核心…",
                            mapOf("canCancel" to true), force = true)
                        verifyStagedCore(candidate, version)
                        return@installCoreWithSourceFallback null
                    } catch (failure: Exception) {
                        error = "$label 返回的核心不符：${failure.message}"
                    }
                } else {
                    val reason = synchronized(tail) { tail.joinToString("\n") }
                    error = "$label 安装 $spec 失败 (code=$code)：$reason"
                }
            }
            appendLog("[upgrade] $error")
            error
        }
    }

    fun performAbUpgrade(targetVersion: String, remoteBaseUrl: String?, done: (Map<String, Any?>) -> Unit) {
        worker.execute {
            val control = CoreUpgradeControl()
            admitCoreChange(control)?.let { reason ->
                done(mapOf("ok" to false, "error" to reason, "status" to getStatus()))
                return@execute
            }

            var result: Map<String, Any?> = mapOf("ok" to false, "error" to "upgrade_failed")
            var files: CoreUpgradeFiles? = null
            var restoreMetadata: (() -> Unit)? = null
            var startedFg = false
            var switched = false

            fun removeFailedCandidate() {
                files?.discard(readMeta().optString("activeSlot", "slot-a"))
            }

            try {
                check(Regex("""[0-9]+\.[0-9]+\.[0-9]+(?:-[A-Za-z0-9.-]+)?""").matches(targetVersion)) {
                    "请先选择一个明确的 DSH 版本"
                }
                var installedVersion = ""
                var previousVersion = ""
                var standby = ""
                // Serialize the staging transaction, but release the lock before restarting.
                synchronized(bootstrapLock) {
                    control.requireStaging()
                    val free = runCatching { StatFs(ctx.filesDir.absolutePath).availableBytes }.getOrDefault(Long.MAX_VALUE)
                    check(free >= 750L * 1024 * 1024) {
                        "手机空间不足（当前 ${free / (1024 * 1024)} MB，更新至少需要 750 MB）"
                    }
                    GrassBagEngineService.startOrUpdate(
                        ctx, "正在执行 DSH A/B 槽位升级",
                        "正在隔离目录准备 DSH $targetVersion，当前核心仍保留…",
                        wakeLockMs = 10 * 60 * 1000L,
                    )
                    startedFg = true
                    val state = readMeta()
                    val current = state.optString("activeSlot", "slot-a")
                    standby = if (current == "slot-a") "slot-b" else "slot-a"
                    val currentDir = if (current == "slot-a") slotA else slotB
                    val standbyDir = if (standby == "slot-a") slotA else slotB
                    previousVersion = lastCapabilitiesDshVersion ?: state.optString("dshVersion")
                    val oldLkg = state.optString("lkgSlot", current)
                    val oldPrevious = state.optString("dshPrevVersion")
                    val oldManual = state.optBoolean("userUpgradedAb", false)
                    val oldBridgeSha = state.optString("gbridgeSha256_$standby", "")
                    val suffix = UUID.randomUUID().toString()
                    val candidate = File(slotsRoot, "$standby.stage-upgrade-$suffix")
                    files = CoreUpgradeFiles(candidate, standbyDir, File(slotsRoot, "$standby.old-upgrade-$suffix"),
                        TarGzExtractor::deleteTreeNoFollow)
                    sendProgress("upgrade_prepare", 30, "准备隔离的更新目录，原核心和回滚槽均保留…", mapOf("canCancel" to true))
                    check(candidate.mkdir()) { "无法建立隔离的 DSH 更新目录" }
                    val flag = File(candidate, ".extracting").apply { writeText("1") }

                    val candidateBridge = File(candidate, "dsh-gbridge")
                    if (!remoteBaseUrl.isNullOrBlank()) {
                        val remote = RemoteHttpAssetSource(remoteBaseUrl)
                        val art = remote.loadManifest()?.optJSONObject("artifacts")?.optJSONObject("engineInit")
                            ?: error("远程清单未包含 engineInit 构件")
                        val hash = art.optString("sha256")
                        val size = art.optLong("bytes", 0L)
                        check(Regex("[0-9a-fA-F]{64}").matches(hash) && size in 1..(512L * 1024 * 1024)) {
                            "远程引擎包没有有效的大小和 SHA-256，未安装"
                        }
                        remote.openStream(art.optString("asset"))?.use { ins ->
                            TarGzExtractor.extractStream(ins, candidate, hash, size, freshDir = true)
                        } ?: error("无法下载远程引擎包")
                    }
                    if (!File(candidateBridge, "lib/index.js").isFile) {
                        val currentBridge = File(currentDir, "dsh-gbridge")
                        if (File(currentBridge, "lib/index.js").isFile) {
                            currentBridge.copyRecursively(candidateBridge, overwrite = true)
                        } else if (!remoteBaseUrl.isNullOrBlank()) {
                            val bundledBridge = bundled.loadManifest()?.optJSONObject("artifacts")?.optJSONObject("gbridge")
                                ?: error("当前槽位与 APK 均缺少 dsh-gbridge")
                            candidateBridge.mkdirs()
                            bundled.openStream(bundledBridge.optString("asset"))?.use { ins ->
                                TarGzExtractor.extractStream(ins, candidateBridge, bundledBridge.optString("sha256"),
                                    bundledBridge.optLong("bytes", 0L), freshDir = true)
                            } ?: error("无法加载 APK 内的 dsh-gbridge")
                        } else {
                            error("当前槽位缺少 dsh-gbridge，无法执行更新")
                        }
                    }
                    if (remoteBaseUrl.isNullOrBlank()) installCoreFromNpm(candidate, targetVersion, control)
                    check(File(candidateBridge, "lib/index.js").isFile) { "隔离更新未包含可用的桥接插件" }
                    installedVersion = verifyStagedCore(candidate, targetVersion)
                    // Use the candidate package version, never the old active slot.
                    writeAllAndroidCordisPatches(candidateBridge, standby)
                    check(flag.delete()) { "无法完成备用槽位的写入标记" }
                    File(candidate, ".extract-complete").writeText(installedVersion)
                    control.beginActivation()

                    checkNotNull(files).promote()
                    restoreMetadata = {
                        updateMeta { fresh ->
                            fresh.put("activeSlot", current)
                            fresh.put("lkgSlot", oldLkg)
                            fresh.put("dshVersion", previousVersion)
                            fresh.put("dshPrevVersion", oldPrevious)
                            fresh.put("userUpgradedAb", oldManual)
                            if (oldBridgeSha.isNotEmpty()) fresh.put("gbridgeSha256_$standby", oldBridgeSha)
                            else fresh.remove("gbridgeSha256_$standby")
                        }
                        updateRelativeSymlink(File(slotsRoot, "current"), current)
                        updateRelativeSymlink(File(slotsRoot, "lkg"), oldLkg)
                    }
                    sendProgress("upgrade_switch", 82, "已校验 DSH $installedVersion，正在切换并验证启动…")
                    switched = true
                    updateMeta { fresh ->
                        fresh.put("lkgSlot", current)
                        fresh.put("dshPrevVersion", previousVersion)
                        fresh.put("activeSlot", standby)
                        fresh.put("dshVersion", installedVersion)
                        fresh.put("userUpgradedAb", true)
                        if (remoteBaseUrl.isNullOrBlank()) {
                            val sha = fresh.optString("gbridgeSha256_$current", fresh.optString("gbridgeSha256", ""))
                            if (sha.isNotEmpty()) fresh.put("gbridgeSha256_$standby", sha)
                        } else {
                            fresh.remove("gbridgeSha256_$standby")
                        }
                    }
                    updateRelativeSymlink(File(slotsRoot, "current"), standby)
                    updateRelativeSymlink(File(slotsRoot, "lkg"), current)
                }

                stopEngineSync(keepForegroundService = true, emitStoppedEvent = false)
                val launched = startEngineSync()
                if (launched["ok"] != true) {
                    stopEngineSync(keepForegroundService = true, emitStoppedEvent = false)
                    synchronized(bootstrapLock) {
                        restoreMetadata?.invoke()
                        switched = false
                        removeFailedCandidate()
                    }
                    val restored = startEngineSync()
                    if (restored["ok"] != true && !isEngineAlive() && activeToolkitInstalls.get() <= 0) {
                        GrassBagEngineService.stop(ctx)
                    }
                    error("DSH $installedVersion 未通过启动自检，已切回 $previousVersion：${launched["error"]}")
                }
                switched = false
                runCatching { files?.accept() }.onFailure {
                    appendLog("[upgrade] could not reclaim obsolete backup: ${it.message}")
                }
                sendProgress("ready", 100, "已切换至 $standby (v$installedVersion)")
                result = mapOf("ok" to true, "engineStarted" to true, "version" to installedVersion)
            } catch (e: Throwable) {
                synchronized(bootstrapLock) {
                    runCatching {
                        if (switched) restoreMetadata?.invoke()
                        removeFailedCandidate()
                    }.onFailure { appendLog("[upgrade] cleanup incomplete: ${it.message}") }
                }
                if (startedFg) {
                    if (isEngineAlive() && engineState == "running") {
                        val version = lastCapabilitiesDshVersion ?: readMeta().optString("dshVersion")
                        GrassBagEngineService.startOrUpdate(
                            ctx, "GrassBag 本机引擎运行中",
                            formatIdleEngineBannerDetail(version), releaseWakeLock = true,
                        )
                    } else if (activeToolkitInstalls.get() <= 0) {
                        GrassBagEngineService.stop(ctx)
                    }
                }
                val message = e.message ?: "upgrade_failed"
                if (e is CoreUpgradeCancelled) {
                    sendProgress("cancelled", 0, message)
                    result = mapOf("ok" to false, "cancelled" to true, "error" to message)
                } else {
                    appendLog("[upgrade] ERROR: $message")
                    sendProgress("error", 0, "升级失败：$message")
                    result = mapOf("ok" to false, "error" to message)
                }
            } finally {
                finishCoreChange()
                val status = runCatching { getStatus() }.getOrNull()
                done(if (status != null) result + ("status" to status) else result)
            }
        }
    }

    fun rollbackLkg(done: (Map<String, Any?>) -> Unit) {
        worker.execute {
            admitCoreChange()?.let { reason ->
                done(mapOf("ok" to false, "error" to reason, "status" to getStatus()))
                return@execute
            }
            try {
                var prevSlot = ""
                var targetSlot = ""
                var prevVer = ""
                var curVer = ""
                val canProceed = synchronized(bootstrapLock) {
                    val st = readMeta()
                    val cur = st.optString("activeSlot", "slot-a")
                    val lkg = st.optString("lkgSlot", "slot-a")
                    if (lkg == cur || !isSlotExtracted(lkg)) {
                        done(mapOf("ok" to false, "error" to "备用 LKG 槽位 ($lkg) 尚未写入历史版本，当前无需回滚", "status" to getStatus()))
                        false
                    } else {
                        prevSlot = cur
                        targetSlot = lkg
                        prevVer = st.optString("dshPrevVersion", "")
                        curVer = st.optString("dshVersion", "0.2.2-rc.5")
                        updateMeta { fresh ->
                            fresh.put("activeSlot", targetSlot)
                            fresh.put("lkgSlot", prevSlot)
                            if (prevVer.isNotEmpty()) fresh.put("dshVersion", prevVer)
                            fresh.put("dshPrevVersion", curVer)
                        }
                        updateRelativeSymlink(File(slotsRoot, "current"), targetSlot)
                        updateRelativeSymlink(File(slotsRoot, "lkg"), prevSlot)
                        true
                    }
                }
                if (!canProceed) return@execute
                // Release bootstrapLock BEFORE starting DSH engine to avoid AB-BA deadlock!
                stopEngineSync(keepForegroundService = true, emitStoppedEvent = false)
                val res = startEngineSync()
                if (res["ok"] != true) {
                    val failReason = res["error"]?.toString() ?: "health_check_failed"
                    appendLog("[rollback] target slot $targetSlot failed to start ($failReason); reverting to $prevSlot")
                    synchronized(bootstrapLock) {
                        updateMeta { fresh ->
                            fresh.put("activeSlot", prevSlot)
                            fresh.put("lkgSlot", targetSlot)
                            if (curVer.isNotEmpty()) fresh.put("dshVersion", curVer)
                            if (prevVer.isNotEmpty()) fresh.put("dshPrevVersion", prevVer) else fresh.remove("dshPrevVersion")
                        }
                        updateRelativeSymlink(File(slotsRoot, "current"), prevSlot)
                        updateRelativeSymlink(File(slotsRoot, "lkg"), targetSlot)
                    }
                    stopEngineSync(keepForegroundService = true, emitStoppedEvent = false)
                    val revertRes = startEngineSync()
                    val revertedOk = revertRes["ok"] == true
                    val msg = if (revertedOk) {
                        "回滚槽位 ($targetSlot) 启动失败（$failReason），已自动切回原槽位 ($prevSlot) 并恢复运行"
                    } else {
                        "回滚槽位 ($targetSlot) 启动失败（$failReason），已切回原槽位 ($prevSlot)，请手动重启引擎"
                    }
                    sendProgress("error", 0, msg)
                    done(
                        mapOf(
                            "ok" to false,
                            "reverted" to true,
                            "revertedEngineOk" to revertedOk,
                            "error" to msg,
                            "status" to getStatus()
                        )
                    )
                    return@execute
                }
                done(mapOf("ok" to true, "activeSlot" to targetSlot, "status" to getStatus()))
            } catch (t: Throwable) {
                val msg = t.message ?: "rollback_failed"
                appendLog("[rollback] ERROR: $msg")
                sendProgress("error", 0, "回滚失败：$msg")
                done(mapOf("ok" to false, "error" to msg, "status" to getStatus()))
            } finally {
                finishCoreChange()
            }
        }
    }

    fun setExecutorMode(mode: String): Map<String, Any?> {
        val clean = if (mode == "tawcroot" || mode == "proot") mode else detectExecutor()
        updateMeta { st ->
            st.put("executorMode", clean)
            st.put("executorModePinned", true)
            if (clean == "tawcroot") {
                st.remove("tawcUnsupportedFingerprint")
            }
        }
        ptySupportedCache = null
        return mapOf("ok" to true, "status" to getStatus())
    }

    fun setSdcardMounted(enabled: Boolean): Map<String, Any?> {
        updateMeta { it.put("sdcardMounted", enabled) }
        return mapOf("ok" to true, "status" to getStatus())
    }

    fun setSystemProxy(enabled: Boolean): Map<String, Any?> {
        updateMeta { it.put("useSystemProxy", enabled) }
        // Immediately notify the running container's `android-shim.mjs` via `/run/grassbag/net-gen`
        // so live `fetch()` calls adopt or drop the system proxy without requiring a full container restart!
        worker.execute { writeNetGenFile("proxy_toggle") }
        return mapOf("ok" to true, "status" to getStatus())
    }

    fun installToolkit(toolkitId: String, requestedPackages: List<String>, done: (Map<String, Any?>) -> Unit) {
        // Increment BEFORE enqueueing so queued multi-toolkit installs never stop FGS between jobs
        // and rebuildContainerPreserveHome() accurately sees pending installs.
        activeToolkitInstalls.incrementAndGet()
        // Serialize all toolkit installs on a dedicated single-thread executor so tapping two
        // toolkits back-to-back never races on `/var/lib/dpkg/lock-frontend`!
        toolkitExecutor.execute {
            var startedFg = false
            try {
                if (bootstrapRunning.get() || upgradeInProgress.get()) {
                    done(mapOf("ok" to false, "error" to "当前正在部署或升级运行环境，请等待完成后再安装工具链", "status" to getStatus()))
                    return@execute
                }
                if (!isContainerExtracted()) {
                    done(mapOf("ok" to false, "error" to "请先初始化本机 Ubuntu 容器后再安装工具链", "status" to getStatus()))
                    return@execute
                }
                ensureContainerEtcFiles(force = true)
                val aptPkgs = requestedPackages.mapNotNull { raw ->
                    val clean = raw.trim()
                    when (clean) {
                        "pip" -> "python3-pip"
                        "uv" -> null // not an Ubuntu 24.04 apt package; installed via python3/pip if needed
                        "ubuntu-base", "nodejs-24.22.3", "npm", "dsh" -> null
                        "" -> null
                        else -> if (clean.matches(Regex("^[a-z0-9][a-z0-9+.-]+$"))) clean else null
                    }
                }.distinct()

                if (aptPkgs.isEmpty()) {
                    done(mapOf("ok" to true, "installedToolkits" to detectInstalledToolkits(), "status" to getStatus()))
                    return@execute
                }

                GrassBagEngineService.startOrUpdate(
                    ctx,
                    "正在安装容器工具包",
                    "apt 安装 ${aptPkgs.joinToString(" ")}…",
                    wakeLockMs = 15 * 60 * 1000L
                )
                startedFg = true

                val pkgLine = aptPkgs.joinToString(" ")
                // Self-healing, fast-cached apt/dpkg transaction:
                // 1) Recovers automatically if a prior dpkg run was interrupted halfway
                // 2) Cleans stale apt-dpkg-install-* staging dirs & lockfiles (safe inside serialized toolkitExecutor)
                // 3) Reuses fresh gzipped apt package lists (<4h) so sequential installs skip 60s+ index downloads,
                //    and automatically refreshes indexes + retries if a mirror rotated package versions.
                // 4) Uses rootfs /tmp with non-interactive confdef/confold, UCF_FORCE_CONFFOLD=1, and auto-retries.
                val cmd = buildString {
                    append("set -e; ")
                    append("export DEBIAN_FRONTEND=noninteractive UCF_FORCE_CONFFOLD=1 NEEDRESTART_SUSPEND=1 TMPDIR=/tmp; ")
                    append("mkdir -p /tmp /var/tmp /var/cache/apt/archives/partial /var/lib/apt/lists/partial; ")
                    append("chmod 1777 /tmp /var/tmp 2>/dev/null || true; ")
                    append("rm -rf /tmp/apt-dpkg-install-* /var/lib/dpkg/lock /var/lib/dpkg/lock-frontend /var/cache/apt/archives/lock /var/lib/apt/lists/lock; ")
                    append("dpkg --configure -a --force-confdef --force-confold || true; ")
                    append("if ! find /var/lib/apt/lists -maxdepth 1 -name '*_Packages*' -mmin -240 2>/dev/null | grep -q .; then ")
                    append("echo '[grassbag] syncing Ubuntu APT package indexes...'; ")
                    append("apt-get update -qq; ")
                    append("fi; ")
                    append("apt-get -f install -y --no-install-recommends || true; ")
                    append("if ! apt-get install -y --no-install-recommends $pkgLine; then ")
                    append("echo '[grassbag] refreshing APT indexes and retrying install...'; ")
                    append("apt-get update -qq; ")
                    append("apt-get -f install -y --no-install-recommends || true; ")
                    append("apt-get install -y --no-install-recommends $pkgLine; ")
                    append("fi; ")
                    append("apt-get clean; ")
                    append("rm -rf /tmp/apt-dpkg-install-*")
                }

                fun runAptAttempt(forceProot: Boolean?): Triple<Int, String, String> {
                    val (pb, execTag) = buildProotProcess(
                        listOf("/bin/sh", "-c", cmd),
                        "/root",
                        forceProot = forceProot
                    )
                    appendLog("[toolkit:$toolkitId] running ($execTag): apt-get install $pkgLine")
                    val proc = spawnProcess(pb)
                    val tail = LinkedList<String>()
                    val reader = Thread({
                        runCatching {
                            BufferedReader(InputStreamReader(proc.inputStream, Charsets.UTF_8)).use { br ->
                                while (true) {
                                    val line = br.readLine() ?: break
                                    appendLog("[apt] $line")
                                    synchronized(tail) {
                                        tail.add(line)
                                        while (tail.size > 16) tail.removeFirst()
                                    }
                                }
                            }
                        }
                    }, "gb-apt-reader").apply { isDaemon = true; start() }
                    val exitedInTime = proc.waitFor(12, java.util.concurrent.TimeUnit.MINUTES)
                    if (!exitedInTime) {
                        killSubprocessGroup(proc)
                        runCatching { proc.inputStream.close() }
                        runCatching { reader.join(1000) }
                        return Triple(-1, "apt-get 安装超时（超过 12 分钟），请检查网络连接后重试", execTag)
                    }
                    runCatching { reader.join(1500) }
                    val code = proc.exitValue()
                    val summary = synchronized(tail) { tail.joinToString("\n") }
                    return Triple(code, summary, execTag)
                }

                var (code, reason, usedExec) = runAptAttempt(forceProot = null)
                val hasProot = File(ctx.applicationInfo.nativeLibraryDir, "libproot.so").exists()
                val looksLikeContainerSyscallErr = code != 0 && code != -1 && usedExec == "tawcroot" && (
                    reason.contains("cannot stat", ignoreCase = true) ||
                        reason.contains("Function not implemented", ignoreCase = true) ||
                        reason.contains("Bad address", ignoreCase = true) ||
                        reason.contains("Operation not permitted", ignoreCase = true) ||
                        reason.contains("Segmentation fault", ignoreCase = true)
                    )
                if (looksLikeContainerSyscallErr && hasProot) {
                    appendLog("[toolkit:$toolkitId] tawcroot apt hit syscall error; auto-retrying via PRoot compatibility mode...")
                    val retry = runAptAttempt(forceProot = true)
                    code = retry.first
                    reason = retry.second
                    usedExec = retry.third
                }

                if (code != 0) {
                    cachedInstalledToolkits = null
                    val errText = reason.ifBlank { "apt-get exited with code $code ($usedExec)" }
                    done(mapOf("ok" to false, "error" to errText, "installedToolkits" to detectInstalledToolkits(forceRefresh = true), "status" to getStatus()))
                    return@execute
                }

                // Record installed packages into apt-manifest.json
                runCatching {
                    val curJson = if (aptFile.exists()) JSONObject(aptFile.readText()) else JSONObject()
                    val arr = curJson.optJSONArray("packages") ?: JSONArray()
                    val set = LinkedHashSet<String>()
                    for (i in 0 until arr.length()) set.add(arr.optString(i))
                    set.addAll(aptPkgs)
                    curJson.put("packages", JSONArray(set.toList()))
                    aptFile.writeText(curJson.toString(2))
                }

                cachedInstalledToolkits = null
                appendLog("[toolkit:$toolkitId] installed successfully ($usedExec): $pkgLine")
                done(mapOf("ok" to true, "installedToolkits" to detectInstalledToolkits(forceRefresh = true), "status" to getStatus()))
            } catch (err: Throwable) {
                appendLog("[toolkit:$toolkitId] ERROR: ${err.message}")
                done(mapOf("ok" to false, "error" to (err.message ?: "toolkit_install_failed"), "status" to getStatus()))
            } finally {
                val remainingInstalls = activeToolkitInstalls.decrementAndGet()
                if (startedFg && remainingInstalls <= 0 && !upgradeInProgress.get()) {
                    if (isEngineAlive() && engineState == "running") {
                        val ver = lastCapabilitiesDshVersion ?: readMeta().optString("dshVersion", "0.2.2-rc.5")
                        GrassBagEngineService.startOrUpdate(
                            ctx,
                            "GrassBag 本机引擎运行中",
                            formatIdleEngineBannerDetail(ver),
                            releaseWakeLock = true
                        )
                    } else if (engineState != "starting") {
                        GrassBagEngineService.stop(ctx)
                    }
                }
            }
        }
    }

    private fun isScriptPtySupported(): Boolean {
        ptySupportedCache?.let { return it }
        if (!File(ubuntuRoot, "usr/bin/script").exists()) {
            ptySupportedCache = false
            return false
        }
        val ok = runCatching {
            val probe = spawnProcess(buildProotProcess(listOf("/usr/bin/script", "-qfc", "true", "/dev/null"), "/root").first)
            val finished = probe.waitFor(3, TimeUnit.SECONDS)
            if (!finished) {
                probe.destroyForcibly()
                false
            } else {
                probe.exitValue() == 0
            }
        }.getOrDefault(false)
        ptySupportedCache = ok
        return ok
    }

    private fun backupStorageDir(): File {
        val dir = ctx.getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS) ?: ctx.filesDir
        dir.mkdirs()
        return dir
    }

    private fun backupImportCacheDir(): File {
        return File(ctx.cacheDir, "backup_import")
    }

    internal fun resolveSafeBackupFile(rawPath: String, allowImportCache: Boolean = false): File? {
        val trimmed = rawPath.trim()
        if (trimmed.isEmpty() || trimmed.indexOf('\u0000') >= 0) return null
        val candidate = File(trimmed)
        if (!candidate.name.endsWith(".gbag.enc")) return null
        val rawStat = runCatching { Os.lstat(candidate.absolutePath) }.getOrNull() ?: return null
        if (OsConstants.S_ISLNK(rawStat.st_mode) || !OsConstants.S_ISREG(rawStat.st_mode)) {
            return null
        }
        val canonical = runCatching { candidate.canonicalFile }.getOrNull() ?: return null
        if (!canonical.name.endsWith(".gbag.enc")) return null
        val canonicalStat = runCatching { Os.lstat(canonical.absolutePath) }.getOrNull() ?: return null
        if (OsConstants.S_ISLNK(canonicalStat.st_mode) || !OsConstants.S_ISREG(canonicalStat.st_mode)) {
            return null
        }
        val allowedRoots = mutableListOf<File>()
        runCatching { backupStorageDir().canonicalFile }.getOrNull()?.let { allowedRoots.add(it) }
        if (allowImportCache) {
            runCatching { backupImportCacheDir().canonicalFile }.getOrNull()?.let { allowedRoots.add(it) }
        }
        val canonicalPath = canonical.path
        val insideAllowed = allowedRoots.any { root ->
            val rootPath = root.path.trimEnd(File.separatorChar)
            canonicalPath.startsWith(rootPath + File.separator)
        }
        if (!insideAllowed) return null
        if (!canonical.exists() || !canonical.isFile) return null
        return canonical
    }

    private fun sha256Hex(bytes: ByteArray): String =
        MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }

    fun listEncryptedBackups(): Map<String, Any?> = runCatching {
        val dir = backupStorageDir()
        val files = (dir.listFiles() ?: emptyArray())
            .filter { it.isFile && it.name.endsWith(".gbag.enc") }
            .sortedByDescending { it.lastModified() }
            .take(20)
            .map { f ->
                mapOf(
                    "path" to f.absolutePath,
                    "filename" to f.name,
                    "bytes" to f.length(),
                    "modifiedAtMs" to f.lastModified()
                )
            }
        mapOf("ok" to true, "dir" to dir.absolutePath, "backups" to files)
    }.getOrElse { mapOf("ok" to false, "error" to (it.message ?: "list_backups_error")) }

    fun exportEncryptedBackup(passphrase: String): Map<String, Any?> = runCatching {
        val cleanPass = passphrase.trim()
        require(cleanPass.length >= 6) { "备份加密口令至少需要 6 位字符" }
        val maxTotalBytes = 64L * 1024L * 1024L
        val maxSingleFileBytes = 8L * 1024L * 1024L
        val maxDepth = 6
        var packedBytes = 0L
        val includedManifest = JSONArray()
        val skippedList = mutableListOf<Map<String, Any>>()
        val skippedManifest = JSONArray()

        fun recordSkip(relPath: String, sizeBytes: Long, reason: String) {
            skippedManifest.put(JSONObject().apply {
                put("path", relPath)
                put("bytes", sizeBytes)
                put("reason", reason)
            })
            if (skippedList.size < 30) {
                skippedList.add(mapOf("path" to relPath, "bytes" to sizeBytes, "reason" to reason))
            }
        }

        val zipOut = ByteArrayOutputStream()
        ZipOutputStream(zipOut).use { zos ->
            fun pack(f: File, name: String) {
                val st = runCatching { Os.lstat(f.absolutePath) }.getOrNull() ?: return
                if (!OsConstants.S_ISREG(st.st_mode)) {
                    recordSkip(name, 0L, "non_regular")
                    return
                }
                val fLen = st.st_size.coerceAtLeast(0L)
                if (fLen > maxSingleFileBytes) {
                    recordSkip(name, fLen, "exceeds_8mb_limit")
                    return
                }
                if (packedBytes + fLen > maxTotalBytes) {
                    recordSkip(name, fLen, "exceeds_64mb_archive_budget")
                    return
                }
                val raw = f.readBytes()
                if (packedBytes + raw.size > maxTotalBytes) {
                    recordSkip(name, raw.size.toLong(), "exceeds_64mb_archive_budget")
                    return
                }
                val digest = sha256Hex(raw)
                zos.putNextEntry(ZipEntry(name))
                zos.write(raw)
                zos.closeEntry()
                packedBytes += raw.size.toLong()
                includedManifest.put(JSONObject().apply {
                    put("path", name)
                    put("bytes", raw.size)
                    put("sha256", digest)
                })
            }

            if (metaFile.exists()) pack(metaFile, "runtime-state.json")
            if (aptFile.exists()) pack(aptFile, "apt-manifest.json")

            val dshDir = File(homeDir, ".dsh")
            val dshDirSt = runCatching { Os.lstat(dshDir.absolutePath) }.getOrNull()
            if (dshDirSt != null && OsConstants.S_ISDIR(dshDirSt.st_mode)) {
                fun walkDir(dir: File, depth: Int) {
                    val children = dir.listFiles()?.sortedBy { it.name } ?: return
                    for (child in children) {
                        val rel = "home/${child.relativeTo(homeDir).path}"
                        val st = runCatching { Os.lstat(child.absolutePath) }.getOrNull()
                        if (st == null) {
                            recordSkip(rel, 0L, "unreadable")
                            continue
                        }
                        if (OsConstants.S_ISDIR(st.st_mode)) {
                            if (depth >= maxDepth) {
                                recordSkip("$rel/", 0L, "max_depth_exceeded")
                            } else {
                                walkDir(child, depth + 1)
                            }
                        } else if (OsConstants.S_ISREG(st.st_mode)) {
                            pack(child, rel)
                        } else {
                            recordSkip(rel, 0L, "symlink_or_special")
                        }
                    }
                }
                walkDir(dshDir, 0)
            }

            val manifestJson = JSONObject().apply {
                put("schema", "grassbag-backup-v2")
                put("createdAtMs", System.currentTimeMillis())
                put("scope", "runtime-meta + /root/.dsh")
                put("includedCount", includedManifest.length())
                put("skippedCount", skippedManifest.length())
                put("totalUncompressedBytes", packedBytes)
                put("included", includedManifest)
                put("skipped", skippedManifest)
            }.toString(2).toByteArray(Charsets.UTF_8)
            zos.putNextEntry(ZipEntry("backup-manifest.json"))
            zos.write(manifestJson)
            zos.closeEntry()
        }
        val cipherBytes = vault.encryptWithPassphrase(zipOut.toByteArray(), cleanPass)
        val dir = backupStorageDir()
        val filename = "GrassBag-Backup-${System.currentTimeMillis()}.gbag.enc"
        val dest = File(dir, filename)
        FileOutputStream(dest).use { it.write(cipherBytes) }
        mapOf(
            "ok" to true,
            "path" to dest.absolutePath,
            "filename" to filename,
            "bytes" to cipherBytes.size,
            "includedCount" to includedManifest.length(),
            "skippedCount" to skippedManifest.length(),
            "skippedFiles" to skippedList,
            "scope" to "runtime-meta + /root/.dsh",
            "locationNote" to "已保存在应用专属下载目录，可点击「分享 / 另存」导出到系统 Download 或云盘"
        )
    }.getOrElse { mapOf("ok" to false, "error" to (it.message ?: "backup_error")) }

    private fun readAndVerifyBackupArchive(filePath: String, passphrase: String): Pair<JSONObject?, Map<String, ByteArray>> {
        val cleanPass = passphrase.trim()
        require(cleanPass.length >= 6) { "解密口令至少需要 6 位字符" }
        val file = resolveSafeBackupFile(filePath, allowImportCache = true)
            ?: throw SecurityException("备份文件路径不在允许的安全目录内或格式无效")
        val maxEncryptedBackupBytes = MAX_BACKUP_TOTAL_BYTES
        require(file.length() in 1L..maxEncryptedBackupBytes) { "备份文件体积异常或超过 96 MB 安全上限" }
        val plainZip = vault.decryptWithPassphrase(file.readBytes(), cleanPass)
        val entries = LinkedHashMap<String, ByteArray>()
        var manifest: JSONObject? = null
        var totalDecoded = 0L
        var entryCount = 0
        val maxRestoreBytes = MAX_BACKUP_TOTAL_BYTES
        val maxEntryBytes = MAX_BACKUP_SINGLE_ENTRY_BYTES
        ZipInputStream(ByteArrayInputStream(plainZip)).use { zis ->
            while (true) {
                val entry = zis.nextEntry ?: break
                entryCount++
                if (entryCount > MAX_BACKUP_ENTRIES) {
                    throw IllegalStateException("备份归档条目数超过安全上限（$MAX_BACKUP_ENTRIES）")
                }
                val name = validateBackupArchiveEntryName(entry.name, isDirectory = entry.isDirectory)
                if (!entry.isDirectory) {
                    if (name != "backup-manifest.json" && entries.containsKey(name)) {
                        throw SecurityException("备份包含重复路径条目：$name")
                    }
                    val out = ByteArrayOutputStream()
                    val buf = ByteArray(8192)
                    var entryDecoded = 0L
                    while (true) {
                        val n = zis.read(buf)
                        if (n <= 0) break
                        entryDecoded += n.toLong()
                        if (entryDecoded > maxEntryBytes) {
                            throw IllegalStateException("备份单条目体积超过安全上限（16 MB）：$name")
                        }
                        totalDecoded += n.toLong()
                        if (totalDecoded > maxRestoreBytes) {
                            throw IllegalStateException("备份解压体积超过安全上限（96 MB）")
                        }
                        out.write(buf, 0, n)
                    }
                    val bytes = out.toByteArray()
                    if (name == "backup-manifest.json") {
                        manifest = runCatching { JSONObject(String(bytes, Charsets.UTF_8)) }.getOrNull()
                    } else {
                        entries[name] = bytes
                    }
                }
                zis.closeEntry()
            }
        }
        return Pair(manifest, entries)
    }

    fun previewEncryptedBackup(filePath: String, passphrase: String): Map<String, Any?> = runCatching {
        val (manifest, entries) = readAndVerifyBackupArchive(filePath, passphrase)
        val corrupted = mutableListOf<String>()
        val manifestIncluded = manifest?.optJSONArray("included")
        if (manifestIncluded != null) {
            for (i in 0 until manifestIncluded.length()) {
                val item = manifestIncluded.optJSONObject(i) ?: continue
                val p = item.optString("path", "")
                val expectedSha = item.optString("sha256", "")
                val actualBytes = entries[p]
                if (actualBytes == null || (expectedSha.isNotEmpty() && sha256Hex(actualBytes) != expectedSha)) {
                    corrupted.add(p)
                }
            }
        }
        val skippedPreview = mutableListOf<Map<String, Any>>()
        val manifestSkipped = manifest?.optJSONArray("skipped")
        if (manifestSkipped != null) {
            for (i in 0 until minOf(manifestSkipped.length(), 20)) {
                val item = manifestSkipped.optJSONObject(i) ?: continue
                skippedPreview.add(
                    mapOf(
                        "path" to item.optString("path", ""),
                        "bytes" to item.optLong("bytes", 0L),
                        "reason" to item.optString("reason", "")
                    )
                )
            }
        }
        val totalBytes = entries.values.sumOf { it.size.toLong() }
        val fallbackLastModified = resolveSafeBackupFile(filePath, allowImportCache = true)?.lastModified() ?: 0L
        mapOf(
            "ok" to true,
            "schema" to (manifest?.optString("schema", "grassbag-backup-v1") ?: "grassbag-backup-v1"),
            "scope" to (manifest?.optString("scope", "runtime-meta + /root/.dsh") ?: "runtime-meta + /root/.dsh"),
            "createdAtMs" to (manifest?.optLong("createdAtMs", fallbackLastModified) ?: fallbackLastModified),
            "includedCount" to entries.size,
            "skippedCount" to (manifestSkipped?.length() ?: 0),
            "skippedFiles" to skippedPreview,
            "totalBytes" to totalBytes,
            "integrityOk" to corrupted.isEmpty(),
            "corruptedEntries" to corrupted,
            "sampleEntries" to entries.keys.take(25).toList()
        )
    }.getOrElse { mapOf("ok" to false, "error" to (it.message ?: "preview_backup_error")) }

    fun restoreEncryptedBackup(filePath: String, passphrase: String, done: (Map<String, Any?>) -> Unit) {
        worker.execute {
            if (bootstrapRunning.get() || upgradeInProgress.get()) {
                done(mapOf("ok" to false, "error" to "当前正在部署或升级运行环境，请稍后再执行恢复"))
                return@execute
            }
            try {
                val (manifest, entries) = readAndVerifyBackupArchive(filePath, passphrase)
                val manifestIncluded = manifest?.optJSONArray("included")
                if (manifestIncluded != null) {
                    for (i in 0 until manifestIncluded.length()) {
                        val item = manifestIncluded.optJSONObject(i) ?: continue
                        val p = item.optString("path", "")
                        val expectedSha = item.optString("sha256", "")
                        val actualBytes = entries[p]
                        if (actualBytes == null || (expectedSha.isNotEmpty() && sha256Hex(actualBytes) != expectedSha)) {
                            done(mapOf("ok" to false, "error" to "备份完整性校验未通过（条目 $p 缺失或校验和不匹配），已中止恢复"))
                            return@execute
                        }
                    }
                }
                if (entries.isEmpty()) {
                    done(mapOf("ok" to false, "error" to "备份归档中没有任何可恢复的文件"))
                    return@execute
                }
                val restorePlan = validateBackupRestorePlan(
                    entries = entries,
                    homeDir = homeDir,
                    aptFile = aptFile,
                )
                val wasRunning = isEngineAlive() && engineState == "running"
                if (wasRunning) {
                    stopEngineSync(keepForegroundService = true, emitStoppedEvent = false)
                }
                val ts = System.currentTimeMillis()
                val dshDir = File(homeDir, ".dsh")
                val dshPreRestore = File(homeDir, ".dsh.pre-restore-$ts")
                val restoredCount = executeBackupRestorePlan(
                    plan = restorePlan,
                    dshDir = dshDir,
                    dshPreRestore = dshPreRestore,
                    onRuntimeState = { bytes ->
                        runCatching {
                            val backedUpMeta = JSONObject(String(bytes, Charsets.UTF_8))
                            updateMeta { cur ->
                                if (backedUpMeta.has("sdcardMounted")) cur.put("sdcardMounted", backedUpMeta.optBoolean("sdcardMounted"))
                                if (backedUpMeta.has("useSystemProxy")) cur.put("useSystemProxy", backedUpMeta.optBoolean("useSystemProxy"))
                                val mirror = backedUpMeta.optString("customRuntimeMirrorUrl", "")
                                if (mirror.isNotEmpty()) {
                                    val safeMirror = validateRestoredRuntimeMirrorUrl(mirror)
                                    if (safeMirror != null) {
                                        cur.put("customRuntimeMirrorUrl", safeMirror)
                                    } else {
                                        Log.w(TAG, "restoreEncryptedBackup: ignored unsafe customRuntimeMirrorUrl from backup")
                                    }
                                }
                                val execMode = backedUpMeta.optString("executorMode", "")
                                if (execMode == "tawcroot" || execMode == "proot") {
                                    cur.put("executorMode", execMode)
                                    cur.put("executorModePinned", backedUpMeta.optBoolean("executorModePinned", false))
                                }
                            }
                        }
                    }
                )
                if (wasRunning) {
                    startEngineSync()
                }
                done(
                    mapOf(
                        "ok" to true,
                        "restoredCount" to restoredCount,
                        "restartedEngine" to wasRunning,
                        "status" to getStatus()
                    )
                )
            } catch (t: Throwable) {
                done(mapOf("ok" to false, "error" to (t.message ?: "restore_backup_error")))
            }
        }
    }

    fun startLocalShell(tabId: String, cwd: String?, cols: Int = 80, rows: Int = 24): Map<String, Any?> {
        closeLocalShell(tabId)
        return runCatching {
            val nativeLibDir = File(ctx.applicationInfo.nativeLibraryDir)
            val useContainer = isContainerExtracted() &&
                (File(nativeLibDir, "libtawcroot.so").exists() || File(nativeLibDir, "libproot.so").exists())
            var isPty = false
            var usesPtyBridge = false
            var modeTag = "android-sh"
            var effectiveCwd = homeDir.absolutePath
            val pb = if (useContainer) {
                val requestedCwd = if (!cwd.isNullOrBlank() && cwd.startsWith("/")) cwd else "/root/workspace"
                val rawHostCwd = mapContainerWorkdirToHost(requestedCwd)
                effectiveCwd = if (rawHostCwd.isDirectory) requestedCwd else "/root/workspace"
                val shellBin = if (File(ubuntuRoot, "bin/bash").exists()) "/bin/bash" else "/bin/sh"
                val hasPtyBridge = File(shimsRoot, "pty-bridge.mjs").exists() && isSlotExtracted()
                val pair = when {
                    hasPtyBridge -> {
                        isPty = true
                        usesPtyBridge = true
                        buildProotProcess(
                            listOf(
                                "/usr/local/bin/node",
                                "/opt/shims/pty-bridge.mjs",
                                shellBin,
                                effectiveCwd,
                                cols.coerceIn(20, 400).toString(),
                                rows.coerceIn(8, 200).toString()
                            ),
                            effectiveCwd
                        )
                    }
                    isScriptPtySupported() -> {
                        isPty = true
                        buildProotProcess(listOf("/usr/bin/script", "-qfc", "$shellBin -i", "/dev/null"), effectiveCwd)
                    }
                    else -> {
                        buildProotProcess(listOf(shellBin, "-i"), effectiveCwd)
                    }
                }
                modeTag = "${pair.second}-ubuntu${if (isPty) "-pty" else ""}"
                pair.first
            } else {
                val dir = if (!cwd.isNullOrBlank() && File(cwd).isDirectory) File(cwd) else homeDir
                effectiveCwd = dir.absolutePath
                ProcessBuilder("/system/bin/sh")
                    .directory(dir)
                    .redirectErrorStream(true)
                    .also { p ->
                        p.environment().apply {
                            put("HOME", homeDir.absolutePath)
                            put("TERM", "xterm-256color")
                            put("DROID_BRIDGE_SOCKET", droidSocket.absolutePath)
                            put("DROID_BRIDGE_TOKEN", droidDaemon.bearerToken)
                        }
                    }
            }
            val proc = spawnProcess(pb)
            val session = ShellSession(proc = proc, usesPtyBridge = usesPtyBridge, cwd = effectiveCwd)
            val displaced = shells.put(tabId, session)
            if (displaced != null && displaced !== session) {
                runCatching { displaced.proc.outputStream.close() }
                worker.execute {
                    killSubprocessGroup(displaced.proc, graceMs = 200L)
                    runCatching { displaced.proc.inputStream.close() }
                }
            }
            worker.execute {
                val cbuf = CharArray(4096)
                var handshakeHandled = !usesPtyBridge
                var oscScanRemaining = 4096
                val pendingOsc = StringBuilder()
                val ptyMarker = "\u001b]777;gbmode;pty\u0007"
                val pipeMarker = "\u001b]777;gbmode;pipe\u0007"
                runCatching {
                    InputStreamReader(proc.inputStream, Charsets.UTF_8).use { reader ->
                        while (true) {
                            val n = reader.read(cbuf)
                            if (n <= 0) break
                            var chunk = String(cbuf, 0, n)
                            if (!handshakeHandled) {
                                pendingOsc.append(chunk)
                                val combined = pendingOsc.toString()
                                val hasPty = combined.contains(ptyMarker)
                                val hasPipe = combined.contains(pipeMarker)
                                if (hasPty || hasPipe) {
                                    handshakeHandled = true
                                    chunk = combined
                                        .replace(ptyMarker, "")
                                        .replace(pipeMarker, "")
                                    pendingOsc.clear()
                                    if (hasPipe) {
                                        emit("local_term_mode", mapOf("tabId" to tabId, "isPty" to false, "mode" to "pipe"))
                                    }
                                } else {
                                    oscScanRemaining -= n
                                    if (oscScanRemaining <= 0) {
                                        handshakeHandled = true
                                        chunk = combined
                                        pendingOsc.clear()
                                    } else {
                                        // Flush safe prefix immediately (e.g. PRoot stderr warnings) while
                                        // holding any trailing partial ESC sequence for the next read.
                                        val lastEsc = combined.lastIndexOf('\u001b')
                                        if (lastEsc >= 0 && combined.length - lastEsc <= 24) {
                                            chunk = combined.substring(0, lastEsc)
                                            pendingOsc.clear()
                                            pendingOsc.append(combined.substring(lastEsc))
                                        } else {
                                            chunk = combined
                                            pendingOsc.clear()
                                        }
                                    }
                                }
                            }
                            if (chunk.isNotEmpty()) {
                                enqueueLocalTermData(tabId, chunk, expectedSession = session)
                            }
                        }
                        if (pendingOsc.isNotEmpty()) {
                            enqueueLocalTermData(tabId, pendingOsc.toString(), expectedSession = session)
                            pendingOsc.clear()
                        }
                    }
                }
                runCatching { proc.outputStream.close() }
                val exit = runCatching { proc.waitFor() }.getOrDefault(0)
                flushLocalTermDataFor(tabId, expectedSession = session, exitCode = exit)
            }
            mapOf(
                "ok" to true,
                "tabId" to tabId,
                "isPty" to isPty,
                "supportsResize" to usesPtyBridge,
                "mode" to modeTag,
                "cwd" to effectiveCwd
            )
        }.getOrElse { mapOf("ok" to false, "error" to (it.message ?: "shell_failed")) }
    }

    fun writeLocalShell(tabId: String, input: String): Boolean {
        val session = shells[tabId] ?: return false
        return runCatching {
            synchronized(session.proc.outputStream) {
                session.proc.outputStream.write(input.toByteArray(Charsets.UTF_8))
                session.proc.outputStream.flush()
            }
            true
        }.getOrDefault(false)
    }

    fun resizeLocalShell(tabId: String, cols: Int, rows: Int): Boolean {
        val session = shells[tabId] ?: return false
        if (!session.usesPtyBridge) return false
        val safeCols = cols.coerceIn(20, 400)
        val safeRows = rows.coerceIn(8, 200)
        val seq = "\u001b]777;gbresize;$safeCols;$safeRows\u0007"
        return writeLocalShell(tabId, seq)
    }

    fun signalLocalShell(tabId: String, signal: String): Boolean {
        val session = shells[tabId] ?: return false
        val cleanSig = if (signal.equals("SIGTERM", ignoreCase = true)) "SIGTERM" else "SIGINT"
        // Deliver SIGTERM directly via OS signal so a blocked stdin pipe can never deadlock termination!
        if (cleanSig == "SIGTERM") {
            extractProcessPid(session.proc)?.let { pid ->
                if (pid > 1) return runCatching { Os.kill(pid, 15); true }.getOrDefault(false)
            }
            return runCatching { session.proc.destroy(); true }.getOrDefault(false)
        }
        if (session.usesPtyBridge) {
            return writeLocalShell(tabId, "\u001b]777;gbsignal;$cleanSig\u0007")
        }
        return writeLocalShell(tabId, "\u0003")
    }

    fun closeLocalShell(tabId: String) {
        shells.remove(tabId)?.let { session ->
            synchronized(termPendingLock) {
                termPendingBuffers.remove(tabId)
            }
            // Close stdin & signal the whole subprocess group so pty-bridge / bash / grandchildren
            // exit cleanly without leaking orphan servers, pipe FDs, or blocked reader threads!
            runCatching { session.proc.outputStream.close() }
            worker.execute {
                killSubprocessGroup(session.proc, graceMs = 280L)
                runCatching { session.proc.inputStream.close() }
            }
        }
    }

    fun closeAllLocalShells() {
        shells.keys.toList().forEach { closeLocalShell(it) }
    }

    fun dispose() {
        networkCallback?.let { cb ->
            runCatching {
                val cm = ctx.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
                cm?.unregisterNetworkCallback(cb)
            }
        }
        networkCallback = null
        networkCallbackRegistered.set(false)
        stopEngineSync()
        closeAllLocalShells()
        phoneDaemon.stop()
        droidDaemon.stop()
    }

    private fun sendProgress(
        stage: String,
        percent: Int,
        message: String,
        extra: Map<String, Any?> = emptyMap(),
        force: Boolean = false
    ) {
        val now = System.currentTimeMillis()
        val shouldEmit = synchronized(progressLock) {
            val isEdge = force || percent <= 0 || percent >= 100 || stage != lastProgressStage
            val elapsed = now - lastProgressAtMs
            if (isEdge || elapsed >= 180L || (percent != lastProgressPct && elapsed >= 120L)) {
                lastProgressStage = stage
                lastProgressPct = percent
                lastProgressAtMs = now
                true
            } else {
                false
            }
        }
        if (shouldEmit) {
            val payload = LinkedHashMap<String, Any?>(4 + extra.size)
            payload["stage"] = stage
            payload["percent"] = percent
            payload["message"] = message
            if (extra.isNotEmpty()) payload.putAll(extra)
            emit("runtime_progress", payload)
        }
    }

    companion object {
        private const val TAG = "GrassBagRuntime"
        const val LOCAL_DSH_PORT = 13080
        private const val PACKED_LOCAL_TOKENS_KEY = "local_runtime_tokens_v1"
        internal const val MAX_BACKUP_ENTRIES = 4096
        internal const val MAX_BACKUP_SINGLE_ENTRY_BYTES = 16L * 1024L * 1024L
        internal const val MAX_BACKUP_TOTAL_BYTES = 96L * 1024L * 1024L

        private val ALWAYS_DISABLED_ANDROID_PLUGINS = listOf(
            "otel",
            "session-telemetry-otel",
            "desktop-product-telemetry",
            "product-analytics",
            "office-kit",
            "skill-office",
            "client-hmr",
            "hmr",
            "pwsh-sandbox",
            "open-in-app",
            "ui-open-in-app",
            "harness-dev-context",
            "directory-picker"
        )

        // Slim native Android profile: disables browser-only UI modules plus heavy desktop-only
        // subtrees (`cordis-inspect-providers` 842 KB api-catalog, `preset-cordis` 33 entries,
        // `preset-ptc` 34 entries) while keeping `ptc-runtime` enabled (required by BOTH the
        // built-in `standard` preset and `standard`-based local presets like `lcs` for
        // `workflow-ptc` / `tool-workflow`) plus 100% of GrassBag native features (standard/minimal/
        // local presets, plugin-manager, cordis-host-runner, deliverables, schedules, mcp-manager,
        // llm-pi-ai, dsh-gbridge). Full Web UI mode re-enables all of them!
        private val SLIM_NATIVE_DISABLED_BROWSER_PLUGINS = listOf(
            "modules",
            "resources",
            "cordis-client-runner",
            "cordis-inspect-providers",
            "preset-cordis",
            "preset-ptc",
            "message-quotes",
            "entry-customization",
            "ui-agent-preset",
            "ui-agent-team",
            "ui-account-notifications",
            "ui-approval",
            "ui-attachment",
            "ui-brand-official",
            "ui-commands",
            "ui-context-menu",
            "ui-cordis",
            "ui-file-actions",
            "ui-file-drag",
            "ui-goal",
            "ui-input-trigger",
            "ui-jobs",
            "ui-layout",
            "ui-message-feedback",
            "ui-model-selection",
            "ui-permission",
            "ui-plan",
            "ui-reference",
            "ui-renderer",
            "ui-schedule",
            "ui-secret-mask",
            "ui-session",
            "ui-settings",
            "ui-settings-agent-loop",
            "ui-settings-models",
            "ui-settings-plugin-inventory",
            "ui-settings-plugins",
            "ui-settings-session-log",
            "ui-settings-shell",
            "ui-settings-subagent",
            "ui-settings-web-search",
            "ui-shortcuts",
            "ui-sidebar",
            "ui-sidebar-browser",
            "ui-sidebar-documentpreview",
            "ui-sidebar-files",
            "ui-sidebar-right",
            "ui-sidebar-terminal",
            "ui-skill",
            "ui-subagent",
            "ui-theme",
            "ui-tool",
            "ui-trajectory",
            "ui-user-questions",
            "ui-workflow-run",
            "ui-workspace"
        )

        private val DSH_WEB_URL_REGEX = Regex("""https?://127\.0\.0\.1:\d+/\?token=[^\s\u001b"'<>)]+""")
        private val TOKEN_QUERY_REGEX = Regex("""([?&]token=)[^\s&"'#]+""", RegexOption.IGNORE_CASE)
        private val GROUP_GID_REGEX = Regex(""":x:(\d+):""")
        private val WHITESPACE_REGEX = Regex("""\s+""")
        private val DIGITS_REGEX = Regex("""\d+""")

        @Volatile
        private var instance: RuntimeController? = null

        private val bgPrewarmStarted = AtomicBoolean(false)

        fun getInstance(appContext: Context, vault: KeystoreVault): RuntimeController {
            return instance ?: synchronized(this) {
                val app = (appContext.applicationContext as? Application)
                    ?: (appContext as? Application)
                    ?: error("RuntimeController requires an Application context")
                instance ?: RuntimeController(app, vault).also { instance = it }
            }
        }

        fun ensureForegroundServiceIfRunning(appContext: Context) {
            instance?.ensureForegroundServiceIfRunning()
        }

        fun onActivityBackgrounded(appContext: Context) {
            instance?.onActivityBackgrounded()
        }

        fun peekOwnsForegroundService(): Boolean = instance?.ownsForegroundService() == true

        fun peekBridgeToken(): String? = instance?.bridgeToken

        fun peekInstance(): RuntimeController? = instance

        /**
         * Off-main-thread entrypoint for `GrassBagApplication.onCreate()` / `MainActivity.onCreate()`
         * so Keystore, SharedPreferences, socket daemons, and DSH container startup never block
         * the first Flutter frame.
         */
        fun prewarmInBackground(appContext: Context) {
            if (!bgPrewarmStarted.compareAndSet(false, true)) return
            val appCtx = appContext.applicationContext
            Thread({
                runCatching {
                    // Read tiny `gb_native_ui_v1` (< 200B) first so cold prewarm avoids parsing
                    // `FlutterSharedPreferences.xml`; fall back only on first upgrade before sync.
                    val fastHostId = appCtx
                        .getSharedPreferences("gb_native_ui_v1", Context.MODE_PRIVATE)
                        .getString("activeHostId", null)
                    val savedHostId = if (!fastHostId.isNullOrBlank()) {
                        fastHostId
                    } else {
                        val savedPrefsRaw = appCtx
                            .getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
                            .getString("flutter.grassbag_app_prefs_v2", null)
                        savedPrefsRaw?.let {
                            runCatching { JSONObject(it).optString("activeHostId", "local") }.getOrNull()
                        } ?: "local"
                    }
                    val vault = KeystoreVault.getInstance(appCtx)
                    val controller = getInstance(appCtx, vault)
                    if (savedHostId == "local" || savedHostId.isBlank()) {
                        controller.prewarmIfReadySync()
                    } else {
                        Log.i(TAG, "prewarmInBackground: activeHostId=$savedHostId (remote), skipping local DSH prewarm")
                    }
                }.onFailure {
                    Log.w(TAG, "prewarmInBackground failed: ${it.message}")
                }
            }, "GrassBag-Prewarm").apply {
                isDaemon = true
                start()
            }
        }

        internal enum class HostClassification {
            PUBLIC_OR_OTHER,
            LOOPBACK,
            UNSPECIFIED,
            LINK_LOCAL_OR_METADATA,
            PRIVATE_OR_RESERVED,
            INVALID,
        }

        internal data class ValidatedHttpTarget(
            val hostClass: HostClassification,
            val resolvedAddresses: List<InetAddress>,
        )

        private val CLOUD_METADATA_HOSTS = setOf(
            "metadata.google.internal",
            "metadata.goog",
            "metadata.azure.internal",
        )

        private fun containsControlChar(s: String): Boolean {
            var i = 0
            while (i < s.length) {
                val cp = s.codePointAt(i)
                if (cp < 0x20 || cp == 0x7F || Character.getType(cp) == Character.CONTROL.toInt()) {
                    return true
                }
                i += Character.charCount(cp)
            }
            return false
        }

        private fun parseIpv4Part(part: String): Long? {
            if (part.isEmpty()) return null
            return when {
                part.startsWith("0x", ignoreCase = true) -> {
                    val hex = part.substring(2)
                    if (hex.isEmpty() || hex.length > 8 || !hex.all { it in '0'..'9' || it in 'a'..'f' || it in 'A'..'F' }) {
                        null
                    } else {
                        hex.toLongOrNull(16)
                    }
                }
                part.length > 1 && part[0] == '0' -> {
                    if (!part.all { it in '0'..'7' }) null else part.toLongOrNull(8)
                }
                else -> {
                    if (!part.all { it in '0'..'9' }) null else part.toLongOrNull(10)
                }
            }
        }

        private fun parseIpv4Literal(host: String): ByteArray? {
            if (host.isEmpty() || host.startsWith('.') || host.endsWith('.')) return null
            val parts = host.split('.')
            if (parts.isEmpty() || parts.size > 4) return null
            val values = LongArray(parts.size)
            for (i in parts.indices) {
                val v = parseIpv4Part(parts[i]) ?: return null
                if (v < 0L) return null
                values[i] = v
            }
            val addr32: Long = when (values.size) {
                1 -> {
                    if (values[0] > 0xFFFFFFFFL) return null
                    values[0]
                }
                2 -> {
                    if (values[0] > 0xFFL || values[1] > 0xFFFFFFL) return null
                    (values[0] shl 24) or values[1]
                }
                3 -> {
                    if (values[0] > 0xFFL || values[1] > 0xFFL || values[2] > 0xFFFFL) return null
                    (values[0] shl 24) or (values[1] shl 16) or values[2]
                }
                4 -> {
                    if (values.any { it > 0xFFL }) return null
                    (values[0] shl 24) or (values[1] shl 16) or (values[2] shl 8) or values[3]
                }
                else -> return null
            }
            return byteArrayOf(
                ((addr32 ushr 24) and 0xFFL).toByte(),
                ((addr32 ushr 16) and 0xFFL).toByte(),
                ((addr32 ushr 8) and 0xFFL).toByte(),
                (addr32 and 0xFFL).toByte(),
            )
        }

        private fun parseStrictDottedIpv4(host: String): ByteArray? {
            val parts = host.split('.')
            if (parts.size != 4) return null
            val out = ByteArray(4)
            for (i in 0 until 4) {
                val p = parts[i]
                if (p.isEmpty() || p.length > 3 || !p.all { it in '0'..'9' }) return null
                val v = p.toIntOrNull() ?: return null
                if (v !in 0..255) return null
                out[i] = v.toByte()
            }
            return out
        }

        private fun parseIpv6Literal(raw: String): ByteArray? {
            val addr = raw.substringBefore('%')
            if (addr.isEmpty()) return null
            val doubleColonIdx = addr.indexOf("::")
            if (doubleColonIdx >= 0 && addr.indexOf("::", doubleColonIdx + 2) >= 0) return null

            val leftTokens: List<String>
            val rightTokens: List<String>
            if (doubleColonIdx >= 0) {
                val leftStr = addr.substring(0, doubleColonIdx)
                val rightStr = addr.substring(doubleColonIdx + 2)
                leftTokens = if (leftStr.isEmpty()) emptyList() else leftStr.split(':')
                rightTokens = if (rightStr.isEmpty()) emptyList() else rightStr.split(':')
            } else {
                leftTokens = addr.split(':')
                rightTokens = emptyList()
            }

            fun parseGroupTokens(tokens: List<String>, allowEmbeddedIpv4: Boolean): List<Int>? {
                val groups = ArrayList<Int>(tokens.size + 1)
                for (i in tokens.indices) {
                    val tok = tokens[i]
                    if (tok.isEmpty()) return null
                    if (tok.contains('.')) {
                        if (!allowEmbeddedIpv4 || i != tokens.lastIndex) return null
                        val v4 = parseStrictDottedIpv4(tok) ?: return null
                        groups.add(((v4[0].toInt() and 0xFF) shl 8) or (v4[1].toInt() and 0xFF))
                        groups.add(((v4[2].toInt() and 0xFF) shl 8) or (v4[3].toInt() and 0xFF))
                    } else {
                        if (tok.length > 4 || !tok.all { it in '0'..'9' || it in 'a'..'f' || it in 'A'..'F' }) {
                            return null
                        }
                        groups.add(tok.toInt(16))
                    }
                }
                return groups
            }

            val leftGroups = parseGroupTokens(leftTokens, allowEmbeddedIpv4 = doubleColonIdx < 0) ?: return null
            val rightGroups = parseGroupTokens(rightTokens, allowEmbeddedIpv4 = true) ?: return null

            val fullGroups = IntArray(8)
            if (doubleColonIdx >= 0) {
                val totalPresent = leftGroups.size + rightGroups.size
                if (totalPresent >= 8) return null
                for (i in leftGroups.indices) fullGroups[i] = leftGroups[i]
                val rightStart = 8 - rightGroups.size
                for (i in rightGroups.indices) fullGroups[rightStart + i] = rightGroups[i]
            } else {
                if (leftGroups.size != 8) return null
                for (i in 0 until 8) fullGroups[i] = leftGroups[i]
            }

            val out = ByteArray(16)
            for (i in 0 until 8) {
                out[i * 2] = ((fullGroups[i] ushr 8) and 0xFF).toByte()
                out[i * 2 + 1] = (fullGroups[i] and 0xFF).toByte()
            }
            return out
        }

        private fun classifyIpv4Bytes(v4: ByteArray): HostClassification {
            val b0 = v4[0].toInt() and 0xFF
            val b1 = v4[1].toInt() and 0xFF
            val b2 = v4[2].toInt() and 0xFF
            val b3 = v4[3].toInt() and 0xFF
            return when {
                b0 == 169 && b1 == 254 -> HostClassification.LINK_LOCAL_OR_METADATA
                // Alibaba Cloud IMDS (100.100.100.200, inside CGNAT 100.64.0.0/10)
                b0 == 100 && b1 == 100 && b2 == 100 && b3 == 200 -> HostClassification.LINK_LOCAL_OR_METADATA
                b0 == 127 -> HostClassification.LOOPBACK
                b0 == 0 -> HostClassification.UNSPECIFIED
                // RFC 1918 Private-Use: 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16
                b0 == 10 -> HostClassification.PRIVATE_OR_RESERVED
                b0 == 172 && b1 in 16..31 -> HostClassification.PRIVATE_OR_RESERVED
                b0 == 192 && b1 == 168 -> HostClassification.PRIVATE_OR_RESERVED
                // RFC 6598 Shared Address Space (CGNAT): 100.64.0.0/10
                b0 == 100 && b1 in 64..127 -> HostClassification.PRIVATE_OR_RESERVED
                // IETF Protocol Assignments: 192.0.0.0/24
                b0 == 192 && b1 == 0 && b2 == 0 -> HostClassification.PRIVATE_OR_RESERVED
                // Documentation (TEST-NET-1/2/3): 192.0.2.0/24, 198.51.100.0/24, 203.0.113.0/24
                b0 == 192 && b1 == 0 && b2 == 2 -> HostClassification.PRIVATE_OR_RESERVED
                b0 == 198 && b1 == 51 && b2 == 100 -> HostClassification.PRIVATE_OR_RESERVED
                b0 == 203 && b1 == 0 && b2 == 113 -> HostClassification.PRIVATE_OR_RESERVED
                // 6to4 Relay Anycast (deprecated): 192.88.99.0/24
                b0 == 192 && b1 == 88 && b2 == 99 -> HostClassification.PRIVATE_OR_RESERVED
                // Benchmarking: 198.18.0.0/15
                b0 == 198 && (b1 == 18 || b1 == 19) -> HostClassification.PRIVATE_OR_RESERVED
                // Multicast (224.0.0.0/4) & Reserved / Limited Broadcast (240.0.0.0/4)
                b0 >= 224 -> HostClassification.PRIVATE_OR_RESERVED
                else -> HostClassification.PUBLIC_OR_OTHER
            }
        }

        private fun classifyIpv6Bytes(v6: ByteArray): HostClassification {
            if (v6.all { it == 0.toByte() }) return HostClassification.UNSPECIFIED
            if ((0 until 15).all { v6[it] == 0.toByte() } && v6[15] == 1.toByte()) {
                return HostClassification.LOOPBACK
            }
            val b0 = v6[0].toInt() and 0xFF
            val b1 = v6[1].toInt() and 0xFF
            val b2 = v6[2].toInt() and 0xFF
            val b3 = v6[3].toInt() and 0xFF
            val b4 = v6[4].toInt() and 0xFF
            val b5 = v6[5].toInt() and 0xFF

            // Link-Local fe80::/10
            if (b0 == 0xFE && (b1 and 0xC0) == 0x80) {
                return HostClassification.LINK_LOCAL_OR_METADATA
            }
            // AWS IPv6 IMDS fd00:ec2::254 (inside ULA fc00::/7)
            if (b0 == 0xFD && b1 == 0x00 && b2 == 0x0E && b3 == 0xC2 &&
                (4 until 14).all { v6[it] == 0.toByte() } &&
                (v6[14].toInt() and 0xFF) == 0x02 &&
                (v6[15].toInt() and 0xFF) == 0x54
            ) {
                return HostClassification.LINK_LOCAL_OR_METADATA
            }
            // IPv4-mapped ::ffff:0:0/96
            if ((0 until 10).all { v6[it] == 0.toByte() } && v6[10] == 0xFF.toByte() && v6[11] == 0xFF.toByte()) {
                return classifyIpv4Bytes(v6.copyOfRange(12, 16))
            }
            // IPv4-translated (SIIT) ::ffff:0:0:0/96
            if ((0 until 8).all { v6[it] == 0.toByte() } &&
                v6[8] == 0xFF.toByte() && v6[9] == 0xFF.toByte() &&
                v6[10] == 0.toByte() && v6[11] == 0.toByte()
            ) {
                return classifyIpv4Bytes(v6.copyOfRange(12, 16))
            }
            // IPv4-compatible ::/96 (deprecated)
            if ((0 until 12).all { v6[it] == 0.toByte() }) {
                return classifyIpv4Bytes(v6.copyOfRange(12, 16))
            }
            // NAT64 Well-Known Prefix 64:ff9b::/96
            if (b0 == 0x00 && b1 == 0x64 && b2 == 0xFF && b3 == 0x9B &&
                (4 until 12).all { v6[it] == 0.toByte() }
            ) {
                val embedded = classifyIpv4Bytes(v6.copyOfRange(12, 16))
                return if (embedded == HostClassification.LINK_LOCAL_OR_METADATA) {
                    HostClassification.LINK_LOCAL_OR_METADATA
                } else {
                    HostClassification.PRIVATE_OR_RESERVED
                }
            }
            // NAT64 Local-Use Prefix 64:ff9b:1::/48 (covers 64:ff9b:1::/96)
            if (b0 == 0x00 && b1 == 0x64 && b2 == 0xFF && b3 == 0x9B && b4 == 0x00 && b5 == 0x01) {
                if ((6 until 12).all { v6[it] == 0.toByte() } &&
                    classifyIpv4Bytes(v6.copyOfRange(12, 16)) == HostClassification.LINK_LOCAL_OR_METADATA
                ) {
                    return HostClassification.LINK_LOCAL_OR_METADATA
                }
                return HostClassification.PRIVATE_OR_RESERVED
            }
            // 6to4 2002::/16 (embeds IPv4 in bytes 2..5)
            if (b0 == 0x20 && b1 == 0x02) {
                val embedded = classifyIpv4Bytes(v6.copyOfRange(2, 6))
                return if (embedded == HostClassification.LINK_LOCAL_OR_METADATA) {
                    HostClassification.LINK_LOCAL_OR_METADATA
                } else {
                    HostClassification.PRIVATE_OR_RESERVED
                }
            }
            // Teredo 2001:0000::/32 (embeds bitwise-inverted IPv4 in bytes 12..15)
            if (b0 == 0x20 && b1 == 0x01 && b2 == 0x00 && b3 == 0x00) {
                val invertedV4 = byteArrayOf(
                    (v6[12].toInt() xor 0xFF).toByte(),
                    (v6[13].toInt() xor 0xFF).toByte(),
                    (v6[14].toInt() xor 0xFF).toByte(),
                    (v6[15].toInt() xor 0xFF).toByte(),
                )
                val embedded = classifyIpv4Bytes(invertedV4)
                return if (embedded == HostClassification.LINK_LOCAL_OR_METADATA) {
                    HostClassification.LINK_LOCAL_OR_METADATA
                } else {
                    HostClassification.PRIVATE_OR_RESERVED
                }
            }
            // Unique Local Address (ULA) fc00::/7
            if ((b0 and 0xFE) == 0xFC) {
                return HostClassification.PRIVATE_OR_RESERVED
            }
            // Site-Local (deprecated) fec0::/10
            if (b0 == 0xFE && (b1 and 0xC0) == 0xC0) {
                return HostClassification.PRIVATE_OR_RESERVED
            }
            // Multicast ff00::/8
            if (b0 == 0xFF) {
                return HostClassification.PRIVATE_OR_RESERVED
            }
            // Discard-Only 100::/64 (RFC 6666)
            if (b0 == 0x01 && b1 == 0x00 && (2 until 8).all { v6[it] == 0.toByte() }) {
                return HostClassification.PRIVATE_OR_RESERVED
            }
            // Documentation 2001:db8::/32 (RFC 3849)
            if (b0 == 0x20 && b1 == 0x01 && b2 == 0x0D && b3 == 0xB8) {
                return HostClassification.PRIVATE_OR_RESERVED
            }
            // Benchmarking 2001:2::/48 (RFC 5180)
            if (b0 == 0x20 && b1 == 0x01 && b2 == 0x00 && b3 == 0x02 && b4 == 0x00 && b5 == 0x00) {
                return HostClassification.PRIVATE_OR_RESERVED
            }
            // ORCHID / ORCHIDv2 2001:10::/28, 2001:20::/28
            if (b0 == 0x20 && b1 == 0x01 && b2 == 0x00 && ((b3 and 0xF0) == 0x10 || (b3 and 0xF0) == 0x20)) {
                return HostClassification.PRIVATE_OR_RESERVED
            }
            // IANA Reserved ::/8 (excluding already-handled prefixes) & fe00::/9
            if (b0 == 0x00 || (b0 == 0xFE && b1 < 0x80)) {
                return HostClassification.PRIVATE_OR_RESERVED
            }
            return HostClassification.PUBLIC_OR_OTHER
        }

        internal fun classifyInetAddress(address: InetAddress): HostClassification {
            val bytes = address.address
            return when (bytes.size) {
                4 -> classifyIpv4Bytes(bytes)
                16 -> classifyIpv6Bytes(bytes)
                else -> HostClassification.INVALID
            }
        }

        private fun parseIpLiteralBytes(rawHost: String?): ByteArray? {
            val trimmed = rawHost?.trim() ?: return null
            if (trimmed.isEmpty()) return null
            val isBracketed = trimmed.startsWith('[') && trimmed.endsWith(']')
            val unbracketed = if (isBracketed) trimmed.substring(1, trimmed.length - 1) else trimmed
            val normalized = unbracketed.trimEnd('.').lowercase(Locale.ROOT)
            if (normalized.isEmpty()) return null
            if (isBracketed || normalized.contains(':')) {
                return parseIpv6Literal(normalized)
            }
            return parseIpv4Literal(normalized)
        }

        internal fun classifyHttpHost(rawHost: String?): HostClassification {
            val trimmed = rawHost?.trim()
            if (trimmed.isNullOrEmpty() || trimmed.any { it.isWhitespace() } || containsControlChar(trimmed)) {
                return HostClassification.INVALID
            }
            if (trimmed.contains('/') || trimmed.contains('\\') || trimmed.contains('@')) {
                return HostClassification.INVALID
            }
            val isBracketed = trimmed.startsWith('[') && trimmed.endsWith(']')
            val unbracketed = if (isBracketed) trimmed.substring(1, trimmed.length - 1) else trimmed
            val normalized = unbracketed.trimEnd('.').lowercase(Locale.ROOT)
            if (normalized.isEmpty()) return HostClassification.INVALID

            if (normalized in CLOUD_METADATA_HOSTS) {
                return HostClassification.LINK_LOCAL_OR_METADATA
            }
            if (normalized == "localhost" || normalized.endsWith(".localhost") ||
                normalized == "ip6-localhost" || normalized == "ip6-loopback"
            ) {
                return HostClassification.LOOPBACK
            }
            if (isBracketed || normalized.contains(':')) {
                val v6 = parseIpv6Literal(normalized) ?: return HostClassification.INVALID
                return classifyIpv6Bytes(v6)
            }
            val v4 = parseIpv4Literal(normalized)
            if (v4 != null) {
                return classifyIpv4Bytes(v4)
            }
            if (normalized.split('.').all { it.isNotEmpty() && it.all { c -> c in '0'..'9' } }) {
                return HostClassification.INVALID
            }
            return HostClassification.PUBLIC_OR_OTHER
        }

        private fun enforceHostClassificationPolicy(
            hostClass: HostClassification,
            allowLoopback: Boolean,
            allowPrivate: Boolean,
            fromDns: Boolean = false,
        ) {
            when (hostClass) {
                HostClassification.INVALID -> throw java.io.IOException(
                    if (fromDns) "下载地址解析出无效 IP" else "下载地址主机名无效"
                )
                HostClassification.LINK_LOCAL_OR_METADATA -> throw java.io.IOException(
                    if (fromDns) "拒绝访问解析到链路本地或云元数据地址的域名" else "拒绝访问链路本地或云元数据地址"
                )
                HostClassification.UNSPECIFIED -> throw java.io.IOException(
                    if (fromDns) "拒绝访问解析到未指定地址的域名" else "拒绝访问未指定地址"
                )
                HostClassification.PRIVATE_OR_RESERVED -> {
                    if (!allowPrivate) {
                        throw java.io.IOException(
                            if (fromDns) "拒绝访问解析到私网或保留地址的域名" else "拒绝访问私网或保留地址"
                        )
                    }
                }
                HostClassification.LOOPBACK -> {
                    if (!allowLoopback) {
                        throw java.io.IOException(
                            if (fromDns) "拒绝访问解析到本机回环地址的域名" else "拒绝从非回环源访问本机回环地址"
                        )
                    }
                }
                HostClassification.PUBLIC_OR_OTHER -> Unit
            }
        }

        internal fun resolveValidatedHttpDownloadTarget(
            url: URL,
            allowLoopback: Boolean,
            allowPrivate: Boolean = false,
            dnsLookup: (String) -> Array<InetAddress> = { InetAddress.getAllByName(it) },
            resolveDns: Boolean = true,
        ): ValidatedHttpTarget {
            val proto = url.protocol.lowercase(Locale.ROOT)
            if (proto != "http" && proto != "https") {
                throw java.io.IOException("不支持的下载协议：$proto")
            }
            val authority = url.authority
            if (authority.isNullOrBlank() || authority.contains('\\') || authority.contains('/')) {
                throw java.io.IOException("下载地址包含非法 authority")
            }
            if (url.userInfo != null || authority.contains('@')) {
                throw java.io.IOException("拒绝包含 userInfo 凭据的下载地址")
            }
            val uri = runCatching { URI(url.toString()) }.getOrNull()
            if (uri != null) {
                val rawAuth = uri.rawAuthority
                if (rawAuth.isNullOrBlank() || rawAuth.contains('\\') || rawAuth.contains('/')) {
                    throw java.io.IOException("下载地址包含非法 authority")
                }
                if (uri.rawUserInfo != null || rawAuth.contains('@')) {
                    throw java.io.IOException("拒绝包含 userInfo 凭据的下载地址")
                }
                val uriHost = uri.host
                if (uriHost != null && !uriHost.equals(url.host, ignoreCase = true)) {
                    throw java.io.IOException("下载地址主机解析不一致，已拒绝")
                }
            }
            val hostClass = classifyHttpHost(url.host)
            enforceHostClassificationPolicy(
                hostClass = hostClass,
                allowLoopback = allowLoopback,
                allowPrivate = allowPrivate,
                fromDns = false,
            )
            if (!resolveDns) {
                return ValidatedHttpTarget(hostClass, emptyList())
            }
            val literalBytes = parseIpLiteralBytes(url.host)
            if (literalBytes != null) {
                return ValidatedHttpTarget(hostClass, listOf(InetAddress.getByAddress(literalBytes)))
            }
            val trimmedHost = url.host.trim()
            val unbracketed = if (trimmedHost.startsWith('[') && trimmedHost.endsWith(']')) {
                trimmedHost.substring(1, trimmedHost.length - 1)
            } else {
                trimmedHost
            }
            val lookupHost = unbracketed.trimEnd('.')
            val resolved = try {
                dnsLookup(lookupHost)
            } catch (t: Throwable) {
                throw java.io.IOException("下载地址 DNS 解析失败：$lookupHost", t)
            }
            if (resolved.isEmpty()) {
                throw java.io.IOException("下载地址 DNS 未返回有效 IP：$lookupHost")
            }
            var effectiveClass = hostClass
            for (addr in resolved) {
                val addrClass = classifyInetAddress(addr)
                enforceHostClassificationPolicy(
                    hostClass = addrClass,
                    allowLoopback = allowLoopback,
                    allowPrivate = allowPrivate,
                    fromDns = true,
                )
                if (addrClass == HostClassification.LOOPBACK) {
                    effectiveClass = HostClassification.LOOPBACK
                } else if (addrClass == HostClassification.PRIVATE_OR_RESERVED &&
                    effectiveClass != HostClassification.LOOPBACK
                ) {
                    effectiveClass = HostClassification.PRIVATE_OR_RESERVED
                }
            }
            return ValidatedHttpTarget(effectiveClass, resolved.toList())
        }

        internal fun validateHttpDownloadTarget(
            url: URL,
            allowLoopback: Boolean,
            allowPrivate: Boolean = false,
            dnsLookup: (String) -> Array<InetAddress> = { InetAddress.getAllByName(it) },
            resolveDns: Boolean = true,
        ): HostClassification {
            return resolveValidatedHttpDownloadTarget(
                url = url,
                allowLoopback = allowLoopback,
                allowPrivate = allowPrivate,
                dnsLookup = dnsLookup,
                resolveDns = resolveDns,
            ).hostClass
        }

        internal fun validateRestoredRuntimeMirrorUrl(rawUrl: String): String? {
            if (rawUrl.isEmpty() || containsControlChar(rawUrl)) return null
            val clean = rawUrl.trim().trimEnd('/')
            if (clean.isEmpty()) return null
            val preQuery = clean.substringBefore('?').substringBefore('#')
            if (preQuery.contains('\\')) return null
            val parsed = runCatching { URL(clean) }.getOrNull() ?: return null
            if (!parsed.protocol.equals("https", ignoreCase = true)) return null
            val uri = runCatching { URI(clean) }.getOrNull() ?: return null
            if (uri.host.isNullOrBlank()) return null
            val hostClass = runCatching {
                validateHttpDownloadTarget(
                    url = parsed,
                    allowLoopback = false,
                    allowPrivate = false,
                    resolveDns = false,
                )
            }.getOrNull() ?: return null
            if (hostClass != HostClassification.PUBLIC_OR_OTHER) return null
            return clean
        }

        private fun parseRawInitialDownloadUrl(rawUrl: String): URL {
            if (containsControlChar(rawUrl)) {
                throw java.io.IOException("下载地址包含非法控制字符")
            }
            val trimmed = rawUrl.trim()
            if (trimmed.isEmpty()) {
                throw java.io.IOException("下载地址不能为空")
            }
            val preQuery = trimmed.substringBefore('?').substringBefore('#')
            if (preQuery.contains('\\')) {
                throw java.io.IOException("拒绝含反斜杠混淆的下载地址")
            }
            return URL(trimmed)
        }

        internal fun validateInitialHttpDownloadUrl(
            rawUrl: String,
            allowLoopback: Boolean? = null,
            allowPrivate: Boolean = false,
            dnsLookup: (String) -> Array<InetAddress> = { InetAddress.getAllByName(it) },
        ): Pair<URL, Boolean> {
            val url = parseRawInitialDownloadUrl(rawUrl)
            val literalClass = classifyHttpHost(url.host)
            val effectiveAllowLoopback = allowLoopback ?: (literalClass == HostClassification.LOOPBACK)
            val hostClass = validateHttpDownloadTarget(
                url = url,
                allowLoopback = effectiveAllowLoopback,
                allowPrivate = allowPrivate,
                dnsLookup = dnsLookup,
            )
            return url to (hostClass == HostClassification.LOOPBACK)
        }

        private fun resolveRedirectUrlSyntaxAndScheme(
            currentUrl: URL,
            rawLocation: String?,
            requireHttps: Boolean = false,
        ): URL {
            if (rawLocation == null || containsControlChar(rawLocation)) {
                throw java.io.IOException("重定向 Location 缺失或包含非法控制字符")
            }
            val trimmed = rawLocation.trim()
            if (trimmed.isEmpty()) {
                throw java.io.IOException("重定向缺少 Location 头")
            }
            val preQuery = trimmed.substringBefore('?').substringBefore('#')
            if (preQuery.contains('\\')) {
                throw java.io.IOException("拒绝含反斜杠混淆的重定向地址")
            }
            val resolved = URL(currentUrl, trimmed)
            val currentProto = currentUrl.protocol.lowercase(Locale.ROOT)
            val nextProto = resolved.protocol.lowercase(Locale.ROOT)
            if (nextProto != "http" && nextProto != "https") {
                throw java.io.IOException("重定向目标协议不受支持：$nextProto")
            }
            if ((requireHttps || currentProto == "https") && nextProto != "https") {
                throw java.io.IOException("拒绝从 HTTPS 降级重定向至非加密协议：$nextProto")
            }
            return resolved
        }

        internal fun resolveValidatedRedirectUrl(
            currentUrl: URL,
            rawLocation: String?,
            originIsLoopback: Boolean,
            requireHttps: Boolean = false,
            allowPrivate: Boolean = false,
            dnsLookup: (String) -> Array<InetAddress> = { InetAddress.getAllByName(it) },
        ): URL {
            val resolved = resolveRedirectUrlSyntaxAndScheme(
                currentUrl = currentUrl,
                rawLocation = rawLocation,
                requireHttps = requireHttps,
            )
            validateHttpDownloadTarget(
                url = resolved,
                allowLoopback = originIsLoopback,
                allowPrivate = allowPrivate,
                dnsLookup = dnsLookup,
            )
            return resolved
        }

        internal class PinnedSocketFactory(
            private val pinnedAddresses: List<InetAddress>,
            private val delegate: SocketFactory = SocketFactory.getDefault(),
        ) : SocketFactory() {
            init {
                require(pinnedAddresses.isNotEmpty()) { "pinnedAddresses must not be empty" }
            }

            internal fun connectPinned(port: Int, timeoutMs: Int = 0): Socket {
                var lastError: java.io.IOException? = null
                for (addr in pinnedAddresses) {
                    val sock = delegate.createSocket()
                    try {
                        sock.connect(InetSocketAddress(addr, port), timeoutMs)
                        return sock
                    } catch (e: java.io.IOException) {
                        runCatching { sock.close() }
                        lastError = e
                    }
                }
                throw lastError ?: java.io.IOException("无法连接到已校验的固定 IP")
            }

            override fun createSocket(): Socket = object : Socket() {
                override fun connect(endpoint: SocketAddress) {
                    connect(endpoint, 0)
                }

                override fun connect(endpoint: SocketAddress, timeout: Int) {
                    val port = (endpoint as? InetSocketAddress)?.port
                        ?: throw java.io.IOException("不支持的连接地址类型")
                    super.connect(InetSocketAddress(pinnedAddresses.first(), port), timeout)
                }
            }

            override fun createSocket(host: String, port: Int): Socket =
                connectPinned(port)

            override fun createSocket(
                host: String,
                port: Int,
                localHost: InetAddress,
                localPort: Int,
            ): Socket {
                var lastError: java.io.IOException? = null
                for (addr in pinnedAddresses) {
                    val sock = delegate.createSocket()
                    try {
                        sock.bind(InetSocketAddress(localHost, localPort))
                        sock.connect(InetSocketAddress(addr, port))
                        return sock
                    } catch (e: java.io.IOException) {
                        runCatching { sock.close() }
                        lastError = e
                    }
                }
                throw lastError ?: java.io.IOException("无法连接到已校验的固定 IP")
            }

            override fun createSocket(host: InetAddress, port: Int): Socket =
                connectPinned(port)

            override fun createSocket(
                address: InetAddress,
                port: Int,
                localAddress: InetAddress,
                localPort: Int,
            ): Socket = createSocket(address.hostAddress ?: "", port, localAddress, localPort)
        }

        internal class PinnedSSLSocketFactory(
            private val delegate: SSLSocketFactory,
            private val expectedHost: String,
            private val pinnedAddresses: List<InetAddress>,
            private val tcpFactory: PinnedSocketFactory = PinnedSocketFactory(pinnedAddresses),
        ) : SSLSocketFactory() {
            init {
                require(pinnedAddresses.isNotEmpty()) { "pinnedAddresses must not be empty" }
            }

            private fun isPinnedPeer(addr: InetAddress?): Boolean {
                val peerBytes = addr?.address ?: return false
                return pinnedAddresses.any { it.address.contentEquals(peerBytes) }
            }

            internal fun configureSni(sslSocket: SSLSocket): SSLSocket {
                val params = sslSocket.sslParameters
                val unbracketed = if (expectedHost.startsWith('[') && expectedHost.endsWith(']')) {
                    expectedHost.substring(1, expectedHost.length - 1)
                } else {
                    expectedHost
                }
                val isIpLiteral = parseIpLiteralBytes(unbracketed) != null
                if (!isIpLiteral && unbracketed.isNotEmpty()) {
                    runCatching {
                        params.serverNames = listOf(SNIHostName(unbracketed))
                    }
                }
                params.endpointIdentificationAlgorithm = "HTTPS"
                sslSocket.sslParameters = params
                return sslSocket
            }

            private fun wrapConnectedSocket(rawSocket: Socket, port: Int, autoClose: Boolean): SSLSocket {
                val ssl = delegate.createSocket(rawSocket, expectedHost, port, autoClose) as SSLSocket
                return configureSni(ssl)
            }

            override fun getDefaultCipherSuites(): Array<String> = delegate.defaultCipherSuites

            override fun getSupportedCipherSuites(): Array<String> = delegate.supportedCipherSuites

            override fun createSocket(): Socket = PinnedDeferredSSLSocket(this, tcpFactory)

            override fun createSocket(s: Socket, host: String, port: Int, autoClose: Boolean): Socket {
                if (isPinnedPeer(s.inetAddress)) {
                    return wrapConnectedSocket(s, port, autoClose)
                }
                if (autoClose) {
                    runCatching { s.close() }
                }
                val pinnedRaw = tcpFactory.connectPinned(port)
                return wrapConnectedSocket(pinnedRaw, port, true)
            }

            override fun createSocket(host: String, port: Int): Socket {
                val raw = tcpFactory.connectPinned(port)
                return wrapConnectedSocket(raw, port, true)
            }

            override fun createSocket(
                host: String,
                port: Int,
                localHost: InetAddress,
                localPort: Int,
            ): Socket {
                val raw = tcpFactory.createSocket(host, port, localHost, localPort)
                return wrapConnectedSocket(raw, port, true)
            }

            override fun createSocket(host: InetAddress, port: Int): Socket {
                val raw = tcpFactory.connectPinned(port)
                return wrapConnectedSocket(raw, port, true)
            }

            override fun createSocket(
                address: InetAddress,
                port: Int,
                localAddress: InetAddress,
                localPort: Int,
            ): Socket {
                val raw = tcpFactory.createSocket(address, port, localAddress, localPort)
                return wrapConnectedSocket(raw, port, true)
            }

            private class PinnedDeferredSSLSocket(
                private val owner: PinnedSSLSocketFactory,
                private val tcpFactory: PinnedSocketFactory,
            ) : SSLSocket() {
                @Volatile
                private var active: SSLSocket? = null
                private var pendingSoTimeout: Int? = null
                private var pendingTcpNoDelay: Boolean? = null
                private var pendingKeepAlive: Boolean? = null
                private var pendingCipherSuites: Array<String>? = null
                private var pendingProtocols: Array<String>? = null
                private var pendingUseClientMode: Boolean? = null
                private var pendingNeedClientAuth: Boolean? = null
                private var pendingWantClientAuth: Boolean? = null
                private var pendingEnableSessionCreation: Boolean? = null
                private var pendingSslParameters: SSLParameters? = null
                private val pendingListeners = ArrayList<HandshakeCompletedListener>()
                @Volatile
                private var closedBeforeConnect = false

                private fun requireActive(): SSLSocket =
                    active ?: throw java.io.IOException("Pinned SSLSocket 尚未连接")

                override fun connect(endpoint: SocketAddress) {
                    connect(endpoint, 0)
                }

                override fun connect(endpoint: SocketAddress, timeout: Int) {
                    if (closedBeforeConnect) throw java.io.IOException("Socket 已关闭")
                    val port = (endpoint as? InetSocketAddress)?.port
                        ?: throw java.io.IOException("不支持的连接地址类型")
                    val raw = tcpFactory.connectPinned(port, timeout)
                    val ssl = owner.wrapConnectedSocket(raw, port, true)
                    pendingSoTimeout?.let { ssl.soTimeout = it }
                    pendingTcpNoDelay?.let { ssl.tcpNoDelay = it }
                    pendingKeepAlive?.let { ssl.keepAlive = it }
                    pendingCipherSuites?.let { ssl.enabledCipherSuites = it }
                    pendingProtocols?.let { ssl.enabledProtocols = it }
                    pendingUseClientMode?.let { ssl.useClientMode = it }
                    pendingNeedClientAuth?.let { ssl.needClientAuth = it }
                    pendingWantClientAuth?.let { ssl.wantClientAuth = it }
                    pendingEnableSessionCreation?.let { ssl.enableSessionCreation = it }
                    pendingSslParameters?.let {
                        ssl.sslParameters = it
                        owner.configureSni(ssl)
                    }
                    for (l in pendingListeners) {
                        ssl.addHandshakeCompletedListener(l)
                    }
                    active = ssl
                }

                override fun close() {
                    closedBeforeConnect = true
                    active?.close()
                }

                override fun isConnected(): Boolean = active?.isConnected == true
                override fun isClosed(): Boolean = active?.isClosed ?: closedBeforeConnect
                override fun getInputStream(): InputStream = requireActive().inputStream
                override fun getOutputStream(): java.io.OutputStream = requireActive().outputStream
                override fun getInetAddress(): InetAddress? = active?.inetAddress
                override fun getLocalAddress(): InetAddress = active?.localAddress ?: InetAddress.getLoopbackAddress()
                override fun getPort(): Int = active?.port ?: 0
                override fun getLocalPort(): Int = active?.localPort ?: -1
                override fun getRemoteSocketAddress(): SocketAddress? = active?.remoteSocketAddress
                override fun getLocalSocketAddress(): SocketAddress? = active?.localSocketAddress
                override fun shutdownInput() = requireActive().shutdownInput()
                override fun shutdownOutput() = requireActive().shutdownOutput()

                override fun setSoTimeout(timeout: Int) {
                    pendingSoTimeout = timeout
                    active?.soTimeout = timeout
                }

                override fun getSoTimeout(): Int = active?.soTimeout ?: (pendingSoTimeout ?: 0)

                override fun setTcpNoDelay(on: Boolean) {
                    pendingTcpNoDelay = on
                    active?.tcpNoDelay = on
                }

                override fun getTcpNoDelay(): Boolean = active?.tcpNoDelay ?: (pendingTcpNoDelay ?: false)

                override fun setKeepAlive(on: Boolean) {
                    pendingKeepAlive = on
                    active?.keepAlive = on
                }

                override fun getKeepAlive(): Boolean = active?.keepAlive ?: (pendingKeepAlive ?: false)

                override fun getSupportedCipherSuites(): Array<String> =
                    active?.supportedCipherSuites ?: owner.supportedCipherSuites

                override fun getEnabledCipherSuites(): Array<String> =
                    active?.enabledCipherSuites ?: (pendingCipherSuites ?: owner.defaultCipherSuites)

                override fun setEnabledCipherSuites(suites: Array<String>) {
                    pendingCipherSuites = suites
                    active?.enabledCipherSuites = suites
                }

                override fun getSupportedProtocols(): Array<String> =
                    active?.supportedProtocols ?: arrayOf("TLSv1.2", "TLSv1.3")

                override fun getEnabledProtocols(): Array<String> =
                    active?.enabledProtocols ?: (pendingProtocols ?: arrayOf("TLSv1.2", "TLSv1.3"))

                override fun setEnabledProtocols(protocols: Array<String>) {
                    pendingProtocols = protocols
                    active?.enabledProtocols = protocols
                }

                override fun getSession(): SSLSession = requireActive().session

                override fun addHandshakeCompletedListener(listener: HandshakeCompletedListener) {
                    val cur = active
                    if (cur != null) cur.addHandshakeCompletedListener(listener) else pendingListeners.add(listener)
                }

                override fun removeHandshakeCompletedListener(listener: HandshakeCompletedListener) {
                    active?.removeHandshakeCompletedListener(listener)
                    pendingListeners.remove(listener)
                }

                override fun startHandshake() = requireActive().startHandshake()

                override fun setUseClientMode(mode: Boolean) {
                    pendingUseClientMode = mode
                    active?.useClientMode = mode
                }

                override fun getUseClientMode(): Boolean = active?.useClientMode ?: (pendingUseClientMode ?: true)

                override fun setNeedClientAuth(need: Boolean) {
                    pendingNeedClientAuth = need
                    active?.needClientAuth = need
                }

                override fun getNeedClientAuth(): Boolean = active?.needClientAuth ?: (pendingNeedClientAuth ?: false)

                override fun setWantClientAuth(want: Boolean) {
                    pendingWantClientAuth = want
                    active?.wantClientAuth = want
                }

                override fun getWantClientAuth(): Boolean = active?.wantClientAuth ?: (pendingWantClientAuth ?: false)

                override fun setEnableSessionCreation(flag: Boolean) {
                    pendingEnableSessionCreation = flag
                    active?.enableSessionCreation = flag
                }

                override fun getEnableSessionCreation(): Boolean =
                    active?.enableSessionCreation ?: (pendingEnableSessionCreation ?: true)

                override fun getSSLParameters(): SSLParameters =
                    active?.sslParameters ?: (pendingSslParameters ?: SSLParameters())

                override fun setSSLParameters(params: SSLParameters) {
                    pendingSslParameters = params
                    active?.let {
                        it.sslParameters = params
                        owner.configureSni(it)
                    }
                }
            }
        }

        private fun selectProxyForDownload(url: URL, hostClass: HostClassification): Proxy {
            if (hostClass == HostClassification.LOOPBACK) return Proxy.NO_PROXY
            val uri = runCatching { url.toURI() }.getOrNull() ?: return Proxy.NO_PROXY
            return runCatching {
                ProxySelector.getDefault()?.select(uri)?.firstOrNull()
            }.getOrNull() ?: Proxy.NO_PROXY
        }

        internal fun openPinnedHttpConnection(
            url: URL,
            validated: ValidatedHttpTarget,
        ): HttpURLConnection {
            val proxy = selectProxyForDownload(url, validated.hostClass)
            if (proxy.type() != Proxy.Type.DIRECT) {
                return url.openConnection(proxy) as HttpURLConnection
            }
            val pinned = validated.resolvedAddresses
            if (url.protocol.equals("https", ignoreCase = true)) {
                val conn = url.openConnection(Proxy.NO_PROXY) as HttpsURLConnection
                if (pinned.isNotEmpty()) {
                    conn.sslSocketFactory = PinnedSSLSocketFactory(
                        delegate = conn.sslSocketFactory,
                        expectedHost = url.host,
                        pinnedAddresses = pinned,
                    )
                }
                return conn
            }
            // Direct HTTP: pin to validated IP literal while preserving original Host header.
            val isIpLiteral = parseIpLiteralBytes(url.host) != null
            if (isIpLiteral || pinned.isEmpty()) {
                return url.openConnection(Proxy.NO_PROXY) as HttpURLConnection
            }
            val pinnedAddr = pinned.first()
            val literalHost = if (pinnedAddr.address.size == 16) {
                "[${pinnedAddr.hostAddress}]"
            } else {
                pinnedAddr.hostAddress ?: url.host
            }
            val pinnedUrl = URL(url.protocol, literalHost, url.port, url.file)
            val hostHeader = if (url.port != -1) "${url.host}:${url.port}" else url.host
            return (pinnedUrl.openConnection(Proxy.NO_PROXY) as HttpURLConnection).apply {
                setRequestProperty("Host", hostHeader)
            }
        }

        internal fun normalizeSystemProxyUrl(rawHost: String?, port: Int): String? {
            if (port !in 1..65535) return null
            var host = rawHost?.trim().orEmpty()
            if (host.isEmpty()) return null
            // Strip accidental `http://` or `https://` scheme prefixes and trailing slashes so
            // local HTTP CONNECT proxies never produce malformed `http://https://...` or TLS-to-HTTP-proxy URLs.
            host = host.replace(Regex("^(?i)https?://"), "").trimEnd('/')
            if (host.isEmpty()) return null
            if (host.any { it.isWhitespace() || it.code < 0x20 || it == '/' || it == '@' }) return null
            val formattedHost = if (host.contains(':') && !host.startsWith("[")) "[$host]" else host
            return "http://$formattedHost:$port"
        }

        internal fun openLocalLoopbackBearerConnection(
            port: Int,
            path: String,
            bearerToken: String,
            method: String = "GET",
            connectTimeoutMs: Int = 350,
            readTimeoutMs: Int = 800,
            contentType: String? = null,
            doOutput: Boolean = false,
        ): HttpURLConnection {
            val normalizedPath = if (path.startsWith("/")) path else "/$path"
            return (URL("http://127.0.0.1:$port$normalizedPath").openConnection(Proxy.NO_PROXY) as HttpURLConnection).apply {
                instanceFollowRedirects = false
                requestMethod = method
                connectTimeout = connectTimeoutMs
                readTimeout = readTimeoutMs
                this.doOutput = doOutput
                setRequestProperty("Authorization", "Bearer $bearerToken")
                if (!contentType.isNullOrEmpty()) {
                    setRequestProperty("Content-Type", contentType)
                }
            }
        }

        internal fun openHttpFollowingRedirectsCore(
            rawUrl: String,
            rangeStart: Long = 0L,
            isCancelled: () -> Boolean = { false },
            onConnectionChanged: (HttpURLConnection?) -> Unit = {},
            onConnectionClosed: (HttpURLConnection) -> Unit = {},
            originIsLoopbackOverride: Boolean? = null,
            allowPrivate: Boolean = false,
            dnsLookup: (String) -> Array<InetAddress> = { InetAddress.getAllByName(it) },
        ): HttpURLConnection {
            val initialUrl = parseRawInitialDownloadUrl(rawUrl)
            val originIsLoopback = originIsLoopbackOverride
                ?: (classifyHttpHost(initialUrl.host) == HostClassification.LOOPBACK)
            var currentUrl = initialUrl
            for (hop in 0 until 8) {
                if (isCancelled()) throw BootstrapCancelledException()
                val validated = resolveValidatedHttpDownloadTarget(
                    url = currentUrl,
                    allowLoopback = originIsLoopback,
                    allowPrivate = allowPrivate,
                    dnsLookup = dnsLookup,
                )
                val conn = openPinnedHttpConnection(currentUrl, validated).apply {
                    instanceFollowRedirects = false
                    connectTimeout = 15_000
                    readTimeout = 30_000
                    requestMethod = "GET"
                    setRequestProperty("User-Agent", "GrassBag-Android/1.0")
                    setRequestProperty("Accept", "application/octet-stream, */*")
                    setRequestProperty("Accept-Encoding", "identity")
                    if (rangeStart > 0L) {
                        setRequestProperty("Range", "bytes=$rangeStart-")
                    }
                }
                onConnectionChanged(conn)
                if (isCancelled()) {
                    runCatching { conn.disconnect() }
                    onConnectionClosed(conn)
                    throw BootstrapCancelledException()
                }
                val code = try {
                    conn.responseCode
                } catch (t: Throwable) {
                    runCatching { conn.disconnect() }
                    onConnectionClosed(conn)
                    throw t
                }
                if (code in listOf(301, 302, 303, 307, 308)) {
                    val rawLoc = conn.getHeaderField("Location")
                    runCatching { conn.disconnect() }
                    onConnectionClosed(conn)
                    if (rawLoc == null) {
                        throw java.io.IOException("重定向缺少 Location 头 (HTTP $code)")
                    }
                    currentUrl = resolveRedirectUrlSyntaxAndScheme(
                        currentUrl = currentUrl,
                        rawLocation = rawLoc,
                    )
                    continue
                }
                return conn
            }
            throw java.io.IOException("下载重定向次数过多")
        }

        internal sealed class BackupRestoreEntry {
            data class RuntimeState(
                val entryName: String,
                val bytes: ByteArray,
            ) : BackupRestoreEntry()

            data class FileWrite(
                val entryName: String,
                val ancestorCheckBase: File,
                val allowedRoot: File,
                val relativePath: String,
                val targetFile: File,
                val bytes: ByteArray,
            ) : BackupRestoreEntry()
        }

        internal data class BackupRestorePlan(
            val entries: List<BackupRestoreEntry>,
            val hasHomeEntries: Boolean,
        )

        internal fun validateBackupArchiveEntryName(rawName: String, isDirectory: Boolean = false): String {
            if (rawName.isEmpty()) {
                throw SecurityException("备份包含非法路径条目：$rawName")
            }
            for (ch in rawName) {
                if (ch == '\u0000' || ch == '\\' || ch.code < 0x20 || ch.code == 0x7F) {
                    throw SecurityException("备份包含非法路径条目：$rawName")
                }
            }
            if (rawName.startsWith("/")) {
                throw SecurityException("备份包含非法路径条目：$rawName")
            }
            val normalized = if (isDirectory && rawName.endsWith("/")) {
                rawName.dropLast(1)
            } else {
                rawName
            }
            if (normalized.isEmpty() || normalized.endsWith("/")) {
                throw SecurityException("备份包含非法路径条目：$rawName")
            }
            val segments = normalized.split('/')
            for (seg in segments) {
                if (seg.isEmpty() || seg == "." || seg == "..") {
                    throw SecurityException("备份包含非法路径条目：$rawName")
                }
            }
            return normalized
        }

        internal fun validateBackupRestorePlan(
            entries: Map<String, ByteArray>,
            homeDir: File,
            aptFile: File,
        ): BackupRestorePlan {
            if (Files.isSymbolicLink(homeDir.toPath())) {
                throw SecurityException("恢复根目录不能为符号链接：${homeDir.path}")
            }
            val canonicalHome = homeDir.canonicalFile
            val canonicalHomePath = canonicalHome.toPath().normalize()
            val expectedDshRootPath = canonicalHomePath.resolve(".dsh").normalize()
            if (!expectedDshRootPath.startsWith(canonicalHomePath) || expectedDshRootPath == canonicalHomePath) {
                throw SecurityException("无效的 .dsh 恢复目标根目录")
            }
            val expectedDshRoot = expectedDshRootPath.toFile()

            val rawHomePath = homeDir.toPath().toAbsolutePath().normalize()
            val rawAptPath = aptFile.toPath().toAbsolutePath().normalize()
            val aptFileName = rawAptPath.fileName?.toString()
                ?: throw SecurityException("无效的 apt-manifest 目标路径")
            validateBackupArchiveEntryName(aptFileName, isDirectory = false)

            val aptAncestorBase: File
            val aptAllowedRoot: File
            val aptTargetFile: File
            if (rawAptPath.startsWith(rawHomePath) && rawAptPath != rawHomePath) {
                val relApt = rawHomePath.relativize(rawAptPath)
                val normalizedAptPath = canonicalHomePath.resolve(relApt).normalize()
                val normalizedAptParent = normalizedAptPath.parent
                    ?: throw SecurityException("无效的 apt-manifest 目标路径")
                if (!normalizedAptPath.startsWith(canonicalHomePath) ||
                    normalizedAptPath == canonicalHomePath ||
                    !normalizedAptParent.startsWith(canonicalHomePath) ||
                    !normalizedAptPath.startsWith(normalizedAptParent) ||
                    normalizedAptPath == normalizedAptParent
                ) {
                    throw SecurityException("apt-manifest 越界路径已被拦截")
                }
                aptAncestorBase = canonicalHome
                aptAllowedRoot = normalizedAptParent.toFile()
                aptTargetFile = normalizedAptPath.toFile()
            } else {
                val aptParent = aptFile.parentFile
                    ?: throw SecurityException("无效的 apt-manifest 父目录")
                if (Files.isSymbolicLink(aptParent.toPath())) {
                    throw SecurityException("apt-manifest 父目录不能为符号链接：${aptParent.path}")
                }
                val canonicalAptParent = aptParent.canonicalFile
                val canonicalAptParentPath = canonicalAptParent.toPath().normalize()
                val normalizedAptPath = canonicalAptParentPath.resolve(aptFileName).normalize()
                if (!normalizedAptPath.startsWith(canonicalAptParentPath) || normalizedAptPath == canonicalAptParentPath) {
                    throw SecurityException("apt-manifest 越界路径已被拦截")
                }
                aptAncestorBase = canonicalAptParent
                aptAllowedRoot = canonicalAptParent
                aptTargetFile = normalizedAptPath.toFile()
            }

            val planned = ArrayList<BackupRestoreEntry>(entries.size)
            val seenDshFiles = HashSet<String>()
            val seenDshDirs = HashSet<String>()
            var hasHomeEntries = false

            for ((rawName, bytes) in entries) {
                val rel = validateBackupArchiveEntryName(rawName, isDirectory = false)
                when {
                    rel == "runtime-state.json" -> {
                        planned.add(BackupRestoreEntry.RuntimeState(entryName = rel, bytes = bytes))
                    }
                    rel == "apt-manifest.json" -> {
                        planned.add(
                            BackupRestoreEntry.FileWrite(
                                entryName = rel,
                                ancestorCheckBase = aptAncestorBase,
                                allowedRoot = aptAllowedRoot,
                                relativePath = aptFileName,
                                targetFile = aptTargetFile,
                                bytes = bytes,
                            )
                        )
                    }
                    rel == "home/.dsh" -> {
                        throw SecurityException("备份包含非法路径条目：$rawName")
                    }
                    rel.startsWith("home/.dsh/") -> {
                        val relUnderDsh = rel.removePrefix("home/.dsh/")
                        if (relUnderDsh.isEmpty()) {
                            throw SecurityException("备份包含非法路径条目：$rawName")
                        }
                        val normalizedTarget = expectedDshRootPath.resolve(relUnderDsh).normalize()
                        if (!normalizedTarget.startsWith(expectedDshRootPath) ||
                            normalizedTarget == expectedDshRootPath ||
                            !normalizedTarget.startsWith(canonicalHomePath)
                        ) {
                            throw SecurityException("越界路径已被拦截：$rawName")
                        }
                        if (!seenDshFiles.add(relUnderDsh) || seenDshDirs.contains(relUnderDsh)) {
                            throw SecurityException("备份包含重复或冲突路径条目：$rawName")
                        }
                        val segments = relUnderDsh.split('/')
                        var prefix = ""
                        for (i in 0 until segments.size - 1) {
                            prefix = if (prefix.isEmpty()) segments[i] else "$prefix/${segments[i]}"
                            if (seenDshFiles.contains(prefix)) {
                                throw SecurityException("备份包含文件与目录路径冲突：$rawName")
                            }
                            seenDshDirs.add(prefix)
                        }
                        hasHomeEntries = true
                        planned.add(
                            BackupRestoreEntry.FileWrite(
                                entryName = rel,
                                ancestorCheckBase = canonicalHome,
                                allowedRoot = expectedDshRoot,
                                relativePath = relUnderDsh,
                                targetFile = normalizedTarget.toFile(),
                                bytes = bytes,
                            )
                        )
                    }
                    else -> continue
                }
            }
            return BackupRestorePlan(entries = planned, hasHomeEntries = hasHomeEntries)
        }

        internal fun prepareDshDirForRestore(dshDir: File, dshPreRestore: File): Boolean {
            val dshPath = dshDir.toPath()
            if (!Files.exists(dshPath, LinkOption.NOFOLLOW_LINKS)) {
                return false
            }
            if (Files.isSymbolicLink(dshPath)) {
                Files.deleteIfExists(dshPath)
                return false
            }
            TarGzExtractor.deleteTreeNoFollow(dshPreRestore)
            val movedPreRestore = dshDir.renameTo(dshPreRestore)
            if (!movedPreRestore) {
                // Fallback if cross-filesystem rename failed: remove via symlink-safe deleteTreeNoFollow.
                TarGzExtractor.deleteTreeNoFollow(dshDir)
            }
            return movedPreRestore
        }

        internal fun writeBackupEntryAtomically(
            allowedRoot: File,
            relativePath: String,
            bytes: ByteArray,
            ancestorCheckBase: File = allowedRoot,
        ): File {
            val normalizedRel = validateBackupArchiveEntryName(relativePath, isDirectory = false)
            val basePathRaw = ancestorCheckBase.toPath()
            if (Files.isSymbolicLink(basePathRaw)) {
                throw SecurityException("恢复基础目录不能为符号链接：${ancestorCheckBase.path}")
            }
            if (!Files.exists(basePathRaw, LinkOption.NOFOLLOW_LINKS)) {
                Files.createDirectories(basePathRaw)
            } else if (!Files.isDirectory(basePathRaw, LinkOption.NOFOLLOW_LINKS)) {
                throw SecurityException("恢复基础路径不是目录：${ancestorCheckBase.path}")
            }
            val canonicalBase = ancestorCheckBase.canonicalFile
            val canonicalBasePath = canonicalBase.toPath().normalize()

            val rawBaseAbs = ancestorCheckBase.toPath().toAbsolutePath().normalize()
            val rawAllowedAbs = allowedRoot.toPath().toAbsolutePath().normalize()
            val targetAllowedRootPath = when {
                rawAllowedAbs == rawBaseAbs -> canonicalBasePath
                rawAllowedAbs.startsWith(rawBaseAbs) -> {
                    val relRoot = rawBaseAbs.relativize(rawAllowedAbs)
                    var cur = canonicalBase
                    for (idx in 0 until relRoot.nameCount) {
                        val seg = relRoot.getName(idx).toString()
                        cur = File(cur, seg)
                        val curPath = cur.toPath()
                        if (Files.isSymbolicLink(curPath)) {
                            throw SecurityException("禁止通过符号链接目录写入备份：${cur.path}")
                        }
                        if (Files.exists(curPath, LinkOption.NOFOLLOW_LINKS)) {
                            if (!Files.isDirectory(curPath, LinkOption.NOFOLLOW_LINKS)) {
                                throw SecurityException("备份目标祖先路径不是目录：${cur.path}")
                            }
                        } else {
                            Files.createDirectory(curPath)
                        }
                        val curCanonical = cur.canonicalFile.toPath().normalize()
                        if (!curCanonical.startsWith(canonicalBasePath) || curCanonical == canonicalBasePath) {
                            throw SecurityException("越界目录路径已被拦截：${cur.path}")
                        }
                    }
                    cur.canonicalFile.toPath().normalize()
                }
                else -> {
                    throw SecurityException("允许根目录超出基础目录边界：${allowedRoot.path}")
                }
            }

            if (Files.isSymbolicLink(targetAllowedRootPath) ||
                !Files.isDirectory(targetAllowedRootPath, LinkOption.NOFOLLOW_LINKS)
            ) {
                throw SecurityException("备份目标根目录无效或为符号链接：$targetAllowedRootPath")
            }
            val canonicalAllowedRoot = targetAllowedRootPath.toFile().canonicalFile
            val canonicalAllowedRootPath = canonicalAllowedRoot.toPath().normalize()

            val segments = normalizedRel.split('/')
            var currentDir = canonicalAllowedRoot
            for (i in 0 until segments.size - 1) {
                currentDir = File(currentDir, segments[i])
                val dirPath = currentDir.toPath()
                if (Files.isSymbolicLink(dirPath)) {
                    throw SecurityException("禁止通过符号链接目录写入备份：$normalizedRel")
                }
                if (Files.exists(dirPath, LinkOption.NOFOLLOW_LINKS)) {
                    if (!Files.isDirectory(dirPath, LinkOption.NOFOLLOW_LINKS)) {
                        throw SecurityException("备份目标祖先路径不是目录：$normalizedRel")
                    }
                } else {
                    Files.createDirectory(dirPath)
                }
                val canonicalCur = currentDir.canonicalFile.toPath().normalize()
                if (!canonicalCur.startsWith(canonicalAllowedRootPath) || canonicalCur == canonicalAllowedRootPath) {
                    throw SecurityException("越界目录路径已被拦截：$normalizedRel")
                }
            }

            val targetFile = File(currentDir, segments.last())
            val targetPath = targetFile.toPath()
            if (Files.isSymbolicLink(targetPath)) {
                throw SecurityException("禁止覆盖符号链接目标文件：$normalizedRel")
            }
            if (Files.exists(targetPath, LinkOption.NOFOLLOW_LINKS) &&
                Files.isDirectory(targetPath, LinkOption.NOFOLLOW_LINKS)
            ) {
                throw SecurityException("备份目标路径是目录而非文件：$normalizedRel")
            }
            val canonicalTargetPath = targetFile.canonicalFile.toPath().normalize()
            if (!canonicalTargetPath.startsWith(canonicalAllowedRootPath) ||
                canonicalTargetPath == canonicalAllowedRootPath ||
                canonicalTargetPath.parent != currentDir.canonicalFile.toPath().normalize()
            ) {
                throw SecurityException("越界路径已被拦截：$normalizedRel")
            }

            val tmpPath = Files.createTempFile(currentDir.toPath(), ".grassbag-restore-", ".tmp")
            try {
                FileOutputStream(tmpPath.toFile()).use { fos ->
                    fos.write(bytes)
                    fos.flush()
                    runCatching { fos.fd.sync() }
                }
                if (Files.isSymbolicLink(targetPath)) {
                    throw SecurityException("禁止覆盖符号链接目标文件：$normalizedRel")
                }
                try {
                    Files.move(
                        tmpPath,
                        targetPath,
                        StandardCopyOption.ATOMIC_MOVE,
                        StandardCopyOption.REPLACE_EXISTING,
                    )
                } catch (_: AtomicMoveNotSupportedException) {
                    Files.move(
                        tmpPath,
                        targetPath,
                        StandardCopyOption.REPLACE_EXISTING,
                    )
                }
            } catch (t: Throwable) {
                runCatching { Files.deleteIfExists(tmpPath) }
                throw t
            }
            return targetFile
        }

        internal fun executeBackupRestorePlan(
            plan: BackupRestorePlan,
            dshDir: File,
            dshPreRestore: File,
            onRuntimeState: (ByteArray) -> Unit,
        ): Int {
            var restoredCount = 0
            var movedPreRestore = false
            try {
                if (plan.hasHomeEntries) {
                    movedPreRestore = prepareDshDirForRestore(dshDir, dshPreRestore)
                }
                for (entry in plan.entries) {
                    when (entry) {
                        is BackupRestoreEntry.RuntimeState -> {
                            onRuntimeState(entry.bytes)
                            restoredCount++
                        }
                        is BackupRestoreEntry.FileWrite -> {
                            writeBackupEntryAtomically(
                                allowedRoot = entry.allowedRoot,
                                relativePath = entry.relativePath,
                                bytes = entry.bytes,
                                ancestorCheckBase = entry.ancestorCheckBase,
                            )
                            restoredCount++
                        }
                    }
                }
                if (movedPreRestore && Files.exists(dshPreRestore.toPath(), LinkOption.NOFOLLOW_LINKS)) {
                    runCatching { TarGzExtractor.deleteTreeNoFollow(dshPreRestore) }
                }
                return restoredCount
            } catch (t: Throwable) {
                if (movedPreRestore && Files.exists(dshPreRestore.toPath(), LinkOption.NOFOLLOW_LINKS)) {
                    runCatching {
                        TarGzExtractor.deleteTreeNoFollow(dshDir)
                        dshPreRestore.renameTo(dshDir)
                    }
                }
                throw t
            }
        }
    }
}
