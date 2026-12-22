package dev.grassbag.grassbag

import android.app.ActivityManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.provider.Settings
import android.system.Os
import android.system.OsConstants
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.content.edit
import java.io.File
import java.nio.file.Files
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

class GrassBagEngineService : Service() {
    private var lock: PowerManager.WakeLock? = null
    private var wifiLock: WifiManager.WifiLock? = null
    private val mainHandler = Handler(Looper.getMainLooper())
    private var lastHeading: String? = null
    private var lastDetail: String? = null
    private var lastNotifPostElapsedMs: Long = 0L
    private var pendingBannerHeading: String? = null
    private var pendingBannerDetail: String? = null
    private val deferredBannerFlushRunnable = Runnable { flushDeferredBannerOnMain() }
    private val wifiReleaseRunnable = Runnable {
        if (SystemClock.elapsedRealtime() >= wakeLockUntilMs && !hasNativeActiveWork()) {
            releaseLocks()
        } else if (hasNativeActiveWork()) {
            // Native DSH turns or phone control are still active: keep CPU/Wi-Fi locks renewed
            // autonomously even if the Flutter Dart isolate is throttled in background!
            renewLocksForNativeWork()
        }
    }
    private val nativeRenewRunnable = object : Runnable {
        override fun run() {
            if (!serviceActive.get()) return
            if (hasNativeActiveWork()) {
                val now = SystemClock.elapsedRealtime()
                // Guard against an orphaned counter if DSH crashed without sending turn/end:
                // renew autonomously up to 45 minutes past the latest native heartbeat.
                if (now - lastNativeWorkHeartbeatMs <= NATIVE_HEARTBEAT_MAX_STALE_MS) {
                    applyLockState(holdWakeLockMs = 10 * 60 * 1000L, holdWifiLock = true, releaseWakeLock = false)
                    mainHandler.postDelayed(this, NATIVE_RENEW_INTERVAL_MS)
                    return
                } else {
                    nativeActiveTurns.set(0)
                    nativeActiveJobs.set(0)
                }
            }
            if (SystemClock.elapsedRealtime() >= wakeLockUntilMs) {
                releaseLocks()
            }
        }
    }

