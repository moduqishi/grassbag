package dev.grassbag.grassbag

import android.Manifest
import android.annotation.SuppressLint
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.database.ContentObserver
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.Parcel
import android.os.ParcelFileDescriptor
import android.os.Process as AndroidProcess
import android.os.ResultReceiver
import android.os.SystemClock
import android.provider.Settings
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.RemoteInput
import androidx.core.content.ContextCompat
import androidx.core.content.edit
import rikka.shizuku.Shizuku
import rikka.shizuku.ShizukuBinderWrapper
import rikka.shizuku.ShizukuRemoteProcess
import rikka.shizuku.SystemServiceHelper
import java.io.ByteArrayOutputStream
import java.io.Closeable
import java.io.File
import java.io.InputStream
import java.lang.reflect.Method
import java.net.Inet4Address
import java.net.NetworkInterface
import java.util.concurrent.Callable
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArraySet
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.Semaphore
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.locks.ReentrantLock

/**
 * Unified Android Privileged ADB & Shizuku Engine for GrassBag:
 *  1. Direct Non-Blocking Shizuku Execution Engine (`ShizukuBinderWrapper` + `RishService`):
 *     - Eliminates deprecated `Shizuku.newProcess()` hangs by routing permission grants and system
 *       service commands directly over Binder (`SHELL_COMMAND_TRANSACTION = 0x5f434d44` via
 *       `ShizukuBinderWrapper` + `SystemServiceHelper`, zero `fork`/`sh` overhead, < 15ms), and
 *       routing general `adb shell` commands through Shizuku's native C `RishService`
 *       (`TRANSACTION_createHost = 30000` / `TRANSACTION_getExitCode = 30002`) with hard bounded
 *       watchdog timeouts so frozen `shizuku_server` processes (e.g. OriginOS cgroup freezer)
 *       never stall callers.
 *     - Live server permission & execution health verification (`probeShizukuHealthSync`), automatically
 *       clearing stale `Shizuku.permissionGranted` client caches and refusing to advertise a fake
 *       `shizuku-local` virtual device when `shizuku_server` is unresponsive.
 *     - Permanently grants `android.permission.WRITE_SECURE_SETTINGS` to GrassBag on first privileged
 *       pass so Accessibility self-healing (`Settings.Secure`) and 1-tap Wireless Debugging re-enable
 *       work in-process anytime—even when both Shizuku and Wireless ADB are offline.
 *  2. Shizuku-style Direct Wireless Debugging Pairing & Connection (`SDK >= 30`, Android 11+):
 *     - Real-time mDNS (`NsdManager`) discovery of `_adb-tls-pairing._tcp` & `_adb-tls-connect._tcp`
 *       restricted strictly to this device's own network interfaces.
 *     - Interactive Notification with inline `RemoteInput` so users can enter the 6-digit pairing
 *       code directly from the notification shade without closing Android Settings' pairing dialog.
 *     - Persistent `/root/.android/adbkey` inside the Ubuntu container volume + automatic background
 *       reconnection whenever Wireless Debugging is toggled on.
 *  3. One-Tap Batch Permission Auto-Granter (`grantAllPermissionsSync`).
 */
@SuppressLint("StaticFieldLeak") // Stores only process-scoped applicationContext.
object AdbPrivilegeController {
    private const val TAG = "GrassBagAdbPriv"
    private const val SHIZUKU_PKG = "moe.shizuku.privileged.api"
    private const val SHIZUKU_DESCRIPTOR = "moe.shizuku.server.IShizukuService"
    private const val TRANSACTION_SHIZUKU_CHECK_SELF_PERMISSION = 16
    private const val TRANSACTION_RISH_CREATE_HOST = 30000
    private const val TRANSACTION_RISH_GET_EXIT_CODE = 30002
    private const val BINDER_SHELL_COMMAND_TRANSACTION =
        ('_'.code shl 24) or ('C'.code shl 16) or ('M'.code shl 8) or 'D'.code // 0x5f434d44

