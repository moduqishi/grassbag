package dev.grassbag.grassbag

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.provider.Settings
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.RemoteInput
import rikka.shizuku.Shizuku
import java.io.ByteArrayOutputStream
import java.io.File
import java.lang.reflect.Method
import java.net.Inet4Address
import java.net.NetworkInterface
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArraySet
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

/**
 * Unified Android Privileged ADB & Shizuku Engine for GrassBag:
 *  1. Official Shizuku SDK integration (`ShizukuProvider`, binder lifecycle, permission request,
 *     and direct UID 2000 `shell` / UID 0 `root` remote command execution).
 *  2. Shizuku-style Direct Wireless Debugging Pairing & Connection (`SDK >= 30`, Android 11+):
 *     - Real-time mDNS (`NsdManager`) discovery of `_adb-tls-pairing._tcp` & `_adb-tls-connect._tcp`
 *       restricted strictly to this device's own network interfaces.
 *     - Interactive Notification with inline `RemoteInput` so users can enter the 6-digit pairing
 *       code directly from the notification shade without closing Android Settings' pairing dialog.
 *     - Persistent `/root/.android/adbkey` inside the Ubuntu container volume + automatic background
 *       reconnection whenever Wireless Debugging is toggled on.
 *  3. One-Tap Batch Permission Auto-Granter (`grantAllPermissionsSync`) unlocking Accessibility
 *     (including Android 13+ `ACCESS_RESTRICTED_SETTINGS` & stuck-service rebind), Overlay,
 *     Battery Whitelist & Unrestricted Background, All Files Access, Notifications, Microphone/Camera,
 *     and best-effort Android 12+ Phantom Process Killer protection in one atomic pass.
 */
object AdbPrivilegeController {
    private const val TAG = "GrassBagAdbPriv"
    private const val SHIZUKU_PKG = "moe.shizuku.privileged.api"
    private const val PAIRING_CHANNEL_ID = "grassbag_adb_pairing_channel"
    const val PAIRING_NOTIF_ID = 3880
    const val KEY_PAIRING_REMOTE_INPUT = "gb_wireless_adb_pair_input"

    private const val SERVICE_TYPE_PAIRING = "_adb-tls-pairing._tcp."
    private const val SERVICE_TYPE_CONNECT = "_adb-tls-connect._tcp."

    private const val REQ_NOTIF_OPEN_APP = 3881
    private const val REQ_NOTIF_PAIR_INPUT = 3882
    private const val REQ_NOTIF_PAIR_CANCEL = 3883
    private const val REQ_NOTIF_GRANT_ALL = 3884

    data class ShellExecResult(
        val ok: Boolean,
        val exitCode: Int,
        val stdout: String,
        val stderr: String,
        val channel: String, // "shizuku" | "wireless_adb" | "none"
        val error: String? = null
    )