    override fun onCreate() {
        super.onCreate()
        activeInstance = this
        registerChannels(this)
        val power = getSystemService(Context.POWER_SERVICE) as PowerManager
        lock = power.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "grassbag:keepalive").apply {
            setReferenceCounted(false)
        }
        val wifi = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
        if (wifi != null) {
            val mode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                WifiManager.WIFI_MODE_FULL_LOW_LATENCY
            } else {
                @Suppress("DEPRECATION")
                WifiManager.WIFI_MODE_FULL_HIGH_PERF
            }
            wifiLock = runCatching {
                wifi.createWifiLock(mode, "grassbag:wifi_keepalive").apply {
                    setReferenceCounted(false)
                }
            }.getOrNull()
        }
    }

    private fun buildNotification(heading: String, detail: String): Notification {
        val openApp = PendingIntent.getActivity(
            this,
            10,
            Intent(this, MainActivity::class.java).apply {
                addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP)
            },
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        var startedAt = serviceStartedWallMs
        if (startedAt <= 0L) {
            startedAt = System.currentTimeMillis()
            serviceStartedWallMs = startedAt
        }
        return NotificationCompat.Builder(this, ENGINE_CH)
            .setSmallIcon(R.drawable.ic_stat_grassbag)
            .setContentTitle(heading)
            .setContentText(detail)
            .setWhen(startedAt)
            .setShowWhen(false)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setSilent(true)
            .setCategory(NotificationCompat.CATEGORY_SERVICE)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_DEFAULT)
            .setContentIntent(openApp)
            .build()
    }

    private fun flushDeferredBannerOnMain() {
        if (!serviceActive.get() || activeInstance !== this || pendingStop.get()) {
            pendingBannerHeading = null
            pendingBannerDetail = null
            return
        }
        val h = pendingBannerHeading
        val d = pendingBannerDetail
        pendingBannerHeading = null
        pendingBannerDetail = null
        if (h != null && d != null && (h != lastHeading || d != lastDetail)) {
            lastHeading = h
            lastDetail = d
            lastNotifPostElapsedMs = SystemClock.elapsedRealtime()
            val mgr = getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
            runCatching { mgr?.notify(FG_NOTIF_ID, buildNotification(h, d)) }
        }
    }

    private fun releaseLocks() {
        mainHandler.removeCallbacks(wifiReleaseRunnable)
        mainHandler.removeCallbacks(nativeRenewRunnable)
        wakeLockUntilMs = 0L
        nativeGraceUntilMs = 0L
        runCatching { if (lock?.isHeld == true) lock?.release() }
        runCatching { if (wifiLock?.isHeld == true) wifiLock?.release() }
    }

    private fun renewLocksForNativeWork() {
        val now = SystemClock.elapsedRealtime()
        if (now - lastNativeWorkHeartbeatMs <= NATIVE_HEARTBEAT_MAX_STALE_MS) {
            applyLockState(holdWakeLockMs = 10 * 60 * 1000L, holdWifiLock = true, releaseWakeLock = false)
            scheduleNativeRenewalIfNeeded()
        } else {
            nativeActiveTurns.set(0)
            nativeActiveJobs.set(0)
            releaseLocks()
        }
    }

    private fun scheduleNativeRenewalIfNeeded() {
        mainHandler.removeCallbacks(nativeRenewRunnable)
        if (serviceActive.get() && hasNativeActiveWork()) {
            mainHandler.postDelayed(nativeRenewRunnable, NATIVE_RENEW_INTERVAL_MS)
        }
    }

    private fun applyLockState(
        holdWakeLockMs: Long,
        holdWifiLock: Boolean,
        releaseWakeLock: Boolean,
        nativeGraceLock: Boolean = false,
        forceReleaseWakeLock: Boolean = false
    ) {
        val nowMs = SystemClock.elapsedRealtime()
        if (holdWakeLockMs > 0L) {
            val clamped = holdWakeLockMs.coerceIn(60_000L, 20 * 60 * 1000L)
            wakeLockUntilMs = maxOf(wakeLockUntilMs, nowMs + clamped)
            if (nativeGraceLock) {
                nativeGraceUntilMs = maxOf(nativeGraceUntilMs, nowMs + clamped)
            }
            val effectiveDuration = (wakeLockUntilMs - nowMs).coerceAtLeast(clamped)
            runCatching { lock?.acquire(effectiveDuration) }
            if (holdWifiLock) {
                runCatching {
                    if (wifiLock?.isHeld != true) wifiLock?.acquire()
                }
            }
            if (holdWifiLock || wifiLock?.isHeld == true) {
                mainHandler.removeCallbacks(wifiReleaseRunnable)
                mainHandler.postDelayed(wifiReleaseRunnable, effectiveDuration + 1000L)
            }
            scheduleNativeRenewalIfNeeded()
        } else if (forceReleaseWakeLock) {
            releaseLocks()
        } else if (releaseWakeLock || nowMs >= wakeLockUntilMs) {
            // Never release CPU/Wi-Fi locks while DSH or SafetyGate still has active native work,
            // OR while a native 120s app-switch / 90s post-turn grace window is still protecting
            // background sockets from Android OEM freezer & Doze!
            if (hasNativeActiveWork()) {
                renewLocksForNativeWork()
            } else if (!forceReleaseWakeLock && nowMs < nativeGraceUntilMs) {
                val remaining = (nativeGraceUntilMs - nowMs).coerceAtLeast(1000L)
                mainHandler.removeCallbacks(wifiReleaseRunnable)
                mainHandler.postDelayed(wifiReleaseRunnable, remaining + 1000L)
            } else {
                releaseLocks()
            }
        }
    }

    internal fun updateInProcess(
        heading: String,
        detail: String,
        holdWakeLockMs: Long,
        holdWifiLock: Boolean,
        releaseWakeLock: Boolean,
        nativeGraceLock: Boolean = false,
        forceReleaseWakeLock: Boolean = false,
        preserveExistingBannerIfActive: Boolean = false
    ) {
        mainHandler.post {
            if (!serviceActive.get() || activeInstance !== this) return@post
            applyLockState(holdWakeLockMs, holdWifiLock, releaseWakeLock, nativeGraceLock, forceReleaseWakeLock)
            if (preserveExistingBannerIfActive && !lastHeading.isNullOrBlank()) {
                return@post
            }
            if (heading == lastHeading && detail == lastDetail) {
                if (pendingBannerHeading != null || pendingBannerDetail != null) {
                    pendingBannerHeading = null
                    pendingBannerDetail = null
                    mainHandler.removeCallbacks(deferredBannerFlushRunnable)
                }
                return@post
            }
            val nowElapsed = SystemClock.elapsedRealtime()
            val elapsedSincePost = nowElapsed - lastNotifPostElapsedMs
            if (lastNotifPostElapsedMs <= 0L || elapsedSincePost >= MIN_NOTIF_UPDATE_INTERVAL_MS) {
                mainHandler.removeCallbacks(deferredBannerFlushRunnable)
                pendingBannerHeading = null
                pendingBannerDetail = null
                lastHeading = heading
                lastDetail = detail
                lastNotifPostElapsedMs = nowElapsed
                val mgr = getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
                runCatching { mgr?.notify(FG_NOTIF_ID, buildNotification(heading, detail)) }
            } else {
                pendingBannerHeading = heading
                pendingBannerDetail = detail
                mainHandler.removeCallbacks(deferredBannerFlushRunnable)
                val delayMs = (MIN_NOTIF_UPDATE_INTERVAL_MS - elapsedSincePost).coerceIn(32L, MIN_NOTIF_UPDATE_INTERVAL_MS)
                mainHandler.postDelayed(deferredBannerFlushRunnable, delayMs)
            }
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        // Do not show a stale "running" notification after OS process restart with a dead engine.
        if (intent == null) {
            stopSelf(startId)
            return START_NOT_STICKY
        }

        val action = intent.action
        val cmdGen = intent.getIntExtra(KEY_GEN, -1)
        val mergedStart = if (action != ACTION_STOP) {
            synchronized(stateLock) {
                val snap = pendingStartSnapshot
                if (snap != null && snap.gen >= cmdGen) {
                    pendingStartSnapshot = null
                    snap
                } else {
                    pendingStartSnapshot = null
                    null
                }
            }
        } else {
            null
        }
        val effectiveGen = mergedStart?.gen ?: cmdGen
        val heading = mergedStart?.heading ?: intent.getStringExtra(KEY_HEADING) ?: "GrassBag 本机服务运行中"
        val detail = mergedStart?.detail ?: intent.getStringExtra(KEY_DETAIL) ?: "后台会话与终端保活中"
        val holdWakeLockMs = mergedStart?.wakeLockMs ?: intent.getLongExtra(KEY_WAKELOCK_MS, 0L)
        val holdWifiLock = mergedStart?.holdWifiLock ?: intent.getBooleanExtra(KEY_WIFI_LOCK, holdWakeLockMs > 0L)
        val releaseWakeLock = mergedStart?.releaseWakeLock ?: intent.getBooleanExtra(KEY_RELEASE_WAKELOCK, false)
        val nativeGraceLock = mergedStart?.nativeGraceLock ?: intent.getBooleanExtra(KEY_NATIVE_GRACE_LOCK, false)
        val forceReleaseWakeLock = mergedStart?.forceReleaseWakeLock ?: intent.getBooleanExtra(KEY_FORCE_RELEASE_WAKELOCK, false)
        val requireForeground = intent.getBooleanExtra(KEY_REQUIRE_FOREGROUND, false)

        val needsForegroundCall = requireForeground || !serviceActive.get() ||
            (action != ACTION_STOP && (heading != lastHeading || detail != lastDetail))

        val started = if (needsForegroundCall) {
            val notifHeading = if (action == ACTION_STOP) (lastHeading ?: heading) else heading
            val notifDetail = if (action == ACTION_STOP) (lastDetail ?: detail) else detail
            val banner = buildNotification(notifHeading, notifDetail)

            // Always fulfill startForeground contract BEFORE handling ACTION_STOP when not yet active
            // so Android 10-16 never throws ForegroundServiceDidNotStartInTimeException!
            runCatching {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                    try {
                        startForeground(FG_NOTIF_ID, banner, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
                    } catch (_: Throwable) {
                        startForeground(FG_NOTIF_ID, banner)
                    }
                } else {
                    startForeground(FG_NOTIF_ID, banner)
                }
                if (action != ACTION_STOP) {
                    lastHeading = heading
                    lastDetail = detail
                    lastNotifPostElapsedMs = SystemClock.elapsedRealtime()
                }
                true
            }.getOrDefault(false)
        } else {
            true
        }

        val shouldStop = !started ||
            (action == ACTION_STOP && (effectiveGen < 0 || effectiveGen >= intentGen.get())) ||
            (pendingStop.get() && (effectiveGen < 0 || effectiveGen <= stopGen.get()))

        if (shouldStop) {
            mainHandler.removeCallbacks(deferredBannerFlushRunnable)
            pendingBannerHeading = null
            pendingBannerDetail = null
            serviceActive.set(false)
            serviceStartedWallMs = 0L
            lastHeading = null
            lastDetail = null
            lastNotifPostElapsedMs = 0L
            if (effectiveGen < 0 || effectiveGen >= intentGen.get() || stopGen.get() >= intentGen.get()) {
                startRequested.set(false)
                pendingStop.set(false)
            }
            releaseLocks()
            if (started) {
                runCatching { stopForeground(STOP_FOREGROUND_REMOVE) }
            }
            stopSelf(startId)
            return START_NOT_STICKY
        }

        // Ignore stale ACTION_STOP intents superseded by a newer startOrUpdate() so they never
        // overwrite the live notification banner or release an active WakeLock!
        if (action == ACTION_STOP) {
            return START_NOT_STICKY
        }

        pendingStop.set(false)
        serviceActive.set(true)
        startRequested.set(true)
        applyLockState(holdWakeLockMs, holdWifiLock, releaseWakeLock, nativeGraceLock, forceReleaseWakeLock)
        return START_NOT_STICKY
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        // Sweep transient camera/PDF/share temp files whenever the app task is swiped away from Recents.
        runCatching {
            applicationContext
                .getSharedPreferences("gb_camera_state", Context.MODE_PRIVATE)
                .edit { remove("pending_path") }
            sweepTransientCacheDirsNoFollow(
                listOf(applicationContext.cacheDir, applicationContext.externalCacheDir)
            )
        }
        // When the user swipes GrassBag away from Recents, stop the foreground service cleanly if
        // neither active native work nor a running local engine needs background survival; otherwise
        // keep the FGS alive so active turns/downloads/jobs finish cleanly.
        if (!hasNativeActiveWork() && !RuntimeController.peekOwnsForegroundService()) {
            stop(applicationContext)
        }
        super.onTaskRemoved(rootIntent)
    }

    override fun onDestroy() {
        mainHandler.removeCallbacks(deferredBannerFlushRunnable)
        pendingBannerHeading = null
        pendingBannerDetail = null
        if (activeInstance === this) {
            activeInstance = null
        }
        if (pendingStop.get() || stopGen.get() >= intentGen.get()) {
            startRequested.set(false)
            pendingStop.set(false)
        }
        serviceActive.set(false)
        serviceStartedWallMs = 0L
        lastHeading = null
        lastDetail = null
        lastNotifPostElapsedMs = 0L
        releaseLocks()
        lock = null
        wifiLock = null
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    companion object {
        private const val TAG = "GrassBagEngineSvc"
        private const val ENGINE_CH = "grassbag_engine_channel"
        private const val ALERT_CH = "grassbag_approval_channel"
        private const val FG_NOTIF_ID = 1001
        const val ALERT_TAG_NOTIF_ID = 3999
        const val EXTRA_NOTIFY_KIND = "gb_notify_kind"
        const val EXTRA_HOST_ID = "gb_host_id"
        const val EXTRA_SESSION_ID = "gb_session_id"
        const val EXTRA_INTERACTION_ID = "gb_interaction_id"
        const val EXTRA_JOB_ID = "gb_job_id"
        private const val KEY_HEADING = "heading"
        private const val KEY_DETAIL = "detail"
        private const val KEY_WAKELOCK_MS = "wakelock_ms"
        private const val KEY_WIFI_LOCK = "wifi_lock"
        private const val KEY_RELEASE_WAKELOCK = "release_wakelock"
        private const val KEY_NATIVE_GRACE_LOCK = "native_grace_lock"
        private const val KEY_FORCE_RELEASE_WAKELOCK = "force_release_wakelock"
        private const val KEY_REQUIRE_FOREGROUND = "require_foreground"
        private const val KEY_GEN = "gen"
        private const val ACTION_STOP = "dev.grassbag.grassbag.ACTION_STOP_ENGINE_SVC"
        private const val NATIVE_RENEW_INTERVAL_MS = 4 * 60 * 1000L
        private const val NATIVE_HEARTBEAT_MAX_STALE_MS = 45 * 60 * 1000L
        private const val MIN_NOTIF_UPDATE_INTERVAL_MS = 650L

        private data class PendingStartSnapshot(
            val gen: Int,
            val heading: String,
            val detail: String,
            val wakeLockMs: Long,
            val holdWifiLock: Boolean,
            val releaseWakeLock: Boolean,
            val nativeGraceLock: Boolean,
            val forceReleaseWakeLock: Boolean
        )

        private val alertCounter = AtomicInteger(3000)
        private val intentGen = AtomicInteger(0)
        private val stopGen = AtomicInteger(0)
        private val serviceActive = AtomicBoolean(false)
        private val startRequested = AtomicBoolean(false)
        private val pendingStop = AtomicBoolean(false)
        private val nativeActiveTurns = AtomicInteger(0)
        private val nativeActiveJobs = AtomicInteger(0)
        private val stateLock = Any()
        @Volatile
        private var activeInstance: GrassBagEngineService? = null
        @Volatile
        private var serviceStartedWallMs: Long = 0L
        private var pendingStartSnapshot: PendingStartSnapshot? = null
        private var lastStartDispatchElapsedMs: Long = 0L
        @Volatile
        private var wakeLockUntilMs: Long = 0L
        @Volatile
        private var nativeGraceUntilMs: Long = 0L
        @Volatile
        private var lastNativeWorkHeartbeatMs: Long = 0L

        fun isServiceActive(): Boolean = serviceActive.get()

        fun isHoldingWakeLock(): Boolean =
            serviceActive.get() && SystemClock.elapsedRealtime() < wakeLockUntilMs

        fun hasNativeActiveWork(): Boolean {
            if (SafetyGate.hasActiveTurn()) return true
            val count = nativeActiveTurns.get() + nativeActiveJobs.get()
            if (count <= 0) return false
            return (SystemClock.elapsedRealtime() - lastNativeWorkHeartbeatMs) <= NATIVE_HEARTBEAT_MAX_STALE_MS
        }

        fun updateNativeActiveWork(
            ctx: Context,
            activeTurns: Int,
            activeJobs: Int,
            reason: String? = null
        ) {
            val turns = activeTurns.coerceAtLeast(0)
            val jobs = activeJobs.coerceAtLeast(0)
            nativeActiveTurns.set(turns)
            nativeActiveJobs.set(jobs)
            if (turns > 0 || jobs > 0) {
                lastNativeWorkHeartbeatMs = SystemClock.elapsedRealtime()
                val isPhone = SafetyGate.hasActiveTurn()
                val heading = when {
                    isPhone -> "GrassBag 正在操控手机"
                    turns > 0 -> "GrassBag 正在后台执行对话"
                    else -> "GrassBag 后台任务运行中"
                }
                val detail = when {
                    isPhone -> "操作执行中并保持网络稳定 · 可在悬浮岛随时暂停"
                    turns > 0 && jobs > 0 -> "$turns 个对话 + $jobs 个任务进行中 · 防止切后台断连"
                    turns > 0 -> "模型思考与工具执行中 · 后台 CPU/Wi-Fi 保活中"
                    else -> "$jobs 个后台任务运行中 · 持续保活中"
                }
                startOrUpdate(
                    ctx = ctx,
                    heading = heading,
                    detail = detail,
                    wakeLockMs = 10 * 60 * 1000L,
                    holdWifiLock = true,
                    preserveExistingBannerIfActive = GrassBagBridgePlugin.hasActiveUi()
                )
            } else if (!SafetyGate.hasActiveTurn() && serviceActive.get()) {
                // Keep a short 90s cooldown before dropping WakeLock when a turn finishes
                // so multi-step follow-ups or quick app switches never race with lock release!
                val now = SystemClock.elapsedRealtime()
                if (wakeLockUntilMs > now + 90_000L) {
                    wakeLockUntilMs = now + 90_000L
                }
                startOrUpdate(
                    ctx = ctx,
                    heading = "GrassBag 本机引擎运行中",
                    detail = "本机 DSH 服务已就绪 · 后台待命保活",
                    wakeLockMs = 90_000L,
                    holdWifiLock = true,
                    nativeGraceLock = true,
                    preserveExistingBannerIfActive = GrassBagBridgePlugin.hasActiveUi()
                )
            }
        }

        fun clearNativeActiveWork() {
            nativeActiveTurns.set(0)
            nativeActiveJobs.set(0)
            lastNativeWorkHeartbeatMs = 0L
        }

        private fun isProcessForeground(ctx: Context): Boolean {
            return runCatching {
                val am = ctx.getSystemService(Context.ACTIVITY_SERVICE) as? ActivityManager ?: return false
                val myPid = android.os.Process.myPid()
                val proc = am.runningAppProcesses?.firstOrNull { it.pid == myPid } ?: return false
                proc.importance == ActivityManager.RunningAppProcessInfo.IMPORTANCE_FOREGROUND &&
                    (MainActivity.isMainActivityResumed || MainActivity.isMainActivityStarted)
            }.getOrDefault(false)
        }

        private fun canStartForegroundServiceFromBackground(ctx: Context): Boolean {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return true
            if (isProcessForeground(ctx)) return true
            if (GrassBagAccessibilityService.isRunning()) return true
            val pm = ctx.getSystemService(Context.POWER_SERVICE) as? PowerManager
            if (pm != null && runCatching { pm.isIgnoringBatteryOptimizations(ctx.packageName) }.getOrDefault(false)) {
                return true
            }
            val canOverlay = runCatching { Settings.canDrawOverlays(ctx) }.getOrDefault(false)
            if (canOverlay) {
                // On Android 14+ (API 34+), SYSTEM_ALERT_WINDOW only exempts background FGS start
                // while a visible overlay window is actively shown.
                if (Build.VERSION.SDK_INT < Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                    return true
                }
                if (PhoneOverlayController.peekInstance()?.isHudVisible() == true) {
                    return true
                }
            }
            return false
        }

        private val channelsRegistered = AtomicBoolean(false)

        fun registerChannels(ctx: Context) {
            if (!channelsRegistered.compareAndSet(false, true)) return
            val mgr = ctx.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            if (mgr.getNotificationChannel(ENGINE_CH) == null) {
                mgr.createNotificationChannel(
                    NotificationChannel(ENGINE_CH, "GrassBag 后台保活", NotificationManager.IMPORTANCE_LOW).apply {
                        setShowBadge(false)
                        enableVibration(false)
                        setSound(null, null)
                    }
                )
            }
            if (mgr.getNotificationChannel(ALERT_CH) == null) {
                mgr.createNotificationChannel(
                    NotificationChannel(ALERT_CH, "审批与任务完成提醒", NotificationManager.IMPORTANCE_HIGH)
                )
            }
        }

        fun startOrUpdate(
            ctx: Context,
            heading: String,
            detail: String,
            wakeLockMs: Long = 0L,
            releaseWakeLock: Boolean = false,
            holdWifiLock: Boolean = wakeLockMs > 0L,
            nativeGraceLock: Boolean = false,
            forceReleaseWakeLock: Boolean = false,
            preserveExistingBannerIfActive: Boolean = false,
            callerIsForeground: Boolean = false
        ) {
            // Lock-free fast path when the foreground service is ALREADY active: avoids acquiring
            // `stateLock` or issuing Binder IPCs on the Android main thread during `MainActivity.onPause()`!
            val liveFast = activeInstance
            if (serviceActive.get() && liveFast != null && !pendingStop.get()) {
                startRequested.set(true)
                liveFast.updateInProcess(
                    heading = heading,
                    detail = detail,
                    holdWakeLockMs = wakeLockMs,
                    holdWifiLock = holdWifiLock,
                    releaseWakeLock = releaseWakeLock,
                    nativeGraceLock = nativeGraceLock,
                    forceReleaseWakeLock = forceReleaseWakeLock,
                    preserveExistingBannerIfActive = preserveExistingBannerIfActive
                )
                return
            }

            // Perform thread-safe channel registration and foreground/exemption Binder checks
            // OUTSIDE `stateLock` so background workers never block the UI thread on monitor entry.
            registerChannels(ctx)
            val fg = callerIsForeground || isProcessForeground(ctx)
            val bgExempt = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && !serviceActive.get() && !fg) {
                canStartForegroundServiceFromBackground(ctx)
            } else {
                true
            }

            val dispatchIntent: Pair<Intent, Boolean>? = synchronized(stateLock) {
                val live = activeInstance
                // Re-check inside lock in case service became active concurrently.
                if (serviceActive.get() && live != null && !pendingStop.get()) {
                    pendingStop.set(false)
                    startRequested.set(true)
                    live.updateInProcess(
                        heading = heading,
                        detail = detail,
                        holdWakeLockMs = wakeLockMs,
                        holdWifiLock = holdWifiLock,
                        releaseWakeLock = releaseWakeLock,
                        nativeGraceLock = nativeGraceLock,
                        forceReleaseWakeLock = forceReleaseWakeLock,
                        preserveExistingBannerIfActive = preserveExistingBannerIfActive
                    )
                    return@synchronized null
                }
                val nowElapsed = SystemClock.elapsedRealtime()
                val inFlight = pendingStartSnapshot
                if (startRequested.get() && !serviceActive.get() && !pendingStop.get() &&
                    inFlight != null && (nowElapsed - lastStartDispatchElapsedMs) < 2_500L
                ) {
                    val keepBanner = preserveExistingBannerIfActive && inFlight.heading.isNotBlank()
                    val mergedWakeMs = maxOf(inFlight.wakeLockMs, wakeLockMs)
                    pendingStartSnapshot = PendingStartSnapshot(
                        gen = inFlight.gen,
                        heading = if (keepBanner) inFlight.heading else heading,
                        detail = if (keepBanner) inFlight.detail else detail,
                        wakeLockMs = mergedWakeMs,
                        holdWifiLock = inFlight.holdWifiLock || holdWifiLock,
                        releaseWakeLock = if (mergedWakeMs > 0L) false else (inFlight.releaseWakeLock && releaseWakeLock),
                        nativeGraceLock = inFlight.nativeGraceLock || nativeGraceLock,
                        forceReleaseWakeLock = forceReleaseWakeLock
                    )
                    return@synchronized null
                }
                // On Android 12+, only start a brand-new FGS from background when an official OS exemption holds.
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && !serviceActive.get() && !fg && !bgExempt) {
                    Log.i(TAG, "Skipping startForegroundService while app is backgrounded without FGS exemption")
                    return@synchronized null
                }
                val gen = intentGen.incrementAndGet()
                pendingStop.set(false)
                pendingStartSnapshot = PendingStartSnapshot(
                    gen = gen,
                    heading = heading,
                    detail = detail,
                    wakeLockMs = wakeLockMs,
                    holdWifiLock = holdWifiLock,
                    releaseWakeLock = releaseWakeLock,
                    nativeGraceLock = nativeGraceLock,
                    forceReleaseWakeLock = forceReleaseWakeLock
                )
                lastStartDispatchElapsedMs = nowElapsed
                val useFgsStart = !serviceActive.get() || !fg
                val svcIntent = Intent(ctx, GrassBagEngineService::class.java).apply {
                    putExtra(KEY_GEN, gen)
                    putExtra(KEY_HEADING, heading)
                    putExtra(KEY_DETAIL, detail)
                    putExtra(KEY_WAKELOCK_MS, wakeLockMs)
                    putExtra(KEY_WIFI_LOCK, holdWifiLock)
                    putExtra(KEY_RELEASE_WAKELOCK, releaseWakeLock)
                    putExtra(KEY_NATIVE_GRACE_LOCK, nativeGraceLock)
                    putExtra(KEY_FORCE_RELEASE_WAKELOCK, forceReleaseWakeLock)
                    putExtra(KEY_REQUIRE_FOREGROUND, useFgsStart)
                }
                startRequested.set(true)
                svcIntent to useFgsStart
            }

            if (dispatchIntent != null) {
                val (svcIntent, useFgsStart) = dispatchIntent
                runCatching {
                    if (useFgsStart) {
                        ctx.startForegroundService(svcIntent)
                    } else {
                        ctx.startService(svcIntent)
                    }
                }.onFailure { err ->
                    synchronized(stateLock) {
                        if (!serviceActive.get()) {
                            startRequested.set(false)
                            pendingStop.set(false)
                            pendingStartSnapshot = null
                        }
                    }
                    Log.w(TAG, "startOrUpdate failed: ${err.message}")
                }
            }
        }

        fun stop(ctx: Context) {
            synchronized(stateLock) {
                // Never fire a ghost startService(ACTION_STOP) when FGS was never started or requested
                // (avoids ghost notification flash & Android 8+ background IllegalStateException).
                if (!serviceActive.get() && !startRequested.get()) {
                    return
                }
                val gen = intentGen.incrementAndGet()
                stopGen.set(gen)
                pendingStop.set(true)
                pendingStartSnapshot = null
                if (!serviceActive.get()) {
                    // Start intent is in flight (startForeground() has not run yet). Do NOT call ctx.stopService()
                    // here — onStartCommand() will fulfill startForeground() first and immediately self-stop cleanly!
                    return
                }
                startRequested.set(false)
                // When backgrounded on Android 8+, avoid ctx.startService(ACTION_STOP) which can race with
                // OS background start restrictions; stopping an already-foregrounded service via stopService() is safe.
                // Keep pendingStop=true (with stopGen=gen) so any in-flight startService intent with cmdGen <= stopGen
                // cannot resurrect the FGS + WakeLock if delivered before onDestroy().
                if (!isProcessForeground(ctx)) {
                    serviceActive.set(false)
                    serviceStartedWallMs = 0L
                    runCatching { ctx.stopService(Intent(ctx, GrassBagEngineService::class.java)) }
                    return
                }
                val stopIntent = Intent(ctx, GrassBagEngineService::class.java).apply {
                    action = ACTION_STOP
                    putExtra(KEY_GEN, gen)
                }
                runCatching { ctx.startService(stopIntent) }.onFailure {
                    // Service is already active and foregrounded, so stopService fallback is safe here.
                    serviceActive.set(false)
                    serviceStartedWallMs = 0L
                    runCatching { ctx.stopService(Intent(ctx, GrassBagEngineService::class.java)) }
                }
            }
        }

        fun postAlertNotification(
            ctx: Context,
            heading: String,
            detail: String,
            tag: String? = null,
            kind: String? = null,
            hostId: String? = null,
            sessionId: String? = null,
            interactionId: String? = null,
            jobId: String? = null
        ) {
            registerChannels(ctx)
            val mgr = ctx.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            val cleanTag = tag?.trim()?.takeIf { it.isNotEmpty() }
            val reqCode = cleanTag?.hashCode() ?: alertCounter.incrementAndGet()
            val launchIntent = Intent(ctx, MainActivity::class.java).apply {
                addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP)
                if (!kind.isNullOrBlank()) putExtra(EXTRA_NOTIFY_KIND, kind.trim())
                if (!hostId.isNullOrBlank()) putExtra(EXTRA_HOST_ID, hostId.trim())
                if (!sessionId.isNullOrBlank()) putExtra(EXTRA_SESSION_ID, sessionId.trim())
                if (!interactionId.isNullOrBlank()) putExtra(EXTRA_INTERACTION_ID, interactionId.trim())
                if (!jobId.isNullOrBlank()) putExtra(EXTRA_JOB_ID, jobId.trim())
            }
            val openApp = PendingIntent.getActivity(
                ctx,
                reqCode,
                launchIntent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )
            val builder = NotificationCompat.Builder(ctx, ALERT_CH)
                .setSmallIcon(R.drawable.ic_stat_grassbag)
                .setContentTitle(heading)
                .setContentText(detail)
                .setStyle(NotificationCompat.BigTextStyle().bigText(detail))
                .setOnlyAlertOnce(true)
                .setAutoCancel(true)
                .setContentIntent(openApp)

            val cleanInteractionId = interactionId?.trim().orEmpty()
            if (kind?.trim() == "approval" && cleanInteractionId.isNotEmpty()) {
                fun buildDecisionPendingIntent(decision: String, offset: Int): PendingIntent {
                    val actIntent = Intent(ctx, GrassBagNotificationActionReceiver::class.java).apply {
                        action = GrassBagNotificationActionReceiver.ACTION_APPROVAL_DECISION
                        putExtra(GrassBagNotificationActionReceiver.EXTRA_DECISION, decision)
                        putExtra(EXTRA_INTERACTION_ID, cleanInteractionId)
                        if (!hostId.isNullOrBlank()) putExtra(EXTRA_HOST_ID, hostId.trim())
                        if (!sessionId.isNullOrBlank()) putExtra(EXTRA_SESSION_ID, sessionId.trim())
                        if (cleanTag != null) {
                            putExtra(GrassBagNotificationActionReceiver.EXTRA_NOTIFY_TAG, cleanTag)
                        } else {
                            putExtra(GrassBagNotificationActionReceiver.EXTRA_NOTIFY_ID, reqCode)
                        }
                    }
                    return PendingIntent.getBroadcast(
                        ctx,
                        reqCode * 31 + offset,
                        actIntent,
                        PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
                    )
                }
                builder.addAction(0, "允许本次", buildDecisionPendingIntent("allow", 1))
                builder.addAction(0, "拒绝", buildDecisionPendingIntent("deny", 2))
            }

            val alert = builder.build()
            runCatching {
                if (cleanTag != null) {
                    mgr.notify(cleanTag, ALERT_TAG_NOTIF_ID, alert)
                } else {
                    mgr.notify(reqCode, alert)
                }
            }
        }

        fun cancelAlertNotification(ctx: Context, tag: String) {
            val cleanTag = tag.trim()
            if (cleanTag.isEmpty()) return
            val mgr = ctx.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            runCatching { mgr.cancel(cleanTag, ALERT_TAG_NOTIF_ID) }
        }

        internal val TRANSIENT_TASK_REMOVED_CACHE_SUBDIRS = listOf(
            "camera",
            "ephemeral_camera",
            "pdf_preview",
            "share",
            "ephemeral_share",
            "image_picker",
            "file_picker",
            "attachments"
        )

        private fun isSymbolicLinkNoFollow(file: File): Boolean {
            val lstat = runCatching { Os.lstat(file.absolutePath) }.getOrNull()
            if (lstat != null) {
                return OsConstants.S_ISLNK(lstat.st_mode)
            }
            return runCatching { Files.isSymbolicLink(file.toPath()) }.getOrDefault(true)
        }

        internal fun sweepTransientCacheDirsNoFollow(roots: List<File?>) {
            for (root in roots.filterNotNull()) {
                if (isSymbolicLinkNoFollow(root)) continue
                for (sub in TRANSIENT_TASK_REMOVED_CACHE_SUBDIRS) {
                    val subDir = File(root, sub)
                    if (isSymbolicLinkNoFollow(subDir)) {
                        // Never follow a symlinked cache subdir into external directories; remove only the link itself.
                        runCatching { TarGzExtractor.deleteTreeNoFollow(subDir) }
                        continue
                    }
                    subDir.listFiles()?.forEach { entry ->
                        runCatching { TarGzExtractor.deleteTreeNoFollow(entry) }
                    }
                }
            }
        }
    }
}