    private val DEFAULT_RISH_ENV = arrayOf(
        "RISH_PRESERVE_ENV=1",
        "PATH=/product/bin:/apex/com.android.runtime/bin:/apex/com.android.art/bin:/system_ext/bin:/system/bin:/system/xbin:/odm/bin:/vendor/bin",
        "HOME=/data/local/tmp",
        "TMPDIR=/data/local/tmp"
    )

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
        val channel: String, // "shizuku" | "wireless_adb" | "secure_settings" | "none"
        val error: String? = null
    )

    private sealed interface BoundedIpcOutcome<out T> {
        data class Value<T>(val value: T) : BoundedIpcOutcome<T>
        data object TimedOut : BoundedIpcOutcome<Nothing>
        data class Failed(val error: Throwable) : BoundedIpcOutcome<Nothing>
    }

    /**
     * Tracks ownership of Binder-transmitted [ParcelFileDescriptor]s across bounded IPC timeouts.
     * Once a worker thread claims ownership ([claimForUse]), the caller thread MUST NOT close the
     * descriptors even after timeout/cancellation; the worker's own `finally` block closes them
     * via [closeAfterUse] after `Binder.transact()` returns. If the worker never starts (permit
     * timeout, rejected submission, or cancelled while queued), [closeIfNeverStarted] closes them
     * atomically and prevents a late-starting worker from touching closed FDs.
     */
    internal class OwnedCloseablesGuard(private val closeables: List<Closeable>) {
        private val state = AtomicInteger(STATE_PENDING)

        fun claimForUse(): Boolean = state.compareAndSet(STATE_PENDING, STATE_IN_FLIGHT)

        fun closeAfterUse() {
            if (state.getAndSet(STATE_CLOSED) != STATE_CLOSED) {
                closeAll()
            }
        }

        fun closeIfNeverStarted(): Boolean {
            if (state.compareAndSet(STATE_PENDING, STATE_CLOSED)) {
                closeAll()
                return true
            }
            return false
        }

        fun isClosed(): Boolean = state.get() == STATE_CLOSED

        private fun closeAll() {
            for (c in closeables) {
                runCatching { c.close() }
            }
        }

        companion object {
            private const val STATE_PENDING = 0
            private const val STATE_IN_FLIGHT = 1
            private const val STATE_CLOSED = 2
        }
    }

    private val initialized = AtomicBoolean(false)
    private lateinit var appCtx: Context
    private val mainHandler = Handler(Looper.getMainLooper())
    private val worker = Executors.newCachedThreadPool { r ->
        Thread(r, "grassbag-adb-priv").apply { isDaemon = true }
    }
    private val shizukuIpcPool = Executors.newCachedThreadPool { r ->
        Thread(r, "grassbag-shizuku-ipc").apply { isDaemon = true }
    }
    // Cap concurrent synchronous Binder calls into shizuku_server so an OEM-frozen shizuku_server
    // (cgroup.freeze = 1 on OriginOS / ColorOS) can never exhaust worker threads.
    private val shizukuIpcPermits = Semaphore(4)
    // RishService keys active RishHost instances by client PID (`HOSTS.put(callingPid, host)`),
    // so concurrent Rish shell calls from our PID must execute sequentially.
    private val rishExecLock = ReentrantLock()

    private val nsdResolveExecutor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "grassbag-adb-nsd-resolve").apply { isDaemon = true }
    }

    private val listeners = CopyOnWriteArraySet<(Map<String, Any?>) -> Unit>()
    private val reqSeq = AtomicInteger(4200)
    private val pendingShizukuRequests = ConcurrentHashMap<Int, (Boolean) -> Unit>()

    @Volatile
    private var shizukuNewProcessMethod: Method? = null

    @Volatile
    private var lastShizukuBinderHash: Int = 0
    @Volatile
    private var lastShizukuPermCheckMs: Long = 0L
    @Volatile
    private var cachedShizukuAuthorized: Boolean = false
    @Volatile
    private var lastShizukuHealthProbeMs: Long = 0L
    @Volatile
    private var cachedShizukuBinderHealthy: Boolean = false
    @Volatile
    private var cachedShizukuShellHealthy: Boolean = false
    @Volatile
    private var cachedShizukuHealthy: Boolean = false
    @Volatile
    private var cachedShizukuHealthError: String? = null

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
    private val autoHealInFlight = AtomicBoolean(false)
    @Volatile
    private var lastAutoHealAttemptMs: Long = 0L
    @Volatile
    private var manualA11ySettingsOpenedAtMs: Long = 0L

    private const val PREFS_PRIV = "gb_adb_priv_v1"
    private const val KEY_A11Y_AUTO_HEAL_ARMED = "a11y_auto_heal_armed"

    fun isAccessibilityAutoHealArmed(): Boolean {
        if (!::appCtx.isInitialized) return false
        val sp = appCtx.getSharedPreferences(PREFS_PRIV, Context.MODE_PRIVATE)
        return sp.getBoolean(KEY_A11Y_AUTO_HEAL_ARMED, false)
    }

    fun setAccessibilityAutoHealArmed(armed: Boolean) {
        if (!::appCtx.isInitialized) return
        appCtx.getSharedPreferences(PREFS_PRIV, Context.MODE_PRIVATE).edit {
            putBoolean(KEY_A11Y_AUTO_HEAL_ARMED, armed)
        }
    }

    /**
     * Called when the user explicitly taps manual "无障碍设置" in GrassBag so if they intentionally
     * flip the switch OFF inside System Settings within the next 45s, the watchdog respects their choice.
     */
    fun noteManualAccessibilitySettingsOpened() {
        manualA11ySettingsOpenedAtMs = SystemClock.elapsedRealtime()
    }

    fun canAutoEnableAccessibility(): Boolean =
        hasWriteSecureSettingsPermission() ||
            (isShizukuAuthorized() && isShizukuHealthy(forceProbe = false)) ||
            connectedAdbSerial.isNotBlank() ||
            (ensureRuntime()?.let { hasSavedAdbKeypair(it) } == true)

    private fun scheduleAccessibilityAutoHeal(trigger: String, delayMs: Long = 380L) {
        if (!::appCtx.isInitialized) return
        mainHandler.postDelayed({
            worker.execute {
                runCatching {
                    if (GrassBagAccessibilityService.isRunning()) {
                        setAccessibilityAutoHealArmed(true)
                        return@execute
                    }
                    // Respect explicit manual toggle-off in System Settings
                    val recentlyOpenedManualSettings =
                        manualA11ySettingsOpenedAtMs > 0L &&
                            (SystemClock.elapsedRealtime() - manualA11ySettingsOpenedAtMs) < 45_000L
                    if (recentlyOpenedManualSettings && !GrassBagAccessibilityService.isSettingEnabled(appCtx)) {
                        setAccessibilityAutoHealArmed(false)
                        return@execute
                    }
                    if (!isAccessibilityAutoHealArmed() && !GrassBagAccessibilityService.isSettingEnabled(appCtx)) {
                        return@execute
                    }
                    val now = SystemClock.elapsedRealtime()
                    if (now - lastAutoHealAttemptMs < 3_500L) return@execute
                    if (!canAutoEnableAccessibility()) return@execute
                    ensureAccessibilityEnabledAndBoundSync(timeoutMs = 2_800L, trigger = trigger)
                }
            }
        }, delayMs)
    }

    private val binderReceivedListener = Shizuku.OnBinderReceivedListener {
        Log.i(TAG, "Shizuku binder received")
        invalidateShizukuHealthCache()
        emitStateAsync(forceProbeShizuku = true)
    }

    private val binderDeadListener = Shizuku.OnBinderDeadListener {
        Log.i(TAG, "Shizuku binder dead")
        invalidateShizukuHealthCache()
        resetShizukuStaticPermissionCache()
        emitStateAsync()
    }

    private val permissionResultListener =
        Shizuku.OnRequestPermissionResultListener { requestCode, grantResult ->
            val granted = grantResult == PackageManager.PERMISSION_GRANTED
            invalidateShizukuHealthCache()
            if (!granted) {
                resetShizukuStaticPermissionCache()
                lastErrorMessage = "Shizuku 授权未通过"
                lastStatusMessage = "Shizuku 授权已被拒绝"
            } else {
                cachedShizukuAuthorized = true
                lastShizukuPermCheckMs = SystemClock.elapsedRealtime()
                lastErrorMessage = null
                lastStatusMessage = "已获得 Shizuku ADB 授权"
            }
            pendingShizukuRequests.remove(requestCode)?.invoke(granted)
            emitStateAsync(forceProbeShizuku = granted)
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

        // Arm auto-heal immediately if Accessibility is currently running or enabled in Settings.Secure,
        // and monitor both live service state & Settings.Secure changes so OEM background auto-close
        // (e.g. OriginOS / HyperOS / ColorOS) is healed automatically whenever ADB/Shizuku/WRITE_SECURE_SETTINGS is authorized!
        runCatching {
            if (GrassBagAccessibilityService.isRunning() || GrassBagAccessibilityService.isSettingEnabled(appCtx)) {
                setAccessibilityAutoHealArmed(true)
            }
            GrassBagAccessibilityService.addStateListener { connected ->
                if (connected) {
                    setAccessibilityAutoHealArmed(true)
                } else {
                    scheduleAccessibilityAutoHeal("a11y_service_unbound", delayMs = 420L)
                }
            }
            appCtx.contentResolver.registerContentObserver(
                Settings.Secure.getUriFor(Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES),
                false,
                object : ContentObserver(mainHandler) {
                    override fun onChange(selfChange: Boolean) {
                        if (GrassBagAccessibilityService.isSettingEnabled(appCtx)) {
                            if (GrassBagAccessibilityService.isRunning()) {
                                setAccessibilityAutoHealArmed(true)
                            } else {
                                scheduleAccessibilityAutoHeal("a11y_setting_on_but_unbound", delayMs = 450L)
                            }
                        } else {
                            scheduleAccessibilityAutoHeal("a11y_setting_cleared", delayMs = 450L)
                        }
                    }
                }
            )
            // Initial startup self-heal check if Accessibility was closed while app was dead
            if (!GrassBagAccessibilityService.isRunning()) {
                scheduleAccessibilityAutoHeal("app_init", delayMs = 600L)
            }
        }

        // Passively start connect-port mDNS watcher & Wi-Fi auto-reconnect on Android 11+ if an ADB keypair exists!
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
            runCatching {
                val cm = appCtx.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
                val req = NetworkRequest.Builder()
                    .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
                    .build()
                cm?.registerNetworkCallback(req, object : ConnectivityManager.NetworkCallback() {
                    override fun onAvailable(network: Network) {
                        worker.execute {
                            runCatching {
                                val rt = ensureRuntime() ?: return@execute
                                if (!hasSavedAdbKeypair(rt) || connectedAdbSerial.isNotBlank()) return@execute
                                if (isShizukuAuthorized() && isShizukuHealthy(forceProbe = false)) return@execute
                                ensureConnectDiscoveryStarted()
                                if (discoveredConnectPort <= 0 && hasWriteSecureSettingsPermission()) {
                                    runCatching {
                                        Settings.Global.putInt(appCtx.contentResolver, "adb_wifi_enabled", 1)
                                    }
                                }
                            }
                        }
                    }
                })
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

    fun hasWriteSecureSettingsPermission(context: Context? = null): Boolean {
        val ctx = context?.applicationContext ?: (if (::appCtx.isInitialized) appCtx else return false)
        return runCatching {
            ContextCompat.checkSelfPermission(ctx, Manifest.permission.WRITE_SECURE_SETTINGS) ==
                PackageManager.PERMISSION_GRANTED
        }.getOrDefault(false)
    }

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
        val b = Shizuku.getBinder()
        b != null && b.pingBinder() && !Shizuku.isPreV11()
    }.getOrDefault(false)

    private fun invalidateShizukuHealthCache() {
        lastShizukuPermCheckMs = 0L
        lastShizukuHealthProbeMs = 0L
        cachedShizukuBinderHealthy = false
        cachedShizukuShellHealthy = false
        cachedShizukuHealthy = false
        cachedShizukuHealthError = null
    }

    private fun resetShizukuStaticPermissionCache() {
        cachedShizukuAuthorized = false
        runCatching {
            val f = Shizuku::class.java.getDeclaredField("permissionGranted")
            f.isAccessible = true
            f.setBoolean(null, false)
        }
    }

    private fun <T> runBoundedShizukuIpc(timeoutMs: Long, block: () -> T): BoundedIpcOutcome<T> {
        val acquireMs = minOf(timeoutMs, 1_200L).coerceAtLeast(150L)
        val acquired = runCatching {
            shizukuIpcPermits.tryAcquire(acquireMs, TimeUnit.MILLISECONDS)
        }.getOrDefault(false)
        if (!acquired) {
            return BoundedIpcOutcome.TimedOut
        }
        val released = AtomicBoolean(false)
        val future = try {
            shizukuIpcPool.submit(Callable {
                try {
                    block()
                } finally {
                    if (released.compareAndSet(false, true)) {
                        shizukuIpcPermits.release()
                    }
                }
            })
        } catch (t: Throwable) {
            if (released.compareAndSet(false, true)) {
                shizukuIpcPermits.release()
            }
            return BoundedIpcOutcome.Failed(t)
        }
        return try {
            BoundedIpcOutcome.Value(future.get(timeoutMs.coerceAtLeast(250L), TimeUnit.MILLISECONDS))
        } catch (_: TimeoutException) {
            future.cancel(true)
            BoundedIpcOutcome.TimedOut
        } catch (t: Throwable) {
            BoundedIpcOutcome.Failed(t.cause ?: t)
        }
    }

    /**
     * Queries `IShizukuService.checkSelfPermission()` directly over Binder with a bounded timeout,
     * bypassing `Shizuku.checkSelfPermission()`'s sticky static `permissionGranted = true` cache
     * (which otherwise stays `true` even after `shizuku_server` restarts on Android 17 / SDK 37
     * where `ShizukuConfigManager` hits `IPackageManager.getInstalledPackages` `NoSuchMethodError`).
     */
    fun isShizukuAuthorized(forceLiveCheck: Boolean = false): Boolean {
        val binder = runCatching { Shizuku.getBinder() }.getOrNull()
        if (binder == null || !runCatching { binder.pingBinder() && !Shizuku.isPreV11() }.getOrDefault(false)) {
            resetShizukuStaticPermissionCache()
            invalidateShizukuHealthCache()
            return false
        }
        val binderHash = System.identityHashCode(binder)
        val now = SystemClock.elapsedRealtime()
        if (binderHash != lastShizukuBinderHash) {
            lastShizukuBinderHash = binderHash
            invalidateShizukuHealthCache()
        }
        if (!forceLiveCheck && lastShizukuPermCheckMs > 0L && now - lastShizukuPermCheckMs < 2_500L) {
            return cachedShizukuAuthorized
        }
        val outcome = runBoundedShizukuIpc(1_400L) {
            val data = Parcel.obtain()
            val reply = Parcel.obtain()
            try {
                data.writeInterfaceToken(SHIZUKU_DESCRIPTOR)
                val ok = binder.transact(TRANSACTION_SHIZUKU_CHECK_SELF_PERMISSION, data, reply, 0)
                if (!ok) return@runBoundedShizukuIpc false
                reply.readException()
                reply.readInt() != 0
            } finally {
                data.recycle()
                reply.recycle()
            }
        }
        lastShizukuPermCheckMs = SystemClock.elapsedRealtime()
        return when (outcome) {
            is BoundedIpcOutcome.Value -> {
                cachedShizukuAuthorized = outcome.value
                if (!outcome.value) {
                    resetShizukuStaticPermissionCache()
                    cachedShizukuHealthy = false
                    cachedShizukuBinderHealthy = false
                    cachedShizukuShellHealthy = false
                }
                outcome.value
            }
            is BoundedIpcOutcome.TimedOut -> {
                // shizuku_server binder is frozen (e.g. OEM cgroup freezer); preserve static auth flag for UI diagnosis,
                // while immediately marking execution health false!
                cachedShizukuAuthorized = runCatching {
                    Shizuku.checkSelfPermission() == PackageManager.PERMISSION_GRANTED
                }.getOrDefault(cachedShizukuAuthorized)
                cachedShizukuBinderHealthy = false
                cachedShizukuShellHealthy = false
                cachedShizukuHealthy = false
                cachedShizukuHealthError =
                    "Shizuku 服务进程无响应（常见于 OriginOS / Android 17 后台冻结），请打开 Shizuku 重新启动服务，或改用「无线调试直接配对」"
                lastShizukuHealthProbeMs = SystemClock.elapsedRealtime()
                cachedShizukuAuthorized
            }
            is BoundedIpcOutcome.Failed -> {
                resetShizukuStaticPermissionCache()
                cachedShizukuBinderHealthy = false
                cachedShizukuShellHealthy = false
                cachedShizukuHealthy = false
                false
            }
        }
    }

    /**
     * Fast (~15ms when healthy, hard-capped at ~1.8s when frozen) live execution self-test verifying
     * both `ShizukuBinderWrapper` (`system_server` `SHELL_COMMAND_TRANSACTION`) and `RishService`
     * (`TRANSACTION_createHost = 30000`) actually respond.
     */
    fun probeShizukuHealthSync(force: Boolean = false): Boolean {
        if (!isShizukuAuthorized(forceLiveCheck = force)) {
            cachedShizukuBinderHealthy = false
            cachedShizukuShellHealthy = false
            cachedShizukuHealthy = false
            return false
        }
        val now = SystemClock.elapsedRealtime()
        val ttlMs = if (cachedShizukuHealthy) 15_000L else 3_500L
        if (!force && lastShizukuHealthProbeMs > 0L && now - lastShizukuHealthProbeMs < ttlMs) {
            return cachedShizukuHealthy
        }

        // 1. Test direct ShizukuBinderWrapper -> system_server ("package" cmd help / ping)
        val binderProbe = execSystemServiceShellCommandViaShizuku(
            serviceName = "package",
            args = arrayOf("help"),
            timeoutMs = 1_500L,
            skipAuthRecheck = true
        )
        val binderOk = binderProbe.ok || binderProbe.stdout.isNotBlank() ||
            (binderProbe.exitCode >= 0 && binderProbe.error?.contains("超时") != true &&
                binderProbe.error?.contains("无响应") != true)

        // 2. Test RishService native fork/exec ("echo gb_rish_ok") for general `adb shell` readiness
        val rishProbe = if (binderOk) {
            execViaShizukuRishSync(
                shellCmd = "echo gb_rish_ok",
                timeoutMs = 1_600L,
                skipAuthRecheck = true
            )
        } else {
            ShellExecResult(
                ok = false,
                exitCode = -1,
                stdout = "",
                stderr = "",
                channel = "shizuku",
                error = binderProbe.error
            )
        }
        val shellOk = rishProbe.ok && rishProbe.stdout.contains("gb_rish_ok")

        cachedShizukuBinderHealthy = binderOk
        cachedShizukuShellHealthy = shellOk
        cachedShizukuHealthy = binderOk || shellOk
        lastShizukuHealthProbeMs = SystemClock.elapsedRealtime()

        if (!cachedShizukuHealthy) {
            val diag = binderProbe.error ?: rishProbe.error
                ?: "Shizuku Binder 通道无响应，请打开 Shizuku 重新启动服务或改用无线调试直接配对"
            cachedShizukuHealthError = diag
            if (connectedAdbSerial.isBlank()) {
                lastErrorMessage = diag
            }
        } else {
            cachedShizukuHealthError = null
            if (lastErrorMessage?.contains("Shizuku") == true) {
                lastErrorMessage = null
            }
        }
        return cachedShizukuHealthy
    }

    fun isShizukuHealthy(forceProbe: Boolean = false): Boolean =
        probeShizukuHealthSync(force = forceProbe)

    fun getShizukuUid(): Int = if (isShizukuAuthorized() && cachedShizukuHealthy) {
        when (val res = runBoundedShizukuIpc(900L) { Shizuku.getUid() }) {
            is BoundedIpcOutcome.Value -> res.value
            else -> -1
        }
    } else if (cachedShizukuAuthorized) {
        when (val res = runBoundedShizukuIpc(500L) { Shizuku.getUid() }) {
            is BoundedIpcOutcome.Value -> res.value
            else -> -1
        }
    } else {
        -1
    }

    fun activePrivilegeChannel(): String = when {
        isShizukuAuthorized() && probeShizukuHealthSync(force = false) -> "shizuku"
        connectedAdbSerial.isNotBlank() -> "wireless_adb"
        else -> "none"
    }

    fun getStatusSync(
        forceProbeAdb: Boolean = false,
        forceProbeShizuku: Boolean = forceProbeAdb
    ): Map<String, Any?> {
        val rt = ensureRuntime()
        val containerExtracted = rt?.let {
            runCatching { it.getStatus()["containerExtracted"] == true }.getOrDefault(false)
        } ?: false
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
        val shizukuAuth = if (shizukuRun) isShizukuAuthorized(forceLiveCheck = forceProbeShizuku) else false
        val shizukuHealthy = if (shizukuAuth) probeShizukuHealthSync(force = forceProbeShizuku) else false
        val shizukuShellHealthy = shizukuAuth && cachedShizukuShellHealthy
        val shizukuUid = if (shizukuAuth) getShizukuUid() else -1
        val adbConn = connectedAdbSerial.isNotBlank()
        val writeSecureGranted = hasWriteSecureSettingsPermission()
        val sdk37AppListBug = Build.VERSION.SDK_INT >= 37 && shizukuInst

        val activeChannel = when {
            shizukuAuth && shizukuHealthy -> "shizuku"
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
        val effectiveError = lastErrorMessage ?: if (shizukuAuth && !shizukuHealthy && !adbConn) {
            cachedShizukuHealthError
        } else {
            null
        }
        return mapOf(
            "sdkInt" to Build.VERSION.SDK_INT,
            "wirelessPairingSupported" to (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R),
            "developerOptionsEnabled" to devOptionsEnabled,
            "containerExtracted" to containerExtracted,
            "containerAdbReady" to containerAdbReady,
            "hasSavedKeypair" to hasKeypair,
            "writeSecureSettingsGranted" to writeSecureGranted,
            "sdk37ShizukuAppListBug" to sdk37AppListBug,
            "shizukuInstalled" to shizukuInst,
            "shizukuRunning" to shizukuRun,
            "shizukuAuthorized" to shizukuAuth,
            "shizukuHealthy" to shizukuHealthy,
            "shizukuShellHealthy" to shizukuShellHealthy,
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
            "privilegeReady" to ((shizukuAuth && shizukuHealthy) || adbConn),
            "activeChannel" to activeChannel,
            "lastMessage" to lastStatusMessage,
            "lastError" to effectiveError
        )
    }

    private fun emitStateAsync(forceProbeAdb: Boolean = false, forceProbeShizuku: Boolean = false) {
        worker.execute {
            val snap = runCatching {
                getStatusSync(forceProbeAdb = forceProbeAdb, forceProbeShizuku = forceProbeShizuku)
            }.getOrNull() ?: return@execute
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
                        "error" to "未安装 Shizuku，可改用「无线调试配对」",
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
                        "error" to "Shizuku 未启动，请先启动服务或改用「无线调试配对」",
                        "status" to getStatusSync()
                    )
                )
                return@execute
            }
            if (isShizukuAuthorized(forceLiveCheck = true)) {
                val healthy = probeShizukuHealthSync(force = true)
                val snap = getStatusSync()
                for (l in listeners) runCatching { l(snap) }
                if (healthy) {
                    lastErrorMessage = null
                    lastStatusMessage = "Shizuku ADB 权限已授权且通道自检正常"
                    done(mapOf("ok" to true, "authorized" to true, "healthy" to true, "status" to getStatusSync()))
                } else {
                    val msg = cachedShizukuHealthError
                        ?: "Shizuku 无响应，请重启服务或改用「无线调试配对」"
                    lastErrorMessage = msg
                    done(
                        mapOf(
                            "ok" to false,
                            "authorized" to true,
                            "healthy" to false,
                            "code" to "shizuku_unhealthy",
                            "error" to msg,
                            "status" to getStatusSync()
                        )
                    )
                }
                return@execute
            }

            val rationaleBlocked = when (
                val r = runBoundedShizukuIpc(1_200L) { Shizuku.shouldShowRequestPermissionRationale() }
            ) {
                is BoundedIpcOutcome.Value -> r.value
                else -> false
            }
            if (rationaleBlocked) {
                val msg = if (Build.VERSION.SDK_INT >= 37) {
                    "此前已在 Shizuku 中拒绝授权，请重启 Shizuku 后重试或改用「无线调试配对」"
                } else {
                    "此前已在 Shizuku 中拒绝授权，请在 Shizuku「已授权应用」中开启 GrassBag"
                }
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
                        val healthy = if (granted) probeShizukuHealthSync(force = true) else false
                        val snap = getStatusSync()
                        if (granted && !healthy) {
                            done(
                                mapOf(
                                    "ok" to false,
                                    "authorized" to true,
                                    "healthy" to false,
                                    "code" to "shizuku_unhealthy",
                                    "error" to (cachedShizukuHealthError
                                        ?: "Shizuku 已授权但执行通道无响应，请重启 Shizuku 服务或改用无线调试直连"),
                                    "status" to snap
                                )
                            )
                        } else {
                            done(
                                mapOf(
                                    "ok" to granted,
                                    "authorized" to granted,
                                    "healthy" to healthy,
                                    if (!granted) "error" to "未授予 Shizuku 权限" else "channel" to "shizuku",
                                    "status" to snap
                                )
                            )
                        }
                    }
                }
            }
            mainHandler.postDelayed({
                if (pendingShizukuRequests.remove(code) != null && answered.compareAndSet(false, true)) {
                    worker.execute {
                        val grantedNow = isShizukuAuthorized(forceLiveCheck = true)
                        val healthyNow = if (grantedNow) probeShizukuHealthSync(force = true) else false
                        done(
                            mapOf(
                                "ok" to (grantedNow && healthyNow),
                                "authorized" to grantedNow,
                                "healthy" to healthyNow,
                                if (!grantedNow) {
                                    "error" to "等待 Shizuku 授权弹窗响应超时"
                                } else if (!healthyNow) {
                                    "error" to (cachedShizukuHealthError ?: "Shizuku 服务无响应")
                                } else {
                                    "channel" to "shizuku"
                                },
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

    // -------------------------------------------------------------------------
    // 3-Tier Direct Non-Blocking Shizuku Execution Engine
    // -------------------------------------------------------------------------

    private fun drainStreamBounded(stream: InputStream, out: ByteArrayOutputStream, maxBytes: Int = 262_144) {
        runCatching {
            stream.use { ins ->
                val buf = ByteArray(8192)
                while (true) {
                    val n = ins.read(buf)
                    if (n <= 0) break
                    if (out.size() < maxBytes) {
                        out.write(buf, 0, minOf(n, maxBytes - out.size()))
                    }
                }
            }
        }
    }

    /**
     * Tier 1: Direct `IBinder.SHELL_COMMAND_TRANSACTION` (`0x5f434d44`) routed through
     * `ShizukuBinderWrapper(SystemServiceHelper.getSystemService(serviceName))`.
     * Executes directly inside Android `system_server` with Shizuku's UID 2000 / UID 0 identity—
     * zero `fork()`, zero `/system/bin/sh`, zero `UNIXProcess` reaper hangs!
     */
    private fun execSystemServiceShellCommandViaShizuku(
        serviceName: String,
        args: Array<String>,
        timeoutMs: Long = 5_000L,
        skipAuthRecheck: Boolean = false,
        beforeDispatch: (() -> Boolean)? = null
    ): ShellExecResult {
        if (!skipAuthRecheck && !isShizukuAuthorized()) {
            return ShellExecResult(
                ok = false,
                exitCode = 126,
                stdout = "",
                stderr = "",
                channel = "none",
                error = "Shizuku 尚未运行或未授予 GrassBag 权限"
            )
        }
        val rawService = runCatching { SystemServiceHelper.getSystemService(serviceName) }.getOrNull()
            ?: return ShellExecResult(
                ok = false,
                exitCode = -1,
                stdout = "",
                stderr = "",
                channel = "shizuku",
                error = "未找到系统服务 $serviceName"
            )

        val devNull = runCatching {
            ParcelFileDescriptor.open(File("/dev/null"), ParcelFileDescriptor.MODE_READ_ONLY)
        }.getOrNull()
        val inPipe = if (devNull == null) runCatching { ParcelFileDescriptor.createPipe() }.getOrNull() else null
        val outPipe = runCatching { ParcelFileDescriptor.createPipe() }.getOrNull()
        val errPipe = runCatching { ParcelFileDescriptor.createPipe() }.getOrNull()
        if ((devNull == null && inPipe == null) || outPipe == null || errPipe == null) {
            runCatching { devNull?.close() }
            inPipe?.forEach { runCatching { it.close() } }
            outPipe?.forEach { runCatching { it.close() } }
            errPipe?.forEach { runCatching { it.close() } }
            return ShellExecResult(
                ok = false,
                exitCode = -1,
                stdout = "",
                stderr = "",
                channel = "shizuku",
                error = "创建 Binder 管道失败"
            )
        }
        // Immediately close write-end of fallback stdin pipe so service sees immediate EOF
        if (inPipe != null) {
            runCatching { inPipe[1].close() }
        }
        val inReadPfd = devNull ?: inPipe!![0]

        val outBuf = ByteArrayOutputStream()
        val errBuf = ByteArrayOutputStream()
        val tOut = Thread({
            drainStreamBounded(ParcelFileDescriptor.AutoCloseInputStream(outPipe[0]), outBuf)
        }, "gb-shizuku-cmd-out").apply { isDaemon = true; start() }
        val tErr = Thread({
            drainStreamBounded(ParcelFileDescriptor.AutoCloseInputStream(errPipe[0]), errBuf)
        }, "gb-shizuku-cmd-err").apply { isDaemon = true; start() }

        val resultLatch = CountDownLatch(1)
        val exitCodeRef = AtomicInteger(0)
        val receiver = object : ResultReceiver(null) {
            override fun onReceiveResult(resultCode: Int, resultData: Bundle?) {
                exitCodeRef.set(resultCode)
                resultLatch.countDown()
            }
        }

        val transactFds = OwnedCloseablesGuard(listOf(inReadPfd, outPipe[1], errPipe[1]))
        val startMs = SystemClock.elapsedRealtime()
        val transactOutcome = try {
            runBoundedShizukuIpc(timeoutMs) {
                if (!transactFds.claimForUse()) {
                    return@runBoundedShizukuIpc
                }
                val data = Parcel.obtain()
                val reply = Parcel.obtain()
                try {
                    data.writeFileDescriptor(inReadPfd.fileDescriptor)
                    data.writeFileDescriptor(outPipe[1].fileDescriptor)
                    data.writeFileDescriptor(errPipe[1].fileDescriptor)
                    data.writeStringArray(args)
                    // ShellCallback.writeToParcel(null, data) writes a null strong binder
                    data.writeStrongBinder(null)
                    receiver.writeToParcel(data, 0)
                    MainHudPauseGeneration.requireTransportAllowed(beforeDispatch)
                    ShizukuBinderWrapper(rawService).transact(BINDER_SHELL_COMMAND_TRANSACTION, data, reply, 0)
                    reply.readException()
                } finally {
                    data.recycle()
                    reply.recycle()
                    transactFds.closeAfterUse()
                }
            }
        } finally {
            transactFds.closeIfNeverStarted()
        }

        when (transactOutcome) {
            is BoundedIpcOutcome.TimedOut -> {
                runCatching { outPipe[0].close() }
                runCatching { errPipe[0].close() }
                runCatching { tOut.join(200) }
                runCatching { tErr.join(200) }
                cachedShizukuBinderHealthy = false
                cachedShizukuHealthy = false
                return ShellExecResult(
                    ok = false,
                    exitCode = -1,
                    stdout = outBuf.toString(Charsets.UTF_8.name()),
                    stderr = errBuf.toString(Charsets.UTF_8.name()),
                    channel = "shizuku",
                    error = "Shizuku Binder 调用系统服务 $serviceName 超时（Shizuku 服务可能已被系统后台冻结）"
                )
            }
            is BoundedIpcOutcome.Failed -> {
                runCatching { outPipe[0].close() }
                runCatching { errPipe[0].close() }
                runCatching { tOut.join(200) }
                runCatching { tErr.join(200) }
                val err = transactOutcome.error
                if (err is MainHudPauseGeneration.TransportRevoked) return rejectedMainDispatch("shizuku")
                if (err is SecurityException) {
                    resetShizukuStaticPermissionCache()
                }
                return ShellExecResult(
                    ok = false,
                    exitCode = -1,
                    stdout = outBuf.toString(Charsets.UTF_8.name()),
                    stderr = errBuf.toString(Charsets.UTF_8.name()),
                    channel = "shizuku",
                    error = "Shizuku 系统服务调用失败：${err.message ?: err.javaClass.simpleName}"
                )
            }
            is BoundedIpcOutcome.Value -> {
                val remMs = (timeoutMs - (SystemClock.elapsedRealtime() - startMs)).coerceAtLeast(250L)
                runCatching { resultLatch.await(minOf(remMs, 2_000L), TimeUnit.MILLISECONDS) }
                runCatching { tOut.join(minOf(remMs, 1_200L)) }
                runCatching { tErr.join(minOf(remMs, 1_200L)) }
                runCatching { outPipe[0].close() }
                runCatching { errPipe[0].close() }
                val code = exitCodeRef.get()
                val stdout = outBuf.toString(Charsets.UTF_8.name())
                val stderr = errBuf.toString(Charsets.UTF_8.name())
                return ShellExecResult(
                    ok = code == 0,
                    exitCode = code,
                    stdout = stdout,
                    stderr = stderr,
                    channel = "shizuku",
                    error = if (code == 0) null else "$stdout\n$stderr".trim().ifBlank { "cmd $serviceName exited with $code" }
                )
            }
        }
    }

    /**
     * Tier 2: Shizuku built-in `RishService` native C `fork()` / `execvpe()` / `waitpid()` engine
     * (`TRANSACTION_createHost = 30000`, `TRANSACTION_getExitCode = 30002`).
     * Note: `rikka_rish_RishHost.cpp` prepends `argv[0] = "/system/bin/sh"`, so `args` MUST be
     * `arrayOf("-c", shellCmd)`.
     */
    private fun execViaShizukuRishSync(
        shellCmd: String,
        timeoutMs: Long = 20_000L,
        skipAuthRecheck: Boolean = false,
        beforeDispatch: (() -> Boolean)? = null
    ): ShellExecResult {
        if (!skipAuthRecheck && !isShizukuAuthorized()) {
            return ShellExecResult(
                ok = false,
                exitCode = 126,
                stdout = "",
                stderr = "",
                channel = "none",
                error = "Shizuku 尚未运行或未授予 GrassBag 权限"
            )
        }
        val binder = runCatching { Shizuku.getBinder() }.getOrNull()
        if (binder == null || !runCatching { binder.pingBinder() }.getOrDefault(false)) {
            return ShellExecResult(
                ok = false,
                exitCode = 126,
                stdout = "",
                stderr = "",
                channel = "none",
                error = "Shizuku Binder 未连接"
            )
        }

        val lockWaitMs = minOf(timeoutMs, 8_000L).coerceAtLeast(400L)
        val locked = runCatching { rishExecLock.tryLock(lockWaitMs, TimeUnit.MILLISECONDS) }.getOrDefault(false)
        if (!locked) {
            return ShellExecResult(
                ok = false,
                exitCode = -1,
                stdout = "",
                stderr = "",
                channel = "shizuku",
                error = "上一条 Shizuku Shell 命令仍在执行中，请稍候重试"
            )
        }

        try {
            val stdinPipe = runCatching { ParcelFileDescriptor.createPipe() }.getOrNull()
            val stdoutPipe = runCatching { ParcelFileDescriptor.createPipe() }.getOrNull()
            val stderrPipe = runCatching { ParcelFileDescriptor.createPipe() }.getOrNull()
            if (stdinPipe == null || stdoutPipe == null || stderrPipe == null) {
                stdinPipe?.forEach { runCatching { it.close() } }
                stdoutPipe?.forEach { runCatching { it.close() } }
                stderrPipe?.forEach { runCatching { it.close() } }
                return ShellExecResult(
                    ok = false,
                    exitCode = -1,
                    stdout = "",
                    stderr = "",
                    channel = "shizuku",
                    error = "创建 Rish 管道失败"
                )
            }

            // Close stdin write-end immediately so child gets clean EOF if it reads from stdin
            runCatching { stdinPipe[1].close() }

            val createFds = OwnedCloseablesGuard(listOf(stdinPipe[0], stdoutPipe[1], stderrPipe[1]))
            val startMs = SystemClock.elapsedRealtime()
            val createOutcome = try {
                runBoundedShizukuIpc(minOf(timeoutMs, 3_500L)) {
                    if (!createFds.claimForUse()) {
                        return@runBoundedShizukuIpc
                    }
                    val data = Parcel.obtain()
                    val reply = Parcel.obtain()
                    try {
                        data.writeInterfaceToken(SHIZUKU_DESCRIPTOR)
                        data.writeByte(0) // tty = 0 (non-PTY pipes for clean stdout/stderr separation)
                        data.writeFileDescriptor(stdinPipe[0].fileDescriptor)
                        data.writeFileDescriptor(stdoutPipe[1].fileDescriptor)
                        data.writeFileDescriptor(stderrPipe[1].fileDescriptor)
                        data.writeStringArray(arrayOf("-c", shellCmd))
                        data.writeStringArray(DEFAULT_RISH_ENV)
                        data.writeString("/data/local/tmp")
                        MainHudPauseGeneration.requireTransportAllowed(beforeDispatch)
                        val accepted = binder.transact(TRANSACTION_RISH_CREATE_HOST, data, reply, 0)
                        if (!accepted) {
                            throw UnsupportedOperationException("rish_transaction_unsupported")
                        }
                        reply.readException()
                    } finally {
                        data.recycle()
                        reply.recycle()
                        createFds.closeAfterUse()
                    }
                }
            } finally {
                // Parent FDs were duplicated across Binder into shizuku_server; close local ends only
                // if the worker never started (otherwise the worker closes them in its finally block
                // after Binder.transact() returns so EOF propagates without a cross-thread close race).
                createFds.closeIfNeverStarted()
            }

            when (createOutcome) {
                is BoundedIpcOutcome.TimedOut -> {
                    runCatching { stdoutPipe[0].close() }
                    runCatching { stderrPipe[0].close() }
                    cachedShizukuShellHealthy = false
                    cachedShizukuHealthy = false
                    return ShellExecResult(
                        ok = false,
                        exitCode = -1,
                        stdout = "",
                        stderr = "",
                        channel = "shizuku",
                        error = "Shizuku 服务进程无响应（常见于 OriginOS / Android 17 后台冻结），请打开 Shizuku 重启服务或改用「无线调试直接配对」"
                    )
                }
                is BoundedIpcOutcome.Failed -> {
                    runCatching { stdoutPipe[0].close() }
                    runCatching { stderrPipe[0].close() }
                    val err = createOutcome.error
                    if (err is MainHudPauseGeneration.TransportRevoked) return rejectedMainDispatch("shizuku")
                    if (err is SecurityException) {
                        resetShizukuStaticPermissionCache()
                    }
                    return ShellExecResult(
                        ok = false,
                        exitCode = if (err is UnsupportedOperationException) -2 else -1,
                        stdout = "",
                        stderr = "",
                        channel = "shizuku",
                        error = err.message ?: err.javaClass.simpleName
                    )
                }
                is BoundedIpcOutcome.Value -> Unit
            }

            val outBuf = ByteArrayOutputStream()
            val errBuf = ByteArrayOutputStream()
            val ioLatch = CountDownLatch(2)
            val tOut = Thread({
                try {
                    drainStreamBounded(ParcelFileDescriptor.AutoCloseInputStream(stdoutPipe[0]), outBuf)
                } finally {
                    ioLatch.countDown()
                }
            }, "gb-rish-stdout").apply { isDaemon = true; start() }
            val tErr = Thread({
                try {
                    drainStreamBounded(ParcelFileDescriptor.AutoCloseInputStream(stderrPipe[0]), errBuf)
                } finally {
                    ioLatch.countDown()
                }
            }, "gb-rish-stderr").apply { isDaemon = true; start() }

            val remainingMs = (timeoutMs - (SystemClock.elapsedRealtime() - startMs)).coerceAtLeast(300L)
            val finishedIo = runCatching { ioLatch.await(remainingMs, TimeUnit.MILLISECONDS) }.getOrDefault(false)
            if (!finishedIo) {
                // Closing stdoutPipe[0] triggers EPIPE in librish's transfer thread, which automatically
                // sends SIGKILL to the forked remote child process!
                runCatching { stdoutPipe[0].close() }
                runCatching { stderrPipe[0].close() }
                runCatching { tOut.join(250) }
                runCatching { tErr.join(250) }
                return ShellExecResult(
                    ok = false,
                    exitCode = -1,
                    stdout = outBuf.toString(Charsets.UTF_8.name()),
                    stderr = errBuf.toString(Charsets.UTF_8.name()),
                    channel = "shizuku",
                    error = "Shizuku 命令执行超时（超过 ${maxOf(1L, timeoutMs / 1000)} 秒）"
                )
            }

            runCatching { stdoutPipe[0].close() }
            runCatching { stderrPipe[0].close() }

            // Poll TRANSACTION_RISH_GET_EXIT_CODE briefly while RishHost's native waitpid thread stores exitCode
            var exitCode = 0
            val exitPollDeadline = SystemClock.elapsedRealtime() + 360L
            while (true) {
                val codeOutcome = runBoundedShizukuIpc(700L) {
                    val data = Parcel.obtain()
                    val reply = Parcel.obtain()
                    try {
                        data.writeInterfaceToken(SHIZUKU_DESCRIPTOR)
                        // Pass non-null `reply` (fixing upstream RishTerminal's null reply bug!)
                        val ok = binder.transact(TRANSACTION_RISH_GET_EXIT_CODE, data, reply, 0)
                        if (!ok) return@runBoundedShizukuIpc 0
                        reply.readException()
                        reply.readInt()
                    } finally {
                        data.recycle()
                        reply.recycle()
                    }
                }
                val polled = (codeOutcome as? BoundedIpcOutcome.Value)?.value ?: 0
                if (polled != Int.MAX_VALUE) {
                    exitCode = if (polled < 0) 1 else polled
                    break
                }
                if (SystemClock.elapsedRealtime() >= exitPollDeadline) {
                    exitCode = 0
                    break
                }
                runCatching { Thread.sleep(15) }
            }

            cachedShizukuShellHealthy = true
            cachedShizukuHealthy = true
            lastShizukuHealthProbeMs = SystemClock.elapsedRealtime()

            val stdout = outBuf.toString(Charsets.UTF_8.name())
            val stderr = errBuf.toString(Charsets.UTF_8.name())
            return ShellExecResult(
                ok = exitCode == 0,
                exitCode = exitCode,
                stdout = stdout,
                stderr = stderr,
                channel = "shizuku",
                error = if (exitCode == 0) null else "$stdout\n$stderr".trim().ifBlank { "Shizuku rish exited with $exitCode" }
            )
        } finally {
            rishExecLock.unlock()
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

    /**
     * Tier 3 legacy fallback used ONLY if a non-standard Shizuku/Sui fork does not implement
     * `RishService` (`TRANSACTION_createHost = 30000`). Avoids touching `proc.outputStream`
     * (redirecting `</dev/null` in shell instead) and uses `ShizukuRemoteProcess.waitForTimeout`.
     */
    private fun execViaLegacyShizukuRemoteProcessSync(
        shellCmd: String,
        timeoutMs: Long,
        beforeDispatch: (() -> Boolean)? = null
    ): ShellExecResult {
        val createOutcome = runBoundedShizukuIpc(minOf(timeoutMs, 3_000L)) {
            val method = resolveShizukuNewProcessMethod()
            MainHudPauseGeneration.requireTransportAllowed(beforeDispatch)
            method.invoke(
                null,
                arrayOf("/system/bin/sh", "-c", "$shellCmd </dev/null"),
                DEFAULT_RISH_ENV,
                "/data/local/tmp"
            ) as Process
        }
        val proc = when (createOutcome) {
            is BoundedIpcOutcome.Value -> createOutcome.value
            is BoundedIpcOutcome.TimedOut -> {
                return ShellExecResult(
                    ok = false,
                    exitCode = -1,
                    stdout = "",
                    stderr = "",
                    channel = "shizuku",
                    error = "Shizuku 远程进程创建超时（服务无响应）"
                )
            }
            is BoundedIpcOutcome.Failed -> {
                val cause = createOutcome.error
                if (cause is MainHudPauseGeneration.TransportRevoked) return rejectedMainDispatch("shizuku")
                return ShellExecResult(
                    ok = false,
                    exitCode = -1,
                    stdout = "",
                    stderr = "",
                    channel = "shizuku",
                    error = "Shizuku 远程进程创建失败：${cause.message ?: cause.javaClass.simpleName}"
                )
            }
        }

        val outBuf = ByteArrayOutputStream()
        val errBuf = ByteArrayOutputStream()
        val tOut = Thread({
            runCatching { drainStreamBounded(proc.inputStream, outBuf) }
        }, "gb-shizuku-legacy-out").apply { isDaemon = true; start() }
        val tErr = Thread({
            runCatching { drainStreamBounded(proc.errorStream, errBuf) }
        }, "gb-shizuku-legacy-err").apply { isDaemon = true; start() }

        val exited = runCatching {
            if (proc is ShizukuRemoteProcess) {
                proc.waitForTimeout(timeoutMs, TimeUnit.MILLISECONDS)
            } else {
                proc.waitFor(timeoutMs, TimeUnit.MILLISECONDS)
            }
        }.getOrDefault(false)

        if (!exited) {
            runCatching { proc.destroy() }
            runCatching { proc.inputStream.close() }
            runCatching { proc.errorStream.close() }
            runCatching { tOut.join(250) }
            runCatching { tErr.join(250) }
            return ShellExecResult(
                ok = false,
                exitCode = -1,
                stdout = outBuf.toString(Charsets.UTF_8.name()),
                stderr = errBuf.toString(Charsets.UTF_8.name()),
                channel = "shizuku",
                error = "Shizuku 命令执行超时（超过 ${maxOf(1L, timeoutMs / 1000)} 秒）"
            )
        }
        runCatching { tOut.join(400) }
        runCatching { tErr.join(400) }
        val code = runCatching { proc.exitValue() }.getOrDefault(0)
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

    /**
     * Parses simple single-command Android system service invocations (`cmd <svc> ...`, `pm ...`,
     * `settings ...`, `appops ...`, `device_config ...`, `wm ...`, `dpm ...`) so they can run
     * directly over `ShizukuBinderWrapper` in ~5ms without spawning any shell subprocess!
     */
    private fun tryParseDirectSystemServiceCommand(rawCmd: String): Pair<String, Array<String>>? {
        val trimmed = rawCmd.trim()
        if (trimmed.isEmpty()) return null
        // Any compound shell syntax, pipes, redirects, variable expansions, or newlines must use Rish /bin/sh
        if (trimmed.any { it in ";|&><$`\\\n\r()*?[]{}!~" }) return null

        val tokens = ArrayList<String>()
        val cur = StringBuilder()
        var quote: Char = '\u0000'
        for (ch in trimmed) {
            when {
                quote != '\u0000' -> {
                    if (ch == quote) quote = '\u0000' else cur.append(ch)
                }
                ch == '\'' || ch == '"' -> quote = ch
                ch.isWhitespace() -> {
                    if (cur.isNotEmpty()) {
                        tokens.add(cur.toString())
                        cur.setLength(0)
                    }
                }
                else -> cur.append(ch)
            }
        }
        if (quote != '\u0000') return null
        if (cur.isNotEmpty()) tokens.add(cur.toString())
        if (tokens.isEmpty()) return null

        val head = tokens[0].substringAfterLast('/')
        return when (head) {
            "cmd" -> {
                if (tokens.size < 2) null
                else tokens[1] to tokens.subList(2, tokens.size).toTypedArray()
            }
            "pm" -> "package" to tokens.subList(1, tokens.size).toTypedArray()
            "settings" -> "settings" to tokens.subList(1, tokens.size).toTypedArray()
            "appops" -> "appops" to tokens.subList(1, tokens.size).toTypedArray()
            "device_config" -> "device_config" to tokens.subList(1, tokens.size).toTypedArray()
            "dpm" -> "device_policy" to tokens.subList(1, tokens.size).toTypedArray()
            "wm" -> "window" to tokens.subList(1, tokens.size).toTypedArray()
            "input" -> "input" to tokens.subList(1, tokens.size).toTypedArray()
            "am" -> "activity" to tokens.subList(1, tokens.size).toTypedArray()
            "ime" -> "ime" to tokens.subList(1, tokens.size).toTypedArray()
            "statusbar" -> "statusbar" to tokens.subList(1, tokens.size).toTypedArray()
            "media_session" -> "media_session" to tokens.subList(1, tokens.size).toTypedArray()
            "notification" -> "notification" to tokens.subList(1, tokens.size).toTypedArray()
            else -> null
        }
    }

    fun execViaShizukuSync(
        shellCmd: String,
        timeoutMs: Long = 20_000L,
        beforeDispatch: (() -> Boolean)? = null
    ): ShellExecResult {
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
        // Fast-path: direct system_server SHELL_COMMAND_TRANSACTION for single `pm`/`cmd`/`settings`/`appops` calls
        val directSvc = tryParseDirectSystemServiceCommand(shellCmd)
        if (directSvc != null) {
            val directRes = execSystemServiceShellCommandViaShizuku(
                serviceName = directSvc.first,
                args = directSvc.second,
                timeoutMs = minOf(timeoutMs, 10_000L),
                skipAuthRecheck = true,
                beforeDispatch = beforeDispatch
            )
            if (directRes.exitCode == MainHudPauseGeneration.FENCED_TRANSPORT_EXIT) return directRes
            if (directRes.ok || (directRes.exitCode > 0 && directRes.error?.contains("未找到系统服务") != true)) {
                return directRes
            }
        }

        // Primary general shell path: native RishService (`TRANSACTION_createHost = 30000`)
        val rishRes = execViaShizukuRishSync(shellCmd, timeoutMs = timeoutMs, skipAuthRecheck = true,
            beforeDispatch = beforeDispatch)
        if (rishRes.exitCode != -2 && rishRes.error != "rish_transaction_unsupported") {
            return rishRes
        }

        // Legacy fallback only for custom forks lacking RishService
        return execViaLegacyShizukuRemoteProcessSync(shellCmd, timeoutMs, beforeDispatch)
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
        if (!::appCtx.isInitialized) return
        val mgr = appCtx.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager ?: return
        if (mgr.getNotificationChannel(PAIRING_CHANNEL_ID) == null) {
            val ch = NotificationChannel(
                PAIRING_CHANNEL_ID,
                "无线调试 ADB 配对",
                NotificationManager.IMPORTANCE_HIGH
            ).apply {
                description = "用于在通知栏直接输入 6 位配对码完成本机 ADB 配对"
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
            .setOnlyAlertOnce(true)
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
                lastStatusMessage = "已发现配对端口 $port，请在通知栏输入 6 位配对码"
                lastErrorMessage = null
                postOrUpdatePairingNotification(
                    title = "已发现配对端口 $port",
                    text = "请保持配对码弹窗打开，直接在此通知输入 6 位配对码",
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
        val nsd = appCtx.getSystemService(Context.NSD_SERVICE) as? NsdManager
        if (nsd == null) {
            releaseMulticastLockIfIdle()
            return
        }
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
                    if (pairingModeActive && !pairingBusy) {
                        discoveredPairingPort = 0
                        discoveredPairingHost = ""
                        emitStateAsync()
                    }
                }
                override fun onDiscoveryStopped(serviceType: String) {}
                override fun onStartDiscoveryFailed(serviceType: String, errorCode: Int) {
                    synchronized(nsdLock) { pairingDiscoveryListener = null }
                    releaseMulticastLockIfIdle()
                }
                override fun onStopDiscoveryFailed(serviceType: String, errorCode: Int) {
                    synchronized(nsdLock) { pairingDiscoveryListener = null }
                    releaseMulticastLockIfIdle()
                }
            }
            pairingDiscoveryListener = listener
            runCatching {
                nsd.discoverServices(SERVICE_TYPE_PAIRING, NsdManager.PROTOCOL_DNS_SD, listener)
            }.onFailure {
                pairingDiscoveryListener = null
                releaseMulticastLockIfIdle()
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
            val msg = "无线调试配对需要 Android 11+，低版本请使用 Shizuku"
            lastErrorMessage = msg
            return mapOf("ok" to false, "error" to msg, "status" to getStatusSync())
        }
        val rt = ensureRuntime()
        if (rt == null || runCatching { rt.getStatus()["containerExtracted"] != true }.getOrDefault(true)) {
            val msg = "无线调试配对需先初始化本机容器，或改用 Shizuku"
            lastErrorMessage = msg
            return mapOf("ok" to false, "code" to "container_not_initialized", "error" to msg, "status" to getStatusSync())
        }
        if (!rt.ensureContainerAdbOverlaySync() || !rt.isContainerAdbReady()) {
            val msg = "容器内 ADB 组件同步失败，请检查存储空间后重试"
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
                title = "已发现配对端口 $discoveredPairingPort",
                text = "请在此通知点击「输入 6 位配对码」完成连接",
                includeRemoteInput = true,
                ongoing = true
            )
        } else {
            postOrUpdatePairingNotification(
                title = "正在等待无线调试配对…",
                text = "前往「开发者选项 → 无线调试 → 使用配对码配对设备」，出现弹窗后在此输入 6 位配对码",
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
        acquireMulticastLockIfNeeded()
        try {
            ensureConnectDiscoveryStarted()

            // If GrassBag already holds WRITE_SECURE_SETTINGS and no connect port is visible yet,
            // opportunistically ensure `adb_wifi_enabled = 1` when user explicitly asked to reconnect!
            if (!silent && explicitPort == null && discoveredConnectPort <= 0 && hasWriteSecureSettingsPermission()) {
                runCatching {
                    Settings.Global.putInt(appCtx.contentResolver, "adb_wifi_enabled", 1)
                }
                val waitDeadline = SystemClock.elapsedRealtime() + 2_200L
                while (discoveredConnectPort <= 0 && SystemClock.elapsedRealtime() < waitDeadline) {
                    runCatching { Thread.sleep(160) }
                }
            }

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
        } finally {
            releaseMulticastLockIfIdle()
        }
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

    private fun execViaWirelessAdbIfConnectedSync(
        shellCmd: String,
        timeoutMs: Long,
        beforeDispatch: (() -> Boolean)? = null
    ): ShellExecResult? {
        val rt = ensureRuntime() ?: return null
        if (!rt.isContainerAdbReady()) return null
        var serial = refreshConnectedAdbDevicesSync(rt, force = false)
        if (serial.isBlank() && discoveredConnectPort > 0 && hasSavedAdbKeypair(rt)) {
            connectWirelessAdbSync(discoveredConnectHost, discoveredConnectPort, silent = true)
            serial = connectedAdbSerial
        }
        if (serial.isBlank()) return null
        val res = rt.execContainerAdbCommandSync(
            adbArgs = listOf("-s", serial, "shell", shellCmd),
            timeoutMs = timeoutMs,
            beforeDispatch = beforeDispatch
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

    internal sealed interface VirtualLaunchChannel {
        val label: String
        data object ShizukuBinder : VirtualLaunchChannel { override val label = "shizuku" }
        data object ShizukuRish : VirtualLaunchChannel { override val label = "shizuku" }
        data class Wireless(val serial: String) : VirtualLaunchChannel { override val label = "wireless_adb" }
    }

    internal fun selectedVirtualLaunchChannel(): VirtualLaunchChannel? {
        // Only the already-enabled virtual mode can use already-authorized local debugging.
        if (!SafetyGate.isVirtualDisplayEnabled()) return null
        return when (activePrivilegeChannel()) {
            "shizuku" -> when {
                cachedShizukuBinderHealthy -> VirtualLaunchChannel.ShizukuBinder
                cachedShizukuShellHealthy -> VirtualLaunchChannel.ShizukuRish
                else -> null
            }
            "wireless_adb" -> connectedAdbSerial.takeIf { it.isNotBlank() }?.let { VirtualLaunchChannel.Wireless(it) }
            else -> null
        }
    }

    internal fun startOnAuthorizedVirtualDisplay(
        channel: VirtualLaunchChannel,
        displayId: Int,
        component: android.content.ComponentName,
        link: android.net.Uri?,
        beforeDispatch: () -> Boolean
    ): ShellExecResult? {
        if (!SafetyGate.isVirtualDisplayEnabled() || displayId <= android.view.Display.DEFAULT_DISPLAY ||
            VirtualDisplayController.activeDisplayId() != displayId ||
            (link != null && link.scheme?.lowercase() !in setOf("http", "https"))
        ) return null

        // The component comes from PackageManager, not the tool's text. Shizuku receives argv.
        val args = buildList {
            addAll(listOf("start", "--display", displayId.toString(), "-f", "0x10000000"))
            if (link == null) {
                addAll(listOf("-a", Intent.ACTION_MAIN, "-c", Intent.CATEGORY_LAUNCHER))
            } else {
                addAll(listOf("-a", Intent.ACTION_VIEW, "-d", link.toString()))
            }
            addAll(listOf("-n", component.flattenToShortString()))
        }
        fun shellCommand() = (listOf("am") + args).joinToString(" ") { "'" + it.replace("'", "'\\''") + "'" }
        return when (channel) {
            VirtualLaunchChannel.ShizukuBinder -> {
                if (!isShizukuAuthorized(forceLiveCheck = true)) return null
                // One system-service request, not the generic shell helper's transport retry ladder.
                execSystemServiceShellCommandViaShizuku(
                    "activity", args.toTypedArray(), timeoutMs = 5_000L, beforeDispatch = beforeDispatch
                )
            }
            VirtualLaunchChannel.ShizukuRish -> {
                if (!isShizukuAuthorized(forceLiveCheck = true)) return null
                execViaShizukuRishSync(
                    shellCommand(), timeoutMs = 5_000L, skipAuthRecheck = true, beforeDispatch = beforeDispatch
                )
            }
            is VirtualLaunchChannel.Wireless -> {
                if (connectedAdbSerial != channel.serial) return null
                val rt = ensureRuntime() ?: return null
                if (!rt.isContainerAdbReady() || connectedAdbSerial != channel.serial) return null
                // ADB shell takes one command string; preserve each already typed argument as a literal.
                val result = rt.execContainerAdbCommandSync(
                    adbArgs = listOf("-s", channel.serial, "shell", shellCommand()),
                    timeoutMs = 5_000L, beforeDispatch = {
                        connectedAdbSerial == channel.serial && beforeDispatch()
                    }
                )
                ShellExecResult(result.ok, result.exitCode, result.stdout, result.stderr, channel.label, result.error)
            }
        }
    }

    private fun rejectedMainDispatch(channel: String = "none") = ShellExecResult(
        ok = false, exitCode = MainHudPauseGeneration.FENCED_TRANSPORT_EXIT,
        stdout = "", stderr = "", channel = channel, error = MainHudPauseGeneration.FENCED_TRANSPORT_ERROR
    )

    fun execPrivilegedShellSync(
        shellCmd: String,
        timeoutMs: Long = 22_000L,
        beforeDispatch: (() -> Boolean)? = null
    ): ShellExecResult {
        if (beforeDispatch?.invoke() == false) return rejectedMainDispatch()
        var shizukuFailErr: String? = null
        // 1. Prefer direct Shizuku execution when authorized & healthy; automatically fall through
        //    to Wireless ADB if Shizuku is frozen/unhealthy!
        if (isShizukuAuthorized()) {
            if (probeShizukuHealthSync(force = false)) {
                val shizukuRes = execViaShizukuSync(shellCmd, timeoutMs, beforeDispatch)
                if (shizukuRes.exitCode == MainHudPauseGeneration.FENCED_TRANSPORT_EXIT) return shizukuRes
                if (shizukuRes.ok || shizukuRes.exitCode > 0) {
                    return shizukuRes
                }
                shizukuFailErr = shizukuRes.error
            } else {
                shizukuFailErr = cachedShizukuHealthError
            }
        }

        // 2. Fall back to connected local Wireless ADB inside the Ubuntu container
        if (beforeDispatch?.invoke() == false) return rejectedMainDispatch()
        execViaWirelessAdbIfConnectedSync(shellCmd, timeoutMs, beforeDispatch)?.let { return it }

        return ShellExecResult(
            ok = false,
            exitCode = 126,
            stdout = "",
            stderr = "",
            channel = if (shizukuFailErr != null) "shizuku" else "none",
            error = shizukuFailErr ?: "尚未授权 Shizuku 或连接无线调试 ADB，请先完成其中任意一种授权"
        )
    }

    private fun computeNextAccessibilityList(
        currentRaw: String?,
        a11yFull: String,
        a11yShort: String
    ): Pair<String, String> {
        val cleanItems = currentRaw
            .orEmpty()
            .trim()
            .takeIf { it.isNotEmpty() && !it.equals("null", ignoreCase = true) }
            ?.split(':')
            ?.map { it.trim() }
            ?.filter { it.isNotEmpty() && it != a11yFull && it != a11yShort }
            .orEmpty()
        val cleanList = cleanItems.joinToString(":")
        val nextList = if (cleanList.isEmpty()) a11yFull else "$cleanList:$a11yFull"
        return cleanList to nextList
    }

    /**
     * Enables (or cleanly re-binds if stuck) `GrassBagAccessibilityService` directly in-process
     * via `ContentResolver` whenever GrassBag holds `WRITE_SECURE_SETTINGS`.
     */
    private fun enableAccessibilityInProcessViaSecureSettings(forceRebind: Boolean): Boolean {
        if (!::appCtx.isInitialized || !hasWriteSecureSettingsPermission()) return false
        return runCatching {
            val pkg = appCtx.packageName
            val a11yFull = "$pkg/${GrassBagAccessibilityService::class.java.name}"
            val a11yShort = "$pkg/.GrassBagAccessibilityService"
            val cr = appCtx.contentResolver
            val cur = Settings.Secure.getString(cr, Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES)
            val (cleanList, nextList) = computeNextAccessibilityList(cur, a11yFull, a11yShort)
            if (forceRebind) {
                Settings.Secure.putString(cr, Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES, cleanList)
                runCatching { Thread.sleep(240) }
            }
            val ok1 = Settings.Secure.putString(cr, Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES, nextList)
            val ok2 = Settings.Secure.putInt(cr, Settings.Secure.ACCESSIBILITY_ENABLED, 1)
            ok1 && ok2
        }.getOrDefault(false)
    }

    /**
     * Automatically re-enables and waits for `GrassBagAccessibilityService` to bind whenever
     * Accessibility was auto-closed/unbound by the OS/OEM and ANY authorized channel exists:
     *  1) Permanent in-process `WRITE_SECURE_SETTINGS` (~5ms, works offline without Shizuku/Wi-Fi!)
     *  2) Authorized Shizuku direct `ShizukuBinderWrapper` (`appops` + `package grant WRITE_SECURE_SETTINGS` + `settings`)
     *  3) Connected / saved-keypair local Wireless ADB
     */
    fun ensureAccessibilityEnabledAndBoundSync(
        timeoutMs: Long = 2_800L,
        trigger: String = "demand"
    ): Boolean {
        if (!::appCtx.isInitialized) return false
        if (GrassBagAccessibilityService.isRunning()) {
            setAccessibilityAutoHealArmed(true)
            return true
        }
        if (!autoHealInFlight.compareAndSet(false, true)) {
            val waitDeadline = SystemClock.elapsedRealtime() + timeoutMs
            while (!GrassBagAccessibilityService.isRunning() && SystemClock.elapsedRealtime() < waitDeadline) {
                runCatching { Thread.sleep(80) }
            }
            return GrassBagAccessibilityService.isRunning()
        }
        lastAutoHealAttemptMs = SystemClock.elapsedRealtime()
        try {
            val pkg = appCtx.packageName
            val a11yFull = "$pkg/${GrassBagAccessibilityService::class.java.name}"
            val a11yShort = "$pkg/.GrassBagAccessibilityService"
            val sdk = Build.VERSION.SDK_INT
            val wasSettingOn = GrassBagAccessibilityService.isSettingEnabled(appCtx)
            val forceRebind = wasSettingOn && !GrassBagAccessibilityService.isRunning()
            var wrote = false

            // Tier 1: Direct in-process ContentResolver via permanently granted WRITE_SECURE_SETTINGS
            if (hasWriteSecureSettingsPermission()) {
                wrote = enableAccessibilityInProcessViaSecureSettings(forceRebind)
            }

            // Tier 2: Shizuku direct Binder (also permanently grants WRITE_SECURE_SETTINGS for future offline heals!)
            if (!wrote && isShizukuAuthorized()) {
                val userId = AndroidProcess.myUid() / 100_000
                if (sdk >= 33) {
                    val opArgs = if (userId != 0) arrayOf("set", "--user", userId.toString(), pkg, "ACCESS_RESTRICTED_SETTINGS", "allow")
                    else arrayOf("set", pkg, "ACCESS_RESTRICTED_SETTINGS", "allow")
                    execSystemServiceShellCommandViaShizuku("appops", opArgs, timeoutMs = 2_500L, skipAuthRecheck = true)
                }
                val grantArgs = if (userId != 0) arrayOf("grant", "--user", userId.toString(), pkg, Manifest.permission.WRITE_SECURE_SETTINGS)
                else arrayOf("grant", pkg, Manifest.permission.WRITE_SECURE_SETTINGS)
                execSystemServiceShellCommandViaShizuku("package", grantArgs, timeoutMs = 2_500L, skipAuthRecheck = true)

                wrote = enableAccessibilityInProcessViaSecureSettings(forceRebind)
                if (!wrote) {
                    val curRes = execSystemServiceShellCommandViaShizuku(
                        "settings",
                        arrayOf("get", "secure", "enabled_accessibility_services"),
                        timeoutMs = 2_500L,
                        skipAuthRecheck = true
                    )
                    val (cleanList, nextList) = computeNextAccessibilityList(curRes.stdout, a11yFull, a11yShort)
                    if (forceRebind) {
                        execSystemServiceShellCommandViaShizuku(
                            "settings",
                            arrayOf("put", "secure", "enabled_accessibility_services", cleanList),
                            timeoutMs = 2_500L,
                            skipAuthRecheck = true
                        )
                        runCatching { Thread.sleep(220) }
                    }
                    val p1 = execSystemServiceShellCommandViaShizuku(
                        "settings",
                        arrayOf("put", "secure", "enabled_accessibility_services", nextList),
                        timeoutMs = 2_500L,
                        skipAuthRecheck = true
                    )
                    val p2 = execSystemServiceShellCommandViaShizuku(
                        "settings",
                        arrayOf("put", "secure", "accessibility_enabled", "1"),
                        timeoutMs = 2_500L,
                        skipAuthRecheck = true
                    )
                    wrote = p1.ok && p2.ok
                }
            }

            // Tier 3: Local Wireless ADB
            if (!wrote) {
                val cmd = buildString {
                    if (sdk >= 33) append("cmd appops set '$pkg' ACCESS_RESTRICTED_SETTINGS allow >/dev/null 2>&1 || true; ")
                    append("pm grant '$pkg' android.permission.WRITE_SECURE_SETTINGS >/dev/null 2>&1 || true; ")
                    append("CUR=\$(settings get secure enabled_accessibility_services 2>/dev/null || echo ''); ")
                    append("if [ \"\$CUR\" = 'null' ]; then CUR=''; fi; ")
                    append("CLEAN=''; OLD_IFS=\"\$IFS\"; IFS=':'; ")
                    append("for it in \$CUR; do if [ -n \"\$it\" ] && [ \"\$it\" != '$a11yFull' ] && [ \"\$it\" != '$a11yShort' ]; then ")
                    append("if [ -z \"\$CLEAN\" ]; then CLEAN=\"\$it\"; else CLEAN=\"\${CLEAN}:\${it}\"; fi; fi; done; IFS=\"\$OLD_IFS\"; ")
                    if (forceRebind) append("settings put secure enabled_accessibility_services \"\$CLEAN\" >/dev/null 2>&1 || true; sleep 0.22; ")
                    append("if [ -z \"\$CLEAN\" ]; then NEXT='$a11yFull'; else NEXT=\"\${CLEAN}:$a11yFull\"; fi; ")
                    append("settings put secure enabled_accessibility_services \"\$NEXT\" && settings put secure accessibility_enabled 1")
                }
                val adbRes = execViaWirelessAdbIfConnectedSync(cmd, timeoutMs = 8_000L)
                wrote = adbRes?.ok == true || enableAccessibilityInProcessViaSecureSettings(false)
            }

            if (!wrote) return false

            setAccessibilityAutoHealArmed(true)
            val deadline = SystemClock.elapsedRealtime() + timeoutMs.coerceIn(400L, 5_000L)
            while (!GrassBagAccessibilityService.isRunning() && SystemClock.elapsedRealtime() < deadline) {
                runCatching { Thread.sleep(85) }
            }
            val bound = GrassBagAccessibilityService.isRunning()
            if (bound) {
                Log.i(TAG, "Auto-healed GrassBagAccessibilityService (trigger=$trigger)")
                lastStatusMessage = "已自动恢复无障碍服务连接"
                emitStateAsync()
            }
            return bound
        } finally {
            autoHealInFlight.set(false)
        }
    }
    private fun grantAllPermissionsViaShizukuBinderSync(
        pkg: String,
        a11yFull: String,
        a11yShort: String,
        sdk: Int,
        forceRebind: Boolean
    ): Pair<Boolean, LinkedHashMap<String, String>> {
        val grantedItems = LinkedHashMap<String, String>()
        val userId = AndroidProcess.myUid() / 100_000

        fun pmGrant(perm: String): ShellExecResult {
            val args = if (userId != 0) {
                arrayOf("grant", "--user", userId.toString(), pkg, perm)
            } else {
                arrayOf("grant", pkg, perm)
            }
            return execSystemServiceShellCommandViaShizuku("package", args, timeoutMs = 4_000L, skipAuthRecheck = true)
        }

        fun appOpsAllow(op: String): ShellExecResult {
            val args = if (userId != 0) {
                arrayOf("set", "--user", userId.toString(), pkg, op, "allow")
            } else {
                arrayOf("set", pkg, op, "allow")
            }
            return execSystemServiceShellCommandViaShizuku("appops", args, timeoutMs = 4_000L, skipAuthRecheck = true)
        }

        // 0. Android 13+ Restricted Settings unlock + permanent WRITE_SECURE_SETTINGS grant
        if (sdk >= 33) {
            appOpsAllow("ACCESS_RESTRICTED_SETTINGS")
        }
        pmGrant(Manifest.permission.WRITE_SECURE_SETTINGS)

        // 1. Accessibility Service (in-process Settings.Secure first, fallback to "settings" service Binder)
        var a11yOk = enableAccessibilityInProcessViaSecureSettings(forceRebind)
        if (!a11yOk) {
            val curRes = execSystemServiceShellCommandViaShizuku(
                "settings",
                arrayOf("get", "secure", "enabled_accessibility_services"),
                timeoutMs = 4_000L,
                skipAuthRecheck = true
            )
            if (curRes.error?.contains("超时") == true) {
                return false to grantedItems
            }
            val (cleanList, nextList) = computeNextAccessibilityList(curRes.stdout, a11yFull, a11yShort)
            if (forceRebind) {
                execSystemServiceShellCommandViaShizuku(
                    "settings",
                    arrayOf("put", "secure", "enabled_accessibility_services", cleanList),
                    timeoutMs = 4_000L,
                    skipAuthRecheck = true
                )
                runCatching { Thread.sleep(240) }
            }
            val putList = execSystemServiceShellCommandViaShizuku(
                "settings",
                arrayOf("put", "secure", "enabled_accessibility_services", nextList),
                timeoutMs = 4_000L,
                skipAuthRecheck = true
            )
            val putFlag = execSystemServiceShellCommandViaShizuku(
                "settings",
                arrayOf("put", "secure", "accessibility_enabled", "1"),
                timeoutMs = 4_000L,
                skipAuthRecheck = true
            )
            a11yOk = putList.ok && putFlag.ok
        }
        grantedItems["accessibility"] = if (a11yOk) "ok" else "warn"

        // 2. Overlay (SYSTEM_ALERT_WINDOW)
        val overlayRes = appOpsAllow("SYSTEM_ALERT_WINDOW")
        grantedItems["overlay"] = if (overlayRes.ok) "ok" else "warn"

        // 3. Battery optimization whitelist & unrestricted background execution
        execSystemServiceShellCommandViaShizuku(
            "deviceidle",
            arrayOf("whitelist", "+$pkg"),
            timeoutMs = 4_000L,
            skipAuthRecheck = true
        )
        appOpsAllow("RUN_IN_BACKGROUND")
        appOpsAllow("RUN_ANY_IN_BACKGROUND")
        appOpsAllow("WAKE_LOCK")
        execSystemServiceShellCommandViaShizuku(
            "activity",
            arrayOf("set-standby-bucket", pkg, "active"),
            timeoutMs = 4_000L,
            skipAuthRecheck = true
        )
        grantedItems["battery"] = "ok"

        // 4. All Files Access / External Storage
        if (sdk >= 30) {
            val storageRes = appOpsAllow("MANAGE_EXTERNAL_STORAGE")
            grantedItems["storage"] = if (storageRes.ok) "ok" else "warn"
        } else {
            pmGrant(Manifest.permission.READ_EXTERNAL_STORAGE)
            pmGrant(Manifest.permission.WRITE_EXTERNAL_STORAGE)
            grantedItems["storage"] = "ok"
        }

        // 5. Notifications (Android 13+ POST_NOTIFICATIONS + AppOps)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            pmGrant(Manifest.permission.POST_NOTIFICATIONS)
        }
        appOpsAllow("POST_NOTIFICATION")
        grantedItems["notifications"] = "ok"

        // 6. Microphone & Camera runtime permissions
        pmGrant(Manifest.permission.RECORD_AUDIO)
        appOpsAllow("RECORD_AUDIO")
        pmGrant(Manifest.permission.CAMERA)
        appOpsAllow("CAMERA")
        grantedItems["microphone"] = "ok"

        // 7. Best-effort Android 12+ Phantom Process Killer relaxation for container stability
        if (sdk >= 31) {
            if (hasWriteSecureSettingsPermission()) {
                runCatching {
                    Settings.Global.putString(
                        appCtx.contentResolver,
                        "settings_enable_monitor_phantom_procs",
                        "false"
                    )
                }
            }
            execSystemServiceShellCommandViaShizuku(
                "settings",
                arrayOf("put", "global", "settings_enable_monitor_phantom_procs", "false"),
                timeoutMs = 3_500L,
                skipAuthRecheck = true
            )
            execSystemServiceShellCommandViaShizuku(
                "device_config",
                arrayOf("set_sync_disabled_for_tests", "persistent"),
                timeoutMs = 3_500L,
                skipAuthRecheck = true
            )
            execSystemServiceShellCommandViaShizuku(
                "device_config",
                arrayOf("put", "activity_manager", "max_phantom_processes", "2147483647"),
                timeoutMs = 3_500L,
                skipAuthRecheck = true
            )
            grantedItems["phantom_procs"] = "ok"
        }

        val anySucceeded = a11yOk || overlayRes.ok || hasWriteSecureSettingsPermission()
        return anySucceeded to grantedItems
    }

    /**
     * Grants all GrassBag Android permissions in a single atomic operation:
     *  - Tier 1: Pure `ShizukuBinderWrapper` direct `system_server` calls (~80ms, zero `sh` process)
     *  - Tier 2: Connected local Wireless ADB (`/usr/bin/adb -s <serial> shell ...`)
     *  - Tier 3: Offline in-process Accessibility self-heal via permanently granted `WRITE_SECURE_SETTINGS`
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

            var usedChannel = "none"
            var channelLabel = "ADB"
            val grantedItems = LinkedHashMap<String, String>()
            var shizukuAttemptError: String? = null

            // Path 1: Direct Shizuku Binder execution (no shell / no newProcess!)
            if (isShizukuAuthorized(forceLiveCheck = true)) {
                val (okBinder, items) = grantAllPermissionsViaShizukuBinderSync(
                    pkg = pkg,
                    a11yFull = a11yFull,
                    a11yShort = a11yShort,
                    sdk = sdk,
                    forceRebind = forceRebind
                )
                if (okBinder) {
                    usedChannel = "shizuku"
                    channelLabel = "Shizuku"
                    grantedItems.putAll(items)
                } else {
                    shizukuAttemptError = cachedShizukuHealthError
                        ?: "Shizuku 服务进程无响应（可能被系统后台冻结），请打开 Shizuku 重启服务或改用无线调试直接配对"
                }
            }

            // Path 2: Local Wireless ADB inside Ubuntu container
            if (usedChannel == "none") {
                val script = buildString {
                    append("PKG='$pkg'; ")
                    append("A11Y_FULL='$a11yFull'; ")
                    append("A11Y_SHORT='$a11yShort'; ")
                    append("run_op() { \"\$@\" >/dev/null 2>&1 || true; }; ")

                    if (sdk >= 33) {
                        append("run_op cmd appops set \"\$PKG\" ACCESS_RESTRICTED_SETTINGS allow; ")
                        append("run_op appops set \"\$PKG\" ACCESS_RESTRICTED_SETTINGS allow; ")
                    }
                    // Persist WRITE_SECURE_SETTINGS so GrassBag can self-heal Accessibility offline forever!
                    append("run_op pm grant \"\$PKG\" android.permission.WRITE_SECURE_SETTINGS; ")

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

                    append("if cmd appops set \"\$PKG\" SYSTEM_ALERT_WINDOW allow >/dev/null 2>&1 || appops set \"\$PKG\" SYSTEM_ALERT_WINDOW allow >/dev/null 2>&1; then ")
                    append("  echo 'GB_GRANT:overlay:ok'; else echo 'GB_GRANT:overlay:warn'; fi; ")

                    append("run_op dumpsys deviceidle whitelist +\"\$PKG\"; ")
                    append("run_op cmd deviceidle whitelist +\"\$PKG\"; ")
                    append("run_op cmd appops set \"\$PKG\" RUN_IN_BACKGROUND allow; ")
                    append("run_op cmd appops set \"\$PKG\" RUN_ANY_IN_BACKGROUND allow; ")
                    append("run_op cmd appops set \"\$PKG\" WAKE_LOCK allow; ")
                    append("run_op am set-standby-bucket \"\$PKG\" active; ")
                    append("echo 'GB_GRANT:battery:ok'; ")

                    if (sdk >= 30) {
                        append("if cmd appops set \"\$PKG\" MANAGE_EXTERNAL_STORAGE allow >/dev/null 2>&1 || appops set \"\$PKG\" MANAGE_EXTERNAL_STORAGE allow >/dev/null 2>&1; then ")
                        append("  echo 'GB_GRANT:storage:ok'; else echo 'GB_GRANT:storage:warn'; fi; ")
                    } else {
                        append("run_op pm grant \"\$PKG\" android.permission.READ_EXTERNAL_STORAGE; ")
                        append("run_op pm grant \"\$PKG\" android.permission.WRITE_EXTERNAL_STORAGE; ")
                        append("echo 'GB_GRANT:storage:ok'; ")
                    }

                    if (sdk >= 33) {
                        append("run_op pm grant \"\$PKG\" android.permission.POST_NOTIFICATIONS; ")
                    }
                    append("run_op cmd appops set \"\$PKG\" POST_NOTIFICATION allow; ")
                    append("echo 'GB_GRANT:notifications:ok'; ")

                    append("run_op pm grant \"\$PKG\" android.permission.RECORD_AUDIO; ")
                    append("run_op cmd appops set \"\$PKG\" RECORD_AUDIO allow; ")
                    append("run_op pm grant \"\$PKG\" android.permission.CAMERA; ")
                    append("run_op cmd appops set \"\$PKG\" CAMERA allow; ")
                    append("echo 'GB_GRANT:microphone:ok'; ")

                    if (sdk >= 31) {
                        append("run_op settings put global settings_enable_monitor_phantom_procs false; ")
                        append("run_op device_config set_sync_disabled_for_tests persistent; ")
                        append("run_op device_config put activity_manager max_phantom_processes 2147483647; ")
                        append("echo 'GB_GRANT:phantom_procs:ok'; ")
                    }
                }

                val wirelessRes = execViaWirelessAdbIfConnectedSync(script, timeoutMs = 25_000L)
                if (wirelessRes != null) {
                    for (line in wirelessRes.stdout.lines()) {
                        val trimmed = line.trim()
                        if (trimmed.startsWith("GB_GRANT:")) {
                            val parts = trimmed.split(':')
                            if (parts.size >= 3) {
                                grantedItems[parts[1]] = parts[2]
                            }
                        }
                    }
                    if (wirelessRes.ok || grantedItems.isNotEmpty()) {
                        usedChannel = "wireless_adb"
                        channelLabel = "本机无线 ADB"
                    } else {
                        val err = "通过本机无线 ADB 授权权限失败：${wirelessRes.error ?: "命令执行异常"}"
                        lastErrorMessage = err
                        return mapOf("ok" to false, "channel" to "wireless_adb", "error" to err, "status" to getStatusSync())
                    }
                }
            }

            // Path 3: Offline Self-Heal when GrassBag already holds permanent WRITE_SECURE_SETTINGS!
            if (usedChannel == "none" && hasWriteSecureSettingsPermission()) {
                val repaired = enableAccessibilityInProcessViaSecureSettings(forceRebind)
                if (sdk >= 31) {
                    runCatching {
                        Settings.Global.putString(
                            appCtx.contentResolver,
                            "settings_enable_monitor_phantom_procs",
                            "false"
                        )
                    }
                }
                if (repaired) {
                    usedChannel = "secure_settings"
                    channelLabel = "本机持久化安全设置权限"
                    grantedItems["accessibility"] = "ok"
                }
            }

            if (usedChannel == "none") {
                val err = shizukuAttemptError ?: "尚未完成 Shizuku 或无线 ADB 授权"
                lastErrorMessage = err
                return mapOf(
                    "ok" to false,
                    "error" to err,
                    "status" to getStatusSync()
                )
            }

            // Wait up to ~1050ms for AccessibilityManagerService to bind `GrassBagAccessibilityService`
            val bindDeadline = SystemClock.elapsedRealtime() + 1_050L
            while (!GrassBagAccessibilityService.isRunning() && SystemClock.elapsedRealtime() < bindDeadline) {
                runCatching { Thread.sleep(95) }
            }

            lastErrorMessage = null
            lastStatusMessage = "已通过 $channelLabel 一键开放系统权限"
            val snap = getStatusSync()
            for (l in listeners) runCatching { l(snap) }
            return mapOf(
                "ok" to true,
                "channel" to usedChannel,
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