    private val initialized = AtomicBoolean(false)
    private lateinit var appCtx: Context
    private val mainHandler = Handler(Looper.getMainLooper())
    private val worker = Executors.newCachedThreadPool { r ->
        Thread(r, "grassbag-adb-priv").apply { isDaemon = true }
    }
    private val nsdResolveExecutor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "grassbag-adb-nsd-resolve").apply { isDaemon = true }
    }

    private val listeners = CopyOnWriteArraySet<(Map<String, Any?>) -> Unit>()
    private val reqSeq = AtomicInteger(4200)
    private val pendingShizukuRequests = ConcurrentHashMap<Int, (Boolean) -> Unit>()

    @Volatile
    private var shizukuNewProcessMethod: Method? = null

    @Volatile
    private var pairingModeActive: Boolean = false
    @Volatile
    private var pairingBusy: Boolean = false
    @Volatile
    private var grantAllBusy: Boolean = false
    @Volatile
    private var discoveredPairingHost: String = ""
    @Volatile
    private var discoveredPairingPort: Int = 0
    @Volatile
    private var discoveredConnectHost: String = ""
    @Volatile
    private var discoveredConnectPort: Int = 0
    @Volatile
    private var connectedAdbSerial: String = ""
    @Volatile
    private var lastAdbProbeMs: Long = 0L
    @Volatile
    private var lastStatusMessage: String = ""
    @Volatile
    private var lastErrorMessage: String? = null

    private val nsdLock = Any()
    private var pairingDiscoveryListener: NsdManager.DiscoveryListener? = null
    private var connectDiscoveryListener: NsdManager.DiscoveryListener? = null
    private var multicastLock: WifiManager.MulticastLock? = null
    private val autoConnectInFlight = AtomicBoolean(false)

    private val binderReceivedListener = Shizuku.OnBinderReceivedListener {
        Log.i(TAG, "Shizuku binder received")
        emitStateAsync()
    }

    private val binderDeadListener = Shizuku.OnBinderDeadListener {
        Log.i(TAG, "Shizuku binder dead")
        emitStateAsync()
    }

    private val permissionResultListener =
        Shizuku.OnRequestPermissionResultListener { requestCode, grantResult ->
            val granted = grantResult == PackageManager.PERMISSION_GRANTED
            lastErrorMessage = if (granted) null else "Shizuku 授权未通过"
            lastStatusMessage = if (granted) "已获得 Shizuku ADB 授权" else "Shizuku 授权已被拒绝"
            pendingShizukuRequests.remove(requestCode)?.invoke(granted)
            emitStateAsync()
        }

    fun init(context: Context) {
        if (!initialized.compareAndSet(false, true)) return
        appCtx = context.applicationContext
        runCatching {
            Shizuku.addBinderReceivedListenerSticky(binderReceivedListener)
            Shizuku.addBinderDeadListener(binderDeadListener)
            Shizuku.addRequestPermissionResultListener(permissionResultListener)
        }.onFailure { err ->
            Log.w(TAG, "Shizuku listener registration warning: ${err.message}")
        }
        // Passively start connect-port mDNS watcher on Android 11+ if an ADB keypair already exists
        // so previously paired devices auto-connect seamlessly on launch!
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            worker.execute {
                runCatching {
                    val rt = ensureRuntime()
                    if (rt != null && hasSavedAdbKeypair(rt)) {
                        ensureConnectDiscoveryStarted()
                        refreshConnectedAdbDevicesSync(rt, force = true)
                    }
                }
            }
        }
    }

    fun addListener(listener: (Map<String, Any?>) -> Unit) {
        listeners.add(listener)
    }

    fun removeListener(listener: (Map<String, Any?>) -> Unit) {
        listeners.remove(listener)
    }

    private fun ensureRuntime(): RuntimeController? {
        if (!::appCtx.isInitialized) return RuntimeController.peekInstance()
        return RuntimeController.peekInstance() ?: runCatching {
            RuntimeController.getInstance(appCtx, KeystoreVault.getInstance(appCtx))
        }.getOrNull()
    }

    private fun hasSavedAdbKeypair(rt: RuntimeController): Boolean =
        File(rt.homeDir, ".android/adbkey").isFile

    fun isShizukuInstalled(context: Context? = null): Boolean {
        val ctx = context?.applicationContext ?: (if (::appCtx.isInitialized) appCtx else return false)
        return runCatching {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                ctx.packageManager.getPackageInfo(SHIZUKU_PKG, PackageManager.PackageInfoFlags.of(0))
            } else {
                @Suppress("DEPRECATION")
                ctx.packageManager.getPackageInfo(SHIZUKU_PKG, 0)
            }
            true
        }.getOrDefault(false)
    }

    fun isShizukuRunning(): Boolean = runCatching {
        Shizuku.pingBinder() && !Shizuku.isPreV11()
    }.getOrDefault(false)

    fun isShizukuAuthorized(): Boolean = runCatching {
        isShizukuRunning() && Shizuku.checkSelfPermission() == PackageManager.PERMISSION_GRANTED
    }.getOrDefault(false)

    fun getShizukuUid(): Int = if (isShizukuAuthorized()) {
        runCatching { Shizuku.getUid() }.getOrDefault(-1)
    } else {
        -1
    }

    fun activePrivilegeChannel(): String = when {
        isShizukuAuthorized() -> "shizuku"
        connectedAdbSerial.isNotBlank() -> "wireless_adb"
        else -> "none"
    }

    fun getStatusSync(forceProbeAdb: Boolean = false): Map<String, Any?> {
        val rt = ensureRuntime()
        val containerExtracted = rt?.let { runCatching { it.getStatus()["containerExtracted"] == true }.getOrDefault(false) } ?: false
        val containerAdbReady = if (rt != null && containerExtracted) {
            rt.isContainerAdbReady() || rt.ensureContainerAdbOverlaySync()
        } else {
            false
        }
        val hasKeypair = rt != null && hasSavedAdbKeypair(rt)
        val now = SystemClock.elapsedRealtime()
        if (rt != null && containerAdbReady && (forceProbeAdb || (hasKeypair && now - lastAdbProbeMs > 12_000L))) {
            refreshConnectedAdbDevicesSync(rt, force = forceProbeAdb)
        }
        val shizukuInst = isShizukuInstalled()
        val shizukuRun = isShizukuRunning()
        val shizukuAuth = isShizukuAuthorized()
        val shizukuUid = if (shizukuAuth) getShizukuUid() else -1
        val adbConn = connectedAdbSerial.isNotBlank()
        val activeChannel = when {
            shizukuAuth -> "shizuku"
            adbConn -> "wireless_adb"
            else -> "none"
        }
        val devOptionsEnabled = if (::appCtx.isInitialized) {
            runCatching {
                Settings.Global.getInt(appCtx.contentResolver, Settings.Global.DEVELOPMENT_SETTINGS_ENABLED, 0) == 1
            }.getOrDefault(false)
        } else {
            false
        }
        return mapOf(
            "sdkInt" to Build.VERSION.SDK_INT,
            "wirelessPairingSupported" to (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R),
            "developerOptionsEnabled" to devOptionsEnabled,
            "containerExtracted" to containerExtracted,
            "containerAdbReady" to containerAdbReady,
            "hasSavedKeypair" to hasKeypair,
            "shizukuInstalled" to shizukuInst,
            "shizukuRunning" to shizukuRun,
            "shizukuAuthorized" to shizukuAuth,
            "shizukuUid" to shizukuUid,
            "shizukuPrivilegeMode" to when (shizukuUid) {
                0 -> "root"
                2000 -> "shell"
                else -> ""
            },
            "pairingModeActive" to pairingModeActive,
            "pairingBusy" to pairingBusy,
            "grantAllBusy" to grantAllBusy,
            "discoveredPairingHost" to discoveredPairingHost,
            "discoveredPairingPort" to discoveredPairingPort,
            "discoveredConnectHost" to discoveredConnectHost,
            "discoveredConnectPort" to discoveredConnectPort,
            "adbConnected" to adbConn,
            "connectedAdbSerial" to connectedAdbSerial,
            "privilegeReady" to (shizukuAuth || adbConn),
            "activeChannel" to activeChannel,
            "lastMessage" to lastStatusMessage,
            "lastError" to lastErrorMessage
        )
    }

    private fun emitStateAsync(forceProbeAdb: Boolean = false) {
        worker.execute {
            val snap = runCatching { getStatusSync(forceProbeAdb = forceProbeAdb) }.getOrNull() ?: return@execute
            for (l in listeners) {
                runCatching { l(snap) }
            }
        }
    }

    fun requestShizukuPermission(done: (Map<String, Any?>) -> Unit) {
        worker.execute {
            if (!isShizukuInstalled()) {
                done(
                    mapOf(
                        "ok" to false,
                        "code" to "shizuku_not_installed",
                        "error" to "设备未安装 Shizuku，可直接使用下方「无线调试直接配对」模式完成授权",
                        "status" to getStatusSync()
                    )
                )
                return@execute
            }
            if (!isShizukuRunning()) {
                done(
                    mapOf(
                        "ok" to false,
                        "code" to "shizuku_not_running",
                        "error" to "Shizuku 服务尚未启动，请先打开 Shizuku 启动服务，或使用「无线调试直接配对」",
                        "status" to getStatusSync()
                    )
                )
                return@execute
            }
            if (isShizukuAuthorized()) {
                lastErrorMessage = null
                lastStatusMessage = "Shizuku ADB 权限已授权就绪"
                val snap = getStatusSync()
                for (l in listeners) runCatching { l(snap) }
                done(mapOf("ok" to true, "authorized" to true, "status" to snap))
                return@execute
            }
            val rationaleBlocked = runCatching { Shizuku.shouldShowRequestPermissionRationale() }.getOrDefault(false)
            if (rationaleBlocked) {
                val msg = "此前已在 Shizuku 中设为拒绝且不再询问，请打开 Shizuku 应用在「已授权应用」中开启 GrassBag"
                lastErrorMessage = msg
                done(
                    mapOf(
                        "ok" to false,
                        "code" to "shizuku_denied_permanently",
                        "error" to msg,
                        "status" to getStatusSync()
                    )
                )
                return@execute
            }
            val code = reqSeq.incrementAndGet()
            val answered = AtomicBoolean(false)
            pendingShizukuRequests[code] = { granted ->
                if (answered.compareAndSet(false, true)) {
                    worker.execute {
                        done(
                            mapOf(
                                "ok" to granted,
                                "authorized" to granted,
                                if (!granted) "error" to "未授予 Shizuku 权限" else "channel" to "shizuku",
                                "status" to getStatusSync()
                            )
                        )
                    }
                }
            }
            mainHandler.postDelayed({
                if (pendingShizukuRequests.remove(code) != null && answered.compareAndSet(false, true)) {
                    worker.execute {
                        val grantedNow = isShizukuAuthorized()
                        done(
                            mapOf(
                                "ok" to grantedNow,
                                "authorized" to grantedNow,
                                if (!grantedNow) "error" to "等待 Shizuku 授权弹窗响应超时" else "channel" to "shizuku",
                                "status" to getStatusSync()
                            )
                        )
                    }
                }
            }, 45_000L)

            mainHandler.post {
                runCatching {
                    Shizuku.requestPermission(code)
                }.onFailure { err ->
                    pendingShizukuRequests.remove(code)
                    if (answered.compareAndSet(false, true)) {
                        worker.execute {
                            done(
                                mapOf(
                                    "ok" to false,
                                    "error" to "调起 Shizuku 授权失败：${err.message}",
                                    "status" to getStatusSync()
                                )
                            )
                        }
                    }
                }
            }
        }
    }

    @Suppress("UNCHECKED_CAST")
    private fun resolveShizukuNewProcessMethod(): Method {
        shizukuNewProcessMethod?.let { return it }
        val m = Shizuku::class.java.getDeclaredMethod(
            "newProcess",
            Array<String>::class.java,
            Array<String>::class.java,
            String::class.java
        ).apply {
            isAccessible = true
        }
        shizukuNewProcessMethod = m
        return m
    }

    fun execViaShizukuSync(shellCmd: String, timeoutMs: Long = 20_000L): ShellExecResult {
        if (!isShizukuAuthorized()) {
            return ShellExecResult(
                ok = false,
                exitCode = 126,
                stdout = "",
                stderr = "",
                channel = "none",
                error = "Shizuku 尚未运行或未授予 GrassBag 权限"
            )
        }
        val proc = try {
            val method = resolveShizukuNewProcessMethod()
            method.invoke(null, arrayOf("sh", "-c", shellCmd), null, null) as Process
        } catch (t: Throwable) {
            val cause = t.cause ?: t
            return ShellExecResult(
                ok = false,
                exitCode = -1,
                stdout = "",
                stderr = "",
                channel = "shizuku",
                error = "Shizuku 远程进程创建失败：${cause.message ?: cause.javaClass.simpleName}"
            )
        }
        runCatching { proc.outputStream.close() }
        val outBuf = ByteArrayOutputStream()
        val errBuf = ByteArrayOutputStream()
        val tOut = Thread({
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
        }, "gb-shizuku-stdout").apply { isDaemon = true; start() }
        val tErr = Thread({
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
        }, "gb-shizuku-stderr").apply { isDaemon = true; start() }

        val exited = runCatching { proc.waitFor(timeoutMs, TimeUnit.MILLISECONDS) }.getOrDefault(false)
        if (!exited) {
            runCatching { proc.destroy() }
            runCatching { proc.inputStream.close() }
            runCatching { proc.errorStream.close() }
            runCatching { tOut.join(300) }
            runCatching { tErr.join(300) }
            return ShellExecResult(
                ok = false,
                exitCode = -1,
                stdout = outBuf.toString(Charsets.UTF_8.name()),
                stderr = errBuf.toString(Charsets.UTF_8.name()),
                channel = "shizuku",
                error = "Shizuku 命令执行超时（超过 ${timeoutMs / 1000} 秒）"
            )
        }
        runCatching { tOut.join(400) }
        runCatching { tErr.join(400) }
        val code = runCatching { proc.exitValue() }.getOrDefault(1)
        val stdout = outBuf.toString(Charsets.UTF_8.name())
        val stderr = errBuf.toString(Charsets.UTF_8.name())
        return ShellExecResult(
            ok = code == 0,
            exitCode = code,
            stdout = stdout,
            stderr = stderr,
            channel = "shizuku",
            error = if (code == 0) null else "$stdout\n$stderr".trim().ifBlank { "Shizuku shell exited with $code" }
        )
    }

    // -------------------------------------------------------------------------
    // Direct Wireless Debugging Pairing & Connection (Android 11+ / SDK >= 30)
    // -------------------------------------------------------------------------

    private fun collectLocalDeviceIps(): Set<String> {
        val out = HashSet<String>()
        out.add("127.0.0.1")
        out.add("::1")
        runCatching {
            val ifaces = NetworkInterface.getNetworkInterfaces() ?: return@runCatching
            while (ifaces.hasMoreElements()) {
                val nif = ifaces.nextElement() ?: continue
                if (!runCatching { nif.isUp }.getOrDefault(false)) continue
                val addrs = nif.inetAddresses ?: continue
                while (addrs.hasMoreElements()) {
                    val addr = addrs.nextElement() ?: continue
                    val raw = addr.hostAddress?.substringBefore('%')?.trim().orEmpty()
                    if (raw.isNotEmpty()) out.add(raw)
                }
            }
        }
        return out
    }

    private fun ensurePairingNotificationChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O || !::appCtx.isInitialized) return
        val mgr = appCtx.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager ?: return
        if (mgr.getNotificationChannel(PAIRING_CHANNEL_ID) == null) {
            val ch = NotificationChannel(
                PAIRING_CHANNEL_ID,
                "无线调试 ADB 配对",
                NotificationManager.IMPORTANCE_HIGH
            ).apply {
                description = "用于在系统开发者选项显示配对码弹窗时，直接在通知栏输入 6 位配对码完成本机 ADB 配对"
                setShowBadge(true)
            }
            mgr.createNotificationChannel(ch)
        }
    }

    private fun postOrUpdatePairingNotification(
        title: String,
        text: String,
        includeRemoteInput: Boolean = true,
        indeterminateProgress: Boolean = false,
        includeOneTapGrantAction: Boolean = false,
        ongoing: Boolean = true
    ) {
        if (!::appCtx.isInitialized) return
        GrassBagEngineService.registerChannels(appCtx)
        ensurePairingNotificationChannel()
        val mgr = appCtx.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager ?: return

        val openIntent = Intent(appCtx, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP)
            putExtra(GrassBagEngineService.EXTRA_NOTIFY_KIND, "adb_pairing")
        }
        val openPi = PendingIntent.getActivity(
            appCtx,
            REQ_NOTIF_OPEN_APP,
            openIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        val builder = NotificationCompat.Builder(appCtx, PAIRING_CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_grassbag)
            .setContentTitle(title)
            .setContentText(text)
            .setStyle(NotificationCompat.BigTextStyle().bigText(text))
            .setOngoing(ongoing)
            .setAutoCancel(!ongoing)
            .setOnlyAlertOnce(indeterminateProgress)
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setCategory(NotificationCompat.CATEGORY_STATUS)
            .setContentIntent(openPi)

        if (indeterminateProgress) {
            builder.setProgress(0, 0, true)
        }

        if (includeRemoteInput) {
            val hint = if (discoveredPairingPort > 0) {
                "输入 6 位无线调试配对码（端口 $discoveredPairingPort）"
            } else {
                "输入 6 位配对码（或 端口 配对码，如 39123 482915）"
            }
            val remoteInput = RemoteInput.Builder(KEY_PAIRING_REMOTE_INPUT)
                .setLabel(hint)
                .build()
            val replyIntent = Intent(appCtx, GrassBagNotificationActionReceiver::class.java).apply {
                action = GrassBagNotificationActionReceiver.ACTION_ADB_PAIR_INPUT
            }
            val mutableFlag = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                PendingIntent.FLAG_MUTABLE
            } else {
                0
            }
            val replyPi = PendingIntent.getBroadcast(
                appCtx,
                REQ_NOTIF_PAIR_INPUT,
                replyIntent,
                PendingIntent.FLAG_UPDATE_CURRENT or mutableFlag
            )
            val pairAction = NotificationCompat.Action.Builder(
                0,
                if (discoveredPairingPort > 0) "输入 6 位配对码" else "输入配对码",
                replyPi
            )
                .addRemoteInput(remoteInput)
                .setAllowGeneratedReplies(false)
                .build()
            builder.addAction(pairAction)

            val cancelIntent = Intent(appCtx, GrassBagNotificationActionReceiver::class.java).apply {
                action = GrassBagNotificationActionReceiver.ACTION_ADB_PAIR_CANCEL
            }
            val cancelPi = PendingIntent.getBroadcast(
                appCtx,
                REQ_NOTIF_PAIR_CANCEL,
                cancelIntent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )
            builder.addAction(0, "取消", cancelPi)
        }

        if (includeOneTapGrantAction) {
            val grantIntent = Intent(appCtx, GrassBagNotificationActionReceiver::class.java).apply {
                action = GrassBagNotificationActionReceiver.ACTION_ADB_GRANT_ALL
            }
            val grantPi = PendingIntent.getBroadcast(
                appCtx,
                REQ_NOTIF_GRANT_ALL,
                grantIntent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )
            builder.addAction(0, "一键开放全部权限", grantPi)
        }

        runCatching { mgr.notify(PAIRING_NOTIF_ID, builder.build()) }
    }

    fun cancelPairingNotification() {
        if (!::appCtx.isInitialized) return
        val mgr = appCtx.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
        runCatching { mgr?.cancel(PAIRING_NOTIF_ID) }
    }

    private fun resolveNsdServiceSerialized(serviceInfo: NsdServiceInfo, onResolved: (NsdServiceInfo) -> Unit) {
        if (!::appCtx.isInitialized) return
        nsdResolveExecutor.execute {
            val nsd = appCtx.getSystemService(Context.NSD_SERVICE) as? NsdManager ?: return@execute
            val latch = CountDownLatch(1)
            runCatching {
                @Suppress("DEPRECATION")
                nsd.resolveService(
                    serviceInfo,
                    object : NsdManager.ResolveListener {
                        override fun onResolveFailed(info: NsdServiceInfo, errorCode: Int) {
                            latch.countDown()
                        }

                        override fun onServiceResolved(resolved: NsdServiceInfo) {
                            try {
                                onResolved(resolved)
                            } finally {
                                latch.countDown()
                            }
                        }
                    }
                )
                latch.await(2600L, TimeUnit.MILLISECONDS)
            }
        }
    }

    private fun acquireMulticastLockIfNeeded() {
        if (!::appCtx.isInitialized) return
        synchronized(nsdLock) {
            if (multicastLock?.isHeld == true) return
            val wifi = appCtx.getSystemService(Context.WIFI_SERVICE) as? WifiManager ?: return
            multicastLock = runCatching {
                wifi.createMulticastLock("grassbag:adb_mdns").apply {
                    setReferenceCounted(false)
                    acquire()
                }
            }.getOrNull()
        }
    }

    private fun releaseMulticastLockIfIdle() {
        synchronized(nsdLock) {
            if (!pairingModeActive && pairingDiscoveryListener == null) {
                runCatching { if (multicastLock?.isHeld == true) multicastLock?.release() }
                multicastLock = null
            }
        }
    }

    private fun handleResolvedNsdService(resolved: NsdServiceInfo, isPairing: Boolean) {
        val port = resolved.port
        if (port <= 0) return
        @Suppress("DEPRECATION")
        val hostInet = resolved.host
        val hostAddr = hostInet?.hostAddress?.substringBefore('%')?.trim().orEmpty()
        val localIps = collectLocalDeviceIps()
        // Strictly ignore mDNS advertisements originating from OTHER phones on the same Wi-Fi!
        if (hostAddr.isNotEmpty() && hostAddr !in localIps) {
            Log.d(TAG, "Ignoring non-local mDNS ADB service at $hostAddr:$port")
            return
        }
        val preferredHost = if (hostInet is Inet4Address && hostAddr.isNotEmpty() && hostAddr != "0.0.0.0") {
            hostAddr
        } else {
            "127.0.0.1"
        }
        if (isPairing) {
            val changed = discoveredPairingPort != port || discoveredPairingHost != preferredHost
            discoveredPairingHost = preferredHost
            discoveredPairingPort = port
            if (pairingModeActive && !pairingBusy && changed) {
                lastStatusMessage = "已发现无线调试配对服务（端口 $port），请在通知栏输入 6 位配对码"
                lastErrorMessage = null
                postOrUpdatePairingNotification(
                    title = "已发现无线调试配对服务（端口 $port）",
                    text = "请保持系统配对码弹窗打开，直接在此通知点击「输入 6 位配对码」即可完成配对与连接！",
                    includeRemoteInput = true,
                    ongoing = true
                )
            }
            emitStateAsync()
        } else {
            discoveredConnectHost = preferredHost
            discoveredConnectPort = port
            emitStateAsync()
            // Auto-connect in background if we already have a paired RSA key!
            val rt = ensureRuntime()
            if (rt != null &&
                connectedAdbSerial.isBlank() &&
                !pairingBusy &&
                hasSavedAdbKeypair(rt) &&
                autoConnectInFlight.compareAndSet(false, true)
            ) {
                worker.execute {
                    try {
                        connectWirelessAdbSync(preferredHost, port, silent = true)
                    } finally {
                        autoConnectInFlight.set(false)
                    }
                }
            }
        }
    }

    private fun ensureConnectDiscoveryStarted() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R || !::appCtx.isInitialized) return
        val nsd = appCtx.getSystemService(Context.NSD_SERVICE) as? NsdManager ?: return
        synchronized(nsdLock) {
            if (connectDiscoveryListener != null) return
            val listener = object : NsdManager.DiscoveryListener {
                override fun onDiscoveryStarted(regType: String) {}
                override fun onServiceFound(service: NsdServiceInfo) {
                    if (service.serviceType.orEmpty().lowercase().contains("_adb-tls-connect")) {
                        resolveNsdServiceSerialized(service) { resolved ->
                            handleResolvedNsdService(resolved, isPairing = false)
                        }
                    }
                }
                override fun onServiceLost(service: NsdServiceInfo) {}
                override fun onDiscoveryStopped(serviceType: String) {}
                override fun onStartDiscoveryFailed(serviceType: String, errorCode: Int) {
                    synchronized(nsdLock) { connectDiscoveryListener = null }
                }
                override fun onStopDiscoveryFailed(serviceType: String, errorCode: Int) {
                    synchronized(nsdLock) { connectDiscoveryListener = null }
                }
            }
            connectDiscoveryListener = listener
            runCatching {
                nsd.discoverServices(SERVICE_TYPE_CONNECT, NsdManager.PROTOCOL_DNS_SD, listener)
            }.onFailure {
                connectDiscoveryListener = null
            }
        }
    }

    private fun startPairingDiscovery() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R || !::appCtx.isInitialized) return
        acquireMulticastLockIfNeeded()
        ensureConnectDiscoveryStarted()
        val nsd = appCtx.getSystemService(Context.NSD_SERVICE) as? NsdManager ?: return
        synchronized(nsdLock) {
            if (pairingDiscoveryListener != null) return
            val listener = object : NsdManager.DiscoveryListener {
                override fun onDiscoveryStarted(regType: String) {}
                override fun onServiceFound(service: NsdServiceInfo) {
                    if (service.serviceType.orEmpty().lowercase().contains("_adb-tls-pairing")) {
                        resolveNsdServiceSerialized(service) { resolved ->
                            handleResolvedNsdService(resolved, isPairing = true)
                        }
                    }
                }
                override fun onServiceLost(service: NsdServiceInfo) {
                    // Pairing dialog in Settings was closed or expired
                    if (pairingModeActive && !pairingBusy) {
                        discoveredPairingPort = 0
                        discoveredPairingHost = ""
                        emitStateAsync()
                    }
                }
                override fun onDiscoveryStopped(serviceType: String) {}
                override fun onStartDiscoveryFailed(serviceType: String, errorCode: Int) {
                    synchronized(nsdLock) { pairingDiscoveryListener = null }
                }
                override fun onStopDiscoveryFailed(serviceType: String, errorCode: Int) {
                    synchronized(nsdLock) { pairingDiscoveryListener = null }
                }
            }
            pairingDiscoveryListener = listener
            runCatching {
                nsd.discoverServices(SERVICE_TYPE_PAIRING, NsdManager.PROTOCOL_DNS_SD, listener)
            }.onFailure {
                pairingDiscoveryListener = null
            }
        }
    }

    private fun stopPairingDiscoveryOnly() {
        if (!::appCtx.isInitialized) return
        val nsd = appCtx.getSystemService(Context.NSD_SERVICE) as? NsdManager
        synchronized(nsdLock) {
            pairingDiscoveryListener?.let { l ->
                runCatching { nsd?.stopServiceDiscovery(l) }
            }
            pairingDiscoveryListener = null
        }
        releaseMulticastLockIfIdle()
    }

    fun startWirelessPairingModeSync(): Map<String, Any?> {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
            val msg = "Android 11 (SDK 30) 及以上系统才支持本机无线调试直接配对；低版本系统请使用电脑 ADB 激活的 Shizuku 授权"
            lastErrorMessage = msg
            return mapOf("ok" to false, "error" to msg, "status" to getStatusSync())
        }
        val rt = ensureRuntime()
        if (rt == null || runCatching { rt.getStatus()["containerExtracted"] != true }.getOrDefault(true)) {
            val msg = "无线调试直连需要使用预装在容器内的 ADB 组件，请先初始化本机容器（或直接使用 Shizuku 授权）"
            lastErrorMessage = msg
            return mapOf("ok" to false, "code" to "container_not_initialized", "error" to msg, "status" to getStatusSync())
        }
        if (!rt.ensureContainerAdbOverlaySync() || !rt.isContainerAdbReady()) {
            val msg = "容器内预装 ADB 组件同步失败，请检查存储空间后重试"
            lastErrorMessage = msg
            return mapOf("ok" to false, "error" to msg, "status" to getStatusSync())
        }

        pairingModeActive = true
        lastErrorMessage = null
        lastStatusMessage = if (discoveredPairingPort > 0) {
            "已发现配对服务（端口 $discoveredPairingPort），请在通知栏或下方输入 6 位配对码"
        } else {
            "正在监听无线调试配对服务… 请前往「开发者选项 → 无线调试 → 使用配对码配对设备」"
        }

        // Keep process foreground-protected & Wi-Fi active while user switches into System Settings!
        GrassBagEngineService.startOrUpdate(
            ctx = appCtx,
            heading = "GrassBag 正在等待无线调试配对",
            detail = "请在「开发者选项 → 无线调试」中点击「使用配对码配对设备」并在通知栏填入配对码",
            wakeLockMs = 6 * 60 * 1000L,
            holdWifiLock = true
        )

        startPairingDiscovery()

        if (discoveredPairingPort > 0) {
            postOrUpdatePairingNotification(
                title = "已发现无线调试配对服务（端口 $discoveredPairingPort）",
                text = "请直接在此通知点击「输入 6 位配对码」填入数字完成配对与连接！",
                includeRemoteInput = true,
                ongoing = true
            )
        } else {
            postOrUpdatePairingNotification(
                title = "正在搜索无线调试配对服务…",
                text = "请打开系统「开发者选项 → 无线调试 → 使用配对码配对设备」，发现端口后可直接在通知栏输入 6 位配对码（也支持输入「端口 配对码」）",
                includeRemoteInput = true,
                ongoing = true
            )
        }

        // Also opportunistically try connecting right away if the user had already paired previously!
        if (hasSavedAdbKeypair(rt) && discoveredConnectPort > 0 && connectedAdbSerial.isBlank()) {
            worker.execute { connectWirelessAdbSync(discoveredConnectHost, discoveredConnectPort, silent = true) }
        }

        val snap = getStatusSync()
        for (l in listeners) runCatching { l(snap) }
        return mapOf("ok" to true, "status" to snap)
    }

    fun stopWirelessPairingModeSync(clearMessage: Boolean = false): Map<String, Any?> {
        pairingModeActive = false
        pairingBusy = false
        discoveredPairingPort = 0
        discoveredPairingHost = ""
        stopPairingDiscoveryOnly()
        cancelPairingNotification()
        if (clearMessage) {
            lastStatusMessage = "已取消无线调试配对"
            lastErrorMessage = null
        }
        val rt = RuntimeController.peekInstance()
        if (rt == null || !rt.ownsForegroundService()) {
            if (!GrassBagEngineService.hasNativeActiveWork()) {
                GrassBagEngineService.stop(appCtx)
            }
        }
        val snap = getStatusSync()
        for (l in listeners) runCatching { l(snap) }
        return mapOf("ok" to true, "status" to snap)
    }

    private data class ParsedPairingInput(
        val host: String?,
        val port: Int?,
        val code: String
    )

    private fun parsePairingUserInput(rawInput: String, explicitHost: String?, explicitPort: Int?): ParsedPairingInput? {
        val trimmed = rawInput.trim()
        if (trimmed.isEmpty()) return null
        // Case 1: explicit `<host>:<port> <code>` or `<port> <code>` typed into notification RemoteInput
        val hostPortCode = Regex("""^([0-9a-zA-Z.:-]+):(\d{2,5})[\s,;/]+(\d{6})$""").matchEntire(trimmed)
        if (hostPortCode != null) {
            return ParsedPairingInput(
                host = hostPortCode.groupValues[1],
                port = hostPortCode.groupValues[2].toIntOrNull(),
                code = hostPortCode.groupValues[3]
            )
        }
        val portAndCode = Regex("""^(\d{4,5})[\s,;:/-]+(\d{6})$""").matchEntire(trimmed)
        if (portAndCode != null) {
            return ParsedPairingInput(
                host = explicitHost,
                port = portAndCode.groupValues[1].toIntOrNull(),
                code = portAndCode.groupValues[2]
            )
        }
        // Case 2: standard 6-digit pairing code (allow spaces like `123 456`)
        val digitsOnly = trimmed.filter { it.isDigit() }
        if (digitsOnly.length == 6) {
            return ParsedPairingInput(
                host = explicitHost,
                port = explicitPort?.takeIf { it in 1..65535 },
                code = digitsOnly
            )
        }
        return null
    }

    fun handleNotificationPairingInput(rawInput: String, onSettled: (() -> Unit)? = null) {
        worker.execute {
            try {
                postOrUpdatePairingNotification(
                    title = "正在配对并连接本机无线 ADB…",
                    text = "正在校验配对码并建立本机 TLS 调试连接，请稍候…",
                    includeRemoteInput = false,
                    indeterminateProgress = true,
                    ongoing = true
                )
                val res = pairWirelessAdbSync(rawCodeInput = rawInput, explicitHost = null, explicitPort = null)
                if (res["ok"] == true) {
                    val connected = res["connected"] == true
                    postOrUpdatePairingNotification(
                        title = if (connected) "无线 ADB 配对并连接成功" else "无线 ADB 配对成功",
                        text = if (connected) {
                            "已连接本机 ADB（${connectedAdbSerial}）。点击下方「一键开放全部权限」即可免进设置自动开启全部权限！"
                        } else {
                            "已完成配对，请返回 GrassBag 点击连接或保持无线调试开启。"
                        },
                        includeRemoteInput = false,
                        includeOneTapGrantAction = connected,
                        ongoing = false
                    )
                } else {
                    val err = res["error"]?.toString() ?: "配对失败，请核对 6 位配对码后重试"
                    postOrUpdatePairingNotification(
                        title = "无线 ADB 配对未成功",
                        text = "$err（若配对弹窗已刷新，请直接重新输入最新 6 位配对码）",
                        includeRemoteInput = true,
                        ongoing = true
                    )
                }
            } finally {
                onSettled?.invoke()
            }
        }
    }

    fun pairWirelessAdbSync(
        rawCodeInput: String,
        explicitHost: String? = null,
        explicitPort: Int? = null
    ): Map<String, Any?> {
        val rt = ensureRuntime()
        if (rt == null || runCatching { rt.getStatus()["containerExtracted"] != true }.getOrDefault(true)) {
            val err = "请先初始化本机 Ubuntu 容器后再执行无线 ADB 配对"
            lastErrorMessage = err
            return mapOf("ok" to false, "error" to err, "status" to getStatusSync())
        }
        val parsed = parsePairingUserInput(rawCodeInput, explicitHost, explicitPort)
        if (parsed == null) {
            val err = "请输入有效的 6 位数字配对码（若未自动发现端口，也可输入「端口 配对码」，例如 39123 482915）"
            lastErrorMessage = err
            return mapOf("ok" to false, "error" to err, "status" to getStatusSync())
        }
        // Wait briefly up to 1.8s if mDNS resolution is just finishing right as the user hits submit
        var pairPort = parsed.port ?: discoveredPairingPort
        if (pairPort <= 0) {
            val deadline = SystemClock.elapsedRealtime() + 1800L
            while (pairPort <= 0 && SystemClock.elapsedRealtime() < deadline) {
                runCatching { Thread.sleep(150) }
                pairPort = discoveredPairingPort
            }
        }
        if (pairPort !in 1..65535) {
            val err = "尚未检测到无线调试配对端口，请确认已在系统「无线调试」中保持「使用配对码配对设备」弹窗开启，或手动填入配对端口号"
            lastErrorMessage = err
            return mapOf("ok" to false, "code" to "missing_pair_port", "error" to err, "status" to getStatusSync())
        }

        pairingBusy = true
        lastErrorMessage = null
        lastStatusMessage = "正在与本机端口 $pairPort 配对…"
        emitStateAsync()

        try {
            val candidateHosts = listOfNotNull(
                parsed.host?.trim()?.takeIf { it.isNotEmpty() },
                discoveredPairingHost.trim().takeIf { it.isNotEmpty() },
                "127.0.0.1"
            ).distinct()

            var pairedOk = false
            var lastPairDiag = ""
            for (h in candidateHosts) {
                val res = rt.execContainerAdbCommandSync(
                    adbArgs = listOf("pair", "$h:$pairPort", parsed.code),
                    timeoutMs = 20_000L
                )
                val combined = "${res.stdout}\n${res.stderr}\n${res.error.orEmpty()}".trim()
                lastPairDiag = combined
                val successText = combined.contains("Successfully paired", ignoreCase = true) &&
                    !combined.contains("Failed:", ignoreCase = true)
                if (res.ok && successText) {
                    pairedOk = true
                    break
                }
            }

            if (!pairedOk) {
                val err = when {
                    lastPairDiag.contains("Wrong password", ignoreCase = true) ||
                        lastPairDiag.contains("connection was dropped", ignoreCase = true) ->
                        "配对码错误或系统配对弹窗已关闭失效，请重新打开「使用配对码配对设备」并输入最新 6 位配对码"
                    lastPairDiag.contains("Connection refused", ignoreCase = true) ->
                        "配对端口 $pairPort 连接被拒绝（系统配对码弹窗可能已关闭），请重新点开配对弹窗再试"
                    else -> "配对失败：${lastPairDiag.lines().lastOrNull { it.isNotBlank() } ?: "请检查无线调试状态"}"
                }
                lastErrorMessage = err
                lastStatusMessage = err
                return mapOf("ok" to false, "error" to err, "status" to getStatusSync())
            }

            // Pairing succeeded! Stop pairing mDNS discovery and immediately auto-connect `_adb-tls-connect._tcp`!
            pairingModeActive = false
            discoveredPairingPort = 0
            discoveredPairingHost = ""
            stopPairingDiscoveryOnly()
            ensureConnectDiscoveryStarted()

            var cPort = discoveredConnectPort
            if (cPort <= 0) {
                val deadline = SystemClock.elapsedRealtime() + 4200L
                while (cPort <= 0 && SystemClock.elapsedRealtime() < deadline) {
                    runCatching { Thread.sleep(200) }
                    cPort = discoveredConnectPort
                }
            }

            val connectRes = if (cPort > 0) {
                connectWirelessAdbSync(discoveredConnectHost, cPort, silent = false)
            } else {
                refreshConnectedAdbDevicesSync(rt, force = true)
                if (connectedAdbSerial.isNotBlank()) {
                    mapOf("ok" to true)
                } else {
                    mapOf("ok" to false, "error" to "已完成配对，正在等待无线调试连接端口广播（也可手动填入无线调试主页面的端口号点击连接）")
                }
            }
            val connectedNow = connectedAdbSerial.isNotBlank() || connectRes["ok"] == true
            if (connectedNow) {
                lastErrorMessage = null
                lastStatusMessage = "无线 ADB 已配对并连接成功（$connectedAdbSerial）"
            } else {
                lastErrorMessage = null
                lastStatusMessage = "配对已完成！如未自动连接，请填入无线调试主界面的「IP地址和端口」点击连接"
            }
            val snap = getStatusSync(forceProbeAdb = true)
            for (l in listeners) runCatching { l(snap) }
            return mapOf(
                "ok" to true,
                "paired" to true,
                "connected" to connectedNow,
                "serial" to connectedAdbSerial,
                "status" to snap
            )
        } finally {
            pairingBusy = false
            val rtCheck = RuntimeController.peekInstance()
            if (!pairingModeActive && (rtCheck == null || !rtCheck.ownsForegroundService()) && !GrassBagEngineService.hasNativeActiveWork()) {
                GrassBagEngineService.stop(appCtx)
            }
            emitStateAsync()
        }
    }

    fun connectWirelessAdbSync(
        explicitHost: String? = null,
        explicitPort: Int? = null,
        silent: Boolean = false
    ): Map<String, Any?> {
        val rt = ensureRuntime()
        if (rt == null || runCatching { rt.getStatus()["containerExtracted"] != true }.getOrDefault(true)) {
            val err = "请先初始化本机 Ubuntu 容器后再连接无线 ADB"
            if (!silent) lastErrorMessage = err
            return mapOf("ok" to false, "error" to err, "status" to getStatusSync())
        }
        ensureConnectDiscoveryStarted()
        val port = explicitPort?.takeIf { it in 1..65535 } ?: discoveredConnectPort
        if (port !in 1..65535) {
            refreshConnectedAdbDevicesSync(rt, force = true)
            if (connectedAdbSerial.isNotBlank()) {
                lastErrorMessage = null
                lastStatusMessage = "已连接本机 ADB（$connectedAdbSerial）"
                val snap = getStatusSync()
                for (l in listeners) runCatching { l(snap) }
                return mapOf("ok" to true, "serial" to connectedAdbSerial, "status" to snap)
            }
            val err = "未自动发现无线调试连接端口，请确认系统「无线调试」开关已打开，或手动输入无线调试页面显示的端口号"
            if (!silent) lastErrorMessage = err
            return mapOf("ok" to false, "code" to "missing_connect_port", "error" to err, "status" to getStatusSync())
        }

        val candidateHosts = listOfNotNull(
            explicitHost?.trim()?.takeIf { it.isNotEmpty() },
            discoveredConnectHost.trim().takeIf { it.isNotEmpty() },
            "127.0.0.1"
        ).distinct()

        var lastDiag = ""
        for (h in candidateHosts) {
            val target = "$h:$port"
            val res = rt.execContainerAdbCommandSync(
                adbArgs = listOf("connect", target),
                timeoutMs = 14_000L
            )
            val combined = "${res.stdout}\n${res.stderr}\n${res.error.orEmpty()}".trim()
            lastDiag = combined
            val looksConnected = (combined.contains("connected to", ignoreCase = true) ||
                combined.contains("already connected to", ignoreCase = true)) &&
                !combined.contains("failed to connect", ignoreCase = true) &&
                !combined.contains("cannot connect", ignoreCase = true)
            if (looksConnected) {
                refreshConnectedAdbDevicesSync(rt, force = true)
                if (connectedAdbSerial.isNotBlank()) {
                    lastErrorMessage = null
                    lastStatusMessage = "已连接本机无线 ADB（$connectedAdbSerial）"
                    val snap = getStatusSync()
                    for (l in listeners) runCatching { l(snap) }
                    return mapOf("ok" to true, "serial" to connectedAdbSerial, "status" to snap)
                }
            }
        }

        val err = when {
            lastDiag.contains("failed to authenticate", ignoreCase = true) ||
                lastDiag.contains("unauthorized", ignoreCase = true) ->
                "本机无线调试尚未信任当前密钥，请先通过「使用配对码配对设备」完成一次配对"
            lastDiag.contains("Connection refused", ignoreCase = true) ->
                "连接端口 $port 被拒绝，请确认系统「无线调试」开关处于开启状态"
            else -> "连接无线 ADB 失败：${lastDiag.lines().lastOrNull { it.isNotBlank() } ?: "请先完成配对"}"
        }
        if (!silent) {
            lastErrorMessage = err
            lastStatusMessage = err
        }
        return mapOf("ok" to false, "error" to err, "status" to getStatusSync())
    }

    fun disconnectWirelessAdbSync(): Map<String, Any?> {
        val rt = ensureRuntime()
        if (rt != null && rt.isContainerAdbReady()) {
            runCatching { rt.execContainerAdbCommandSync(listOf("disconnect"), timeoutMs = 8_000L) }
        }
        connectedAdbSerial = ""
        lastErrorMessage = null
        lastStatusMessage = "已断开无线 ADB 连接"
        val snap = getStatusSync()
        for (l in listeners) runCatching { l(snap) }
        return mapOf("ok" to true, "status" to snap)
    }

    private fun refreshConnectedAdbDevicesSync(rt: RuntimeController, force: Boolean = false): String {
        val now = SystemClock.elapsedRealtime()
        if (!force && now - lastAdbProbeMs < 2500L) return connectedAdbSerial
        lastAdbProbeMs = now
        val res = rt.execContainerAdbCommandSync(listOf("devices"), timeoutMs = 8_000L)
        if (!res.ok) {
            connectedAdbSerial = ""
            return ""
        }
        val localIps = collectLocalDeviceIps()
        var foundSerial = ""
        for (rawLine in res.stdout.lines()) {
            val line = rawLine.trim()
            if (line.isEmpty() || line.startsWith("List of devices") || line.startsWith("* ")) continue
            val parts = line.split(Regex("""\s+"""))
            if (parts.size >= 2 && parts[1] == "device") {
                val serial = parts[0]
                if (serial == "shizuku-local") continue
                val serialHost = serial.substringBeforeLast(':', "")
                if (serialHost.isEmpty() || serialHost in localIps || serial.startsWith("emulator-")) {
                    foundSerial = serial
                    break
                }
            }
        }
        connectedAdbSerial = foundSerial
        return foundSerial
    }

    // -------------------------------------------------------------------------
    // Unified Privileged Execution & 1-Tap Grant All Permissions
    // -------------------------------------------------------------------------

    fun execPrivilegedShellSync(shellCmd: String, timeoutMs: Long = 22_000L): ShellExecResult {
        // 1. Prefer direct Shizuku Binder execution when authorized (0 TCP overhead, works even before container bootstrap!)
        if (isShizukuAuthorized()) {
            return execViaShizukuSync(shellCmd, timeoutMs)
        }
        // 2. Fall back to connected local Wireless ADB inside the Ubuntu container
        val rt = ensureRuntime()
        if (rt != null && rt.isContainerAdbReady()) {
            var serial = refreshConnectedAdbDevicesSync(rt, force = false)
            if (serial.isBlank() && discoveredConnectPort > 0 && hasSavedAdbKeypair(rt)) {
                connectWirelessAdbSync(discoveredConnectHost, discoveredConnectPort, silent = true)
                serial = connectedAdbSerial
            }
            if (serial.isNotBlank()) {
                val res = rt.execContainerAdbCommandSync(
                    adbArgs = listOf("-s", serial, "shell", shellCmd),
                    timeoutMs = timeoutMs
                )
                return ShellExecResult(
                    ok = res.ok,
                    exitCode = res.exitCode,
                    stdout = res.stdout,
                    stderr = res.stderr,
                    channel = "wireless_adb",
                    error = res.error
                )
            }
        }
        return ShellExecResult(
            ok = false,
            exitCode = 126,
            stdout = "",
            stderr = "",
            channel = "none",
            error = "尚未授权 Shizuku 或连接无线调试 ADB，请先完成其中任意一种授权"
        )
    }

    /**
     * Grants all GrassBag Android permissions in a single atomic privileged shell invocation:
     *  - Unlocks Android 13+ `ACCESS_RESTRICTED_SETTINGS`
     *  - Enables (or cleanly re-binds if stuck) `GrassBagAccessibilityService` while preserving all
     *    existing user accessibility services
     *  - Grants `SYSTEM_ALERT_WINDOW` (overlay), `MANAGE_EXTERNAL_STORAGE` / storage permissions,
     *    `POST_NOTIFICATIONS`, `RECORD_AUDIO`, and `CAMERA`
     *  - Whitelists GrassBag from Doze / battery optimization (`deviceidle whitelist`) and allows
     *    unrestricted background execution (`RUN_IN_BACKGROUND` + `RUN_ANY_IN_BACKGROUND`)
     *  - Best-effort relaxes Android 12+ phantom-process killer limit for stable background Linux containers
     */
    fun grantAllPermissionsSync(): Map<String, Any?> {
        if (!::appCtx.isInitialized) {
            return mapOf("ok" to false, "error" to "应用上下文未就绪")
        }
        grantAllBusy = true
        emitStateAsync()
        try {
            val pkg = appCtx.packageName
            val a11yFull = "$pkg/${GrassBagAccessibilityService::class.java.name}"
            val a11yShort = "$pkg/.GrassBagAccessibilityService"
            val sdk = Build.VERSION.SDK_INT
            val wasSystemBound = GrassBagAccessibilityService.isSystemServiceActive(appCtx)
            val wasSettingOn = GrassBagAccessibilityService.isSettingEnabled(appCtx, precheckedSystemBound = wasSystemBound)
            val forceRebind = wasSettingOn && !GrassBagAccessibilityService.isRunning()

            val script = buildString {
                append("PKG='$pkg'; ")
                append("A11Y_FULL='$a11yFull'; ")
                append("A11Y_SHORT='$a11yShort'; ")
                append("run_op() { \"\$@\" >/dev/null 2>&1 || true; }; ")

                // 0. Android 13+ Restricted Settings unlock so Accessibility never blocks
                if (sdk >= 33) {
                    append("run_op cmd appops set \"\$PKG\" ACCESS_RESTRICTED_SETTINGS allow; ")
                    append("run_op appops set \"\$PKG\" ACCESS_RESTRICTED_SETTINGS allow; ")
                }

                // 1. Accessibility Service (preserving other enabled services; clean toggle-off/on if stuck!)
                append("CUR_A11Y=\$(settings get secure enabled_accessibility_services 2>/dev/null || echo ''); ")
                append("if [ \"\$CUR_A11Y\" = 'null' ]; then CUR_A11Y=''; fi; ")
                append("CLEAN_LIST=''; ")
                append("OLD_IFS=\"\$IFS\"; IFS=':'; ")
                append("for item in \$CUR_A11Y; do ")
                append("  if [ -n \"\$item\" ] && [ \"\$item\" != \"\$A11Y_FULL\" ] && [ \"\$item\" != \"\$A11Y_SHORT\" ]; then ")
                append("    if [ -z \"\$CLEAN_LIST\" ]; then CLEAN_LIST=\"\$item\"; else CLEAN_LIST=\"\${CLEAN_LIST}:\${item}\"; fi; ")
                append("  fi; ")
                append("done; ")
                append("IFS=\"\$OLD_IFS\"; ")
                if (forceRebind) {
                    append("settings put secure enabled_accessibility_services \"\$CLEAN_LIST\" >/dev/null 2>&1 || true; ")
                    append("sleep 0.25; ")
                }
                append("if [ -z \"\$CLEAN_LIST\" ]; then NEXT_A11Y=\"\$A11Y_FULL\"; else NEXT_A11Y=\"\${CLEAN_LIST}:\${A11Y_FULL}\"; fi; ")
                append("if settings put secure enabled_accessibility_services \"\$NEXT_A11Y\" >/dev/null 2>&1 && ")
                append("   settings put secure accessibility_enabled 1 >/dev/null 2>&1; then ")
                append("  echo 'GB_GRANT:accessibility:ok'; ")
                append("else echo 'GB_GRANT:accessibility:warn'; fi; ")

                // 2. Overlay (SYSTEM_ALERT_WINDOW)
                append("if cmd appops set \"\$PKG\" SYSTEM_ALERT_WINDOW allow >/dev/null 2>&1 || appops set \"\$PKG\" SYSTEM_ALERT_WINDOW allow >/dev/null 2>&1; then ")
                append("  echo 'GB_GRANT:overlay:ok'; else echo 'GB_GRANT:overlay:warn'; fi; ")

                // 3. Battery optimization whitelist & unrestricted background run
                append("run_op dumpsys deviceidle whitelist +\"\$PKG\"; ")
                append("run_op cmd deviceidle whitelist +\"\$PKG\"; ")
                append("run_op cmd appops set \"\$PKG\" RUN_IN_BACKGROUND allow; ")
                append("run_op cmd appops set \"\$PKG\" RUN_ANY_IN_BACKGROUND allow; ")
                append("run_op cmd appops set \"\$PKG\" WAKE_LOCK allow; ")
                append("run_op am set-standby-bucket \"\$PKG\" active; ")
                append("echo 'GB_GRANT:battery:ok'; ")

                // 4. All Files Access / External Storage
                if (sdk >= 30) {
                    append("if cmd appops set \"\$PKG\" MANAGE_EXTERNAL_STORAGE allow >/dev/null 2>&1 || appops set \"\$PKG\" MANAGE_EXTERNAL_STORAGE allow >/dev/null 2>&1; then ")
                    append("  echo 'GB_GRANT:storage:ok'; else echo 'GB_GRANT:storage:warn'; fi; ")
                } else {
                    append("run_op pm grant \"\$PKG\" android.permission.READ_EXTERNAL_STORAGE; ")
                    append("run_op pm grant \"\$PKG\" android.permission.WRITE_EXTERNAL_STORAGE; ")
                    append("echo 'GB_GRANT:storage:ok'; ")
                }
                append("run_op pm grant \"\$PKG\" android.permission.READ_MEDIA_IMAGES; ")
                append("run_op pm grant \"\$PKG\" android.permission.READ_MEDIA_VIDEO; ")
                append("run_op pm grant \"\$PKG\" android.permission.READ_MEDIA_AUDIO; ")

                // 5. Notifications (Android 13+ POST_NOTIFICATIONS + AppOps)
                if (sdk >= 33) {
                    append("run_op pm grant \"\$PKG\" android.permission.POST_NOTIFICATIONS; ")
                }
                append("run_op cmd appops set \"\$PKG\" POST_NOTIFICATION allow; ")
                append("echo 'GB_GRANT:notifications:ok'; ")

                // 6. Microphone & Camera runtime permissions
                append("run_op pm grant \"\$PKG\" android.permission.RECORD_AUDIO; ")
                append("run_op cmd appops set \"\$PKG\" RECORD_AUDIO allow; ")
                append("run_op pm grant \"\$PKG\" android.permission.CAMERA; ")
                append("run_op cmd appops set \"\$PKG\" CAMERA allow; ")
                append("echo 'GB_GRANT:microphone:ok'; ")

                // 7. Best-effort Android 12+ Phantom Process Killer relaxation for container stability
                if (sdk >= 31) {
                    append("run_op settings put global settings_enable_monitor_phantom_procs false; ")
                    append("run_op device_config set_sync_disabled_for_tests persistent; ")
                    append("run_op device_config put activity_manager max_phantom_processes 2147483647; ")
                    append("echo 'GB_GRANT:phantom_procs:ok'; ")
                }
            }

            val execRes = execPrivilegedShellSync(script, timeoutMs = 25_000L)
            if (!execRes.ok && execRes.channel == "none") {
                lastErrorMessage = execRes.error
                return mapOf(
                    "ok" to false,
                    "error" to (execRes.error ?: "尚未完成 Shizuku 或无线 ADB 授权"),
                    "status" to getStatusSync()
                )
            }

            val grantedItems = LinkedHashMap<String, String>()
            for (line in execRes.stdout.lines()) {
                val trimmed = line.trim()
                if (trimmed.startsWith("GB_GRANT:")) {
                    val parts = trimmed.split(':')
                    if (parts.size >= 3) {
                        grantedItems[parts[1]] = parts[2]
                    }
                }
            }

            // Wait up to ~950ms for AccessibilityManagerService to bind `GrassBagAccessibilityService`
            // so Flutter's immediate `permissions.status` refresh sees `accessibilityEnabled == true`!
            val bindDeadline = SystemClock.elapsedRealtime() + 950L
            while (!GrassBagAccessibilityService.isRunning() && SystemClock.elapsedRealtime() < bindDeadline) {
                runCatching { Thread.sleep(95) }
            }

            val channelLabel = if (execRes.channel == "shizuku") "Shizuku" else "本机无线 ADB"
            if (grantedItems.isEmpty() && !execRes.ok) {
                val err = "通过 $channelLabel 授权权限失败：${execRes.error ?: "命令执行异常"}"
                lastErrorMessage = err
                return mapOf("ok" to false, "channel" to execRes.channel, "error" to err, "status" to getStatusSync())
            }

            lastErrorMessage = null
            lastStatusMessage = "已通过 $channelLabel 一键开放系统权限"
            val snap = getStatusSync()
            for (l in listeners) runCatching { l(snap) }
            return mapOf(
                "ok" to true,
                "channel" to execRes.channel,
                "channelLabel" to channelLabel,
                "items" to grantedItems,
                "accessibilityBound" to GrassBagAccessibilityService.isRunning(),
                "status" to snap
            )
        } finally {
            grantAllBusy = false
            emitStateAsync()
        }
    }
}
