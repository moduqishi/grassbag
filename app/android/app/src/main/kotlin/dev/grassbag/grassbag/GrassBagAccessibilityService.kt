package dev.grassbag.grassbag

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.AccessibilityServiceInfo
import android.accessibilityservice.GestureDescription
import android.app.ActivityOptions
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.ClipData
import android.content.ClipboardManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.res.Configuration
import android.graphics.Bitmap
import android.graphics.Path
import android.graphics.Rect
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.util.Base64
import android.view.Display
import android.view.WindowManager
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityManager
import android.view.accessibility.AccessibilityNodeInfo
import android.view.accessibility.AccessibilityWindowInfo
import androidx.annotation.RequiresApi
import androidx.core.graphics.scale
import androidx.core.util.size
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArraySet
import java.util.concurrent.CountDownLatch
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference

/**
 * Opt-in AccessibilityService powering SafetyGate-protected Phone Control tools &
 * [PhoneOverlayController] Liquid Glass HUD / out-of-app confirmation cards.
 */
class GrassBagAccessibilityService : AccessibilityService() {

    data class CachedScreenNode(
        val id: String,
        val label: String,
        val cx: Float,
        val cy: Float,
        val editable: Boolean,
        val sensitive: Boolean,
        val packageName: String,
        val bounds: Rect = Rect(),
        val clickable: Boolean = false,
        val scrollable: Boolean = false,
        val viewId: String? = null,
        val displayId: Int = Display.DEFAULT_DISPLAY,
        val capturedAtMs: Long = System.currentTimeMillis()
    )

    private data class TreeSnapshot(
        val packageName: String,
        val lines: List<String>,
        val capturedAtMs: Long
    )

    private val mainHandler = Handler(Looper.getMainLooper())
    private val screenshotExecutor: ExecutorService = Executors.newSingleThreadExecutor { r ->
        Thread(r, "gb-a11y-shot").apply { isDaemon = true }
    }
    private val lastScreenNodes = ConcurrentHashMap<String, CachedScreenNode>()
    private val lastTreeSnapshotByDisplay = ConcurrentHashMap<Int, TreeSnapshot>()
    private val lastUiEventAtByDisplay = ConcurrentHashMap<Int, Long>()
    private data class WindowStateMark(val packageName: String, val at: Long)
    private val lastWindowStateByDisplay = ConcurrentHashMap<Int, WindowStateMark>()
    private val lastForegroundPkgByDisplay = ConcurrentHashMap<Int, String>()
    private val appLabelCache = ConcurrentHashMap<String, String>()
    private var screenOffRegistered = false
    @Volatile
    private var lastMainScreenshotAtMs: Long = 0L

    private class ExposedByteArrayOutputStream(initialCapacity: Int) : ByteArrayOutputStream(initialCapacity) {
        fun rawBuffer(): ByteArray = buf
    }

    private val screenOffReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            if (intent?.action == Intent.ACTION_SCREEN_OFF) {
                PhoneOverlayController.getInstance(applicationContext).dismissAll()
                VirtualDisplayController.stop(hideMonitor = true)
                SafetyGate.endTurn(null)
            }
        }
    }

    override fun onCreate() {
        super.onCreate()
        runCatching { SafetyGate.init(applicationContext) }
    }

    override fun onServiceConnected() {
        runCatching { super.onServiceConnected() }
        runCatching { SafetyGate.init(applicationContext) }
        activeInstance = this
        serviceConnected.set(true)
        PhoneOverlayController.getInstance(applicationContext).attachService(this)
        if (!screenOffRegistered) {
            runCatching {
                val filter = IntentFilter(Intent.ACTION_SCREEN_OFF)
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    registerReceiver(screenOffReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
                } else {
                    registerReceiver(screenOffReceiver, filter)
                }
                screenOffRegistered = true
            }
        }
        notifyStateChanged(true)
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        runCatching {
            val ev = event ?: return
            val type = ev.eventType
            if (type != AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED &&
                type != AccessibilityEvent.TYPE_WINDOW_CONTENT_CHANGED
            ) {
                return
            }
            val now = android.os.SystemClock.elapsedRealtime()
            val dispId = when {
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU ->
                    runCatching { ev.displayId }.getOrNull() ?: return
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.R ->
                    resolveEventDisplayIdApi30(ev) ?: return
                else ->
                    Display.DEFAULT_DISPLAY
            }
            val safeDispId = dispId.takeIf { it >= 0 } ?: return
            lastUiEventAtByDisplay[safeDispId] = now
            if (type == AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED) {
                val pkg = ev.packageName?.toString()
                if (!pkg.isNullOrBlank()) lastWindowStateByDisplay[safeDispId] = WindowStateMark(pkg, now)
                if (!pkg.isNullOrBlank() &&
                    pkg != "com.android.systemui" &&
                    !pkg.contains("inputmethod", ignoreCase = true) &&
                    (pkg != applicationContext.packageName || MainActivity.isMainActivityResumed)
                ) {
                    lastForegroundPkgByDisplay[safeDispId] = pkg
                    if (safeDispId == Display.DEFAULT_DISPLAY) {
                        lastForegroundPackage = pkg
                    }
                }
            }
        }
    }

    override fun onInterrupt() {
        // Keep active task intact on system feedback interrupt (matches dsh-Go).
    }

    @RequiresApi(Build.VERSION_CODES.R)
    private fun resolveEventDisplayIdApi30(ev: AccessibilityEvent): Int? {
        val all = runCatching { windowsOnAllDisplays }.getOrNull() ?: return null
        if (all.size == 1 && all.keyAt(0) == Display.DEFAULT_DISPLAY) {
            return Display.DEFAULT_DISPLAY
        }
        val winId = ev.windowId
        if (winId >= 0) {
            for (i in 0 until all.size) {
                val windows = all.valueAt(i) ?: continue
                if (windows.any { it.id == winId }) {
                    return all.keyAt(i)
                }
            }
        }
        return null
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        PhoneOverlayController.getInstance(applicationContext).onConfigurationChanged()
        VirtualDisplayMonitorOverlay.peekInstance()?.refreshTheme()
    }

    override fun onUnbind(intent: Intent?): Boolean {
        cleanupServiceState()
        return runCatching { super.onUnbind(intent) }.getOrDefault(false)
    }

    override fun onDestroy() {
        cleanupServiceState()
        runCatching { screenshotExecutor.shutdownNow() }
        runCatching { super.onDestroy() }
    }

    private fun cleanupServiceState() {
        mainHandler.removeCallbacksAndMessages(null)
        if (screenOffRegistered) {
            runCatching { unregisterReceiver(screenOffReceiver) }
            screenOffRegistered = false
        }
        PhoneOverlayController.getInstance(applicationContext).detachService(this)
        lastScreenNodes.clear()
        lastTreeSnapshotByDisplay.clear()
        lastUiEventAtByDisplay.clear()
        lastWindowStateByDisplay.clear()
        lastForegroundPkgByDisplay.clear()
        if (activeInstance === this) {
            activeInstance = null
            lastForegroundPackage = null
            serviceConnected.set(false)
            notifyStateChanged(false)
        }
    }

    fun getCachedNode(nodeId: String): CachedScreenNode? = lastScreenNodes[nodeId]

    fun clearDiffBaseline(displayId: Int? = null) {
        if (displayId == null) {
            lastTreeSnapshotByDisplay.clear()
        } else {
            lastTreeSnapshotByDisplay.remove(displayId)
        }
    }

    /**
     * Codex-style event-driven UI ActionSettler: waits until accessibility window/content events
     * on [displayId] go quiet for [quietMs] (and optionally until [expectedPackage] appears),
     * bounded tightly by [minWaitMs]..[maxWaitMs] so fast transitions settle in ~120-260ms instead
     * of wasting an entire LLM round-trip on blind `phone_wait`.
     */
    fun awaitUiSettled(
        displayId: Int = Display.DEFAULT_DISPLAY,
        expectedPackage: String? = null,
        minWaitMs: Long = 90L,
        quietMs: Long = 120L,
        maxWaitMs: Long = 600L
    ): Long {
        val start = android.os.SystemClock.elapsedRealtime()
        val deadline = start + maxWaitMs.coerceIn(minWaitMs, 3_000L)
        if (minWaitMs > 0L) {
            runCatching { Thread.sleep(minWaitMs) }
        }
        while (true) {
            if (SafetyGate.isEmergencyStopped()) break
            val now = android.os.SystemClock.elapsedRealtime()
            if (now >= deadline) break
            val lastEv = lastUiEventAtByDisplay[displayId] ?: 0L
            val quietFor = if (lastEv > 0L) (now - lastEv) else (now - start)
            val pkgMatches = if (expectedPackage.isNullOrBlank()) {
                true
            } else {
                val cur = lastForegroundPkgByDisplay[displayId] ?: currentForegroundPackage(displayId)
                cur == expectedPackage
            }
            if (pkgMatches && quietFor >= quietMs) {
                break
            }
            val sleepMs = minOf(30L, (deadline - now).coerceAtLeast(10L))
            runCatching { Thread.sleep(sleepMs) }
        }
        return (android.os.SystemClock.elapsedRealtime() - start).coerceAtLeast(0L)
    }

    private fun windowsForDisplay(displayId: Int = Display.DEFAULT_DISPLAY): List<AccessibilityWindowInfo>? {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val all = runCatching { windowsOnAllDisplays }.getOrNull()
            if (all != null) {
                val specific = all.get(displayId)
                if (specific != null) return specific.filter { it.displayId == displayId }
                if (displayId != Display.DEFAULT_DISPLAY) return emptyList()
            }
        }
        if (displayId != Display.DEFAULT_DISPLAY) return emptyList()
        return runCatching {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) windows.filter { it.displayId == displayId }
            else windows
        }.getOrNull()
    }

    internal data class ObservedAppWindow(val packageName: String, val windowId: Int)

    /** Current on-screen window only; never a cached or previously requested package. */
    internal fun observedTopAppWindow(displayId: Int): ObservedAppWindow? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return null
        return runCatching {
            val window = windowsOnAllDisplays?.get(displayId)
                ?.filter { it.displayId == displayId && it.type == AccessibilityWindowInfo.TYPE_APPLICATION }
                ?.maxByOrNull { it.layer } ?: return@runCatching null
            val root = window.root ?: return@runCatching null
            try {
                root.packageName?.toString()?.takeIf { it.isNotBlank() }
                    ?.let { ObservedAppWindow(it, window.id) }
            } finally {
                recycleCompat(root)
            }
        }.getOrNull()
    }

    // The UI captures only window identities. Resolving roots/packages can block on a
    // different app, so it is deferred to the worker and must match the captured ID.
    internal fun handoffWindows(displayId: Int): HandoffWindows? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R || displayId <= Display.DEFAULT_DISPLAY) return null
        return runCatching {
            val mark = lastWindowStateByDisplay[displayId]
            val all = windowsOnAllDisplays ?: return@runCatching null
            if (all.get(Display.DEFAULT_DISPLAY) == null) return@runCatching null
            fun apps(id: Int) = all.get(id).orEmpty()
                .filter { it.displayId == id && it.type == AccessibilityWindowInfo.TYPE_APPLICATION }
                .sortedByDescending { it.layer }.map { it.id }
            val snapshot = HandoffWindows(displayId, apps(displayId), apps(Display.DEFAULT_DISPLAY), mark)
            snapshot.takeIf { lastWindowStateByDisplay[displayId] === mark }
        }.getOrNull()
    }

    internal fun lastWindowStateChangeAt(displayId: Int, packageName: String): Long =
        lastWindowStateByDisplay[displayId]?.takeIf { it.packageName == packageName }?.at ?: 0L

    fun currentForegroundPackage(displayId: Int = Display.DEFAULT_DISPLAY): String? {
        // Inspect AccessibilityWindows by type so ALL IMEs (WeType, Baidu, Samsung Honeyboard, Gboard)
        // and our own Accessibility overlays are excluded cleanly, while active interactive SystemUI
        // surfaces (Notification Shade, Quick Settings, Lock Screen, SystemUI dialogs) ARE returned
        // so SafetyGate.systemWriteBlockedPackages cannot be bypassed!
        val activeFromWindows = runCatching {
            val allWindows = windowsForDisplay(displayId) ?: return@runCatching null
            var bestActivePkg: String? = null
            var bestActiveLayer = Int.MIN_VALUE
            var bestAppPkg: String? = null
            var bestAppLayer = Int.MIN_VALUE
            for (win in allWindows) {
                val type = win.type
                if (type == AccessibilityWindowInfo.TYPE_INPUT_METHOD ||
                    type == AccessibilityWindowInfo.TYPE_ACCESSIBILITY_OVERLAY
                ) {
                    continue
                }
                val isInteractive = win.isActive || win.isFocused
                if (type == AccessibilityWindowInfo.TYPE_SYSTEM && !isInteractive) {
                    // Ignore passive status bar / navigation bar windows.
                    continue
                }
                val r = win.root ?: continue
                val p = try {
                    r.packageName?.toString()?.takeIf { it.isNotBlank() }
                } finally {
                    recycleCompat(r)
                }
                if (p == null || p.contains("inputmethod", ignoreCase = true)) continue
                val layer = win.layer
                if (isInteractive && layer >= bestActiveLayer) {
                    bestActiveLayer = layer
                    bestActivePkg = p
                }
                if (type == AccessibilityWindowInfo.TYPE_APPLICATION && layer >= bestAppLayer) {
                    bestAppLayer = layer
                    bestAppPkg = p
                }
            }
            bestActivePkg ?: bestAppPkg
        }.getOrNull()
        if (activeFromWindows != null) {
            if (displayId != Display.DEFAULT_DISPLAY && displayId == VirtualDisplayController.activeDisplayId()) {
                VirtualDisplayController.syncObservedForegroundApp(displayId, activeFromWindows)
            }
            return activeFromWindows
        }

        if (displayId != Display.DEFAULT_DISPLAY) {
            return VirtualDisplayController.queryTopPackage(displayId)
                ?: lastForegroundPkgByDisplay[displayId]
                ?: VirtualDisplayController.currentAppPackage().takeIf { it.isNotBlank() }
        }

        val root = waitForActiveRoot(retries = 2)
        val rootPkg = try {
            val winType = runCatching { root?.window?.type }.getOrNull()
            if (winType == AccessibilityWindowInfo.TYPE_INPUT_METHOD ||
                winType == AccessibilityWindowInfo.TYPE_ACCESSIBILITY_OVERLAY
            ) {
                null
            } else {
                root?.packageName?.toString()?.takeIf {
                    it.isNotBlank() && !it.contains("inputmethod", ignoreCase = true)
                }
            }
        } finally {
            recycleCompat(root)
        }
        return rootPkg ?: lastForegroundPackage
    }

    fun resolveAppLabel(pkg: String?): String? {
        if (pkg.isNullOrBlank()) return null
        appLabelCache[pkg]?.let { return it }
        val resolved = runCatching {
            val ai = packageManager.getApplicationInfo(pkg, 0)
            packageManager.getApplicationLabel(ai)?.toString()?.takeIf { it.isNotBlank() }
        }.getOrNull()
        if (resolved != null) {
            if (appLabelCache.size > 256) appLabelCache.clear()
            appLabelCache[pkg] = resolved
        }
        return resolved
    }

    /**
     * Brings GrassBag's MainActivity cleanly back to the foreground from the AccessibilityService
     * context (sanctioned OS exemption for Android 10-16 Background Activity Launch restrictions).
     */
    @RequiresApi(Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
    private fun backgroundActivityStartAllowMode(): Int =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.BAKLAVA) {
            ActivityOptions.MODE_BACKGROUND_ACTIVITY_START_ALLOW_ALWAYS
        } else {
            @Suppress("DEPRECATION")
            ActivityOptions.MODE_BACKGROUND_ACTIVITY_START_ALLOWED
        }

    fun bringGrassBagToFront(preferPendingIntent: Boolean = false): Boolean {
        val intent = Intent(this, MainActivity::class.java).apply {
            action = Intent.ACTION_MAIN
            addCategory(Intent.CATEGORY_LAUNCHER)
            addFlags(
                Intent.FLAG_ACTIVITY_NEW_TASK or
                    Intent.FLAG_ACTIVITY_SINGLE_TOP or
                    Intent.FLAG_ACTIVITY_REORDER_TO_FRONT or
                    Intent.FLAG_ACTIVITY_RESET_TASK_IF_NEEDED
            )
        }
        if (!preferPendingIntent) {
            val directOk = runCatching {
                startActivity(intent)
                true
            }.getOrDefault(false)
            if (directOk) return true
        }
        return runCatching {
            val creatorOpts = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.VANILLA_ICE_CREAM) {
                ActivityOptions.makeBasic()
                    .setPendingIntentCreatorBackgroundActivityStartMode(backgroundActivityStartAllowMode())
                    .toBundle()
            } else {
                null
            }
            val pi = PendingIntent.getActivity(
                this,
                7701,
                intent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
                creatorOpts
            )
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                val opts = ActivityOptions.makeBasic()
                    .setPendingIntentBackgroundActivityStartMode(backgroundActivityStartAllowMode())
                    .toBundle()
                pi.send(this, 0, null, null, null, null, opts)
            } else {
                pi.send()
            }
            true
        }.getOrDefault(false)
    }

    /**
     * Resolves the active application/interactive window root while skipping IME (`TYPE_INPUT_METHOD`),
     * Accessibility overlays (`TYPE_ACCESSIBILITY_OVERLAY`), and passive system bars so soft keyboards
     * and GrassBag's own HUD never shadow target app UI trees or focused input fields.
     */
    private fun findActiveAppRoot(
        retries: Int = 2,
        displayId: Int = Display.DEFAULT_DISPLAY
    ): AccessibilityNodeInfo? {
        for (attempt in 0 until retries) {
            val fromWindows = runCatching {
                val allWindows = windowsForDisplay(displayId) ?: return@runCatching null
                var bestActiveRoot: AccessibilityNodeInfo? = null
                var bestActiveLayer = Int.MIN_VALUE
                var bestAppRoot: AccessibilityNodeInfo? = null
                var bestAppLayer = Int.MIN_VALUE
                try {
                    for (win in allWindows) {
                        val type = win.type
                        if (type == AccessibilityWindowInfo.TYPE_INPUT_METHOD ||
                            type == AccessibilityWindowInfo.TYPE_ACCESSIBILITY_OVERLAY
                        ) {
                            continue
                        }
                        val isInteractive = win.isActive || win.isFocused
                        if (type == AccessibilityWindowInfo.TYPE_SYSTEM && !isInteractive) {
                            continue
                        }
                        val r = win.root ?: continue
                        val p = r.packageName?.toString()?.takeIf { it.isNotBlank() }
                        if (p == null || p.contains("inputmethod", ignoreCase = true)) {
                            recycleCompat(r)
                            continue
                        }
                        val layer = win.layer
                        var kept = false
                        if (isInteractive && layer >= bestActiveLayer) {
                            if (bestActiveRoot != null && bestActiveRoot !== bestAppRoot) {
                                recycleCompat(bestActiveRoot)
                            }
                            bestActiveLayer = layer
                            bestActiveRoot = r
                            kept = true
                        }
                        if (type == AccessibilityWindowInfo.TYPE_APPLICATION && layer >= bestAppLayer) {
                            if (bestAppRoot != null && bestAppRoot !== bestActiveRoot) {
                                recycleCompat(bestAppRoot)
                            }
                            bestAppLayer = layer
                            bestAppRoot = r
                            kept = true
                        }
                        if (!kept) {
                            recycleCompat(r)
                        }
                    }
                    val winner = bestActiveRoot ?: bestAppRoot
                    if (bestActiveRoot != null && bestActiveRoot !== winner) recycleCompat(bestActiveRoot)
                    if (bestAppRoot != null && bestAppRoot !== winner) recycleCompat(bestAppRoot)
                    winner
                } catch (t: Throwable) {
                    if (bestActiveRoot != null) recycleCompat(bestActiveRoot)
                    if (bestAppRoot != null && bestAppRoot !== bestActiveRoot) recycleCompat(bestAppRoot)
                    null
                }
            }.getOrNull()
            if (fromWindows != null) return fromWindows

            if (displayId == Display.DEFAULT_DISPLAY) {
                val activeRoot = mainDisplayRoot()
                if (activeRoot != null) {
                    val winType = runCatching { activeRoot.window?.type }.getOrNull()
                    val pkg = activeRoot.packageName?.toString()
                    val isFiltered = winType == AccessibilityWindowInfo.TYPE_INPUT_METHOD ||
                        winType == AccessibilityWindowInfo.TYPE_ACCESSIBILITY_OVERLAY ||
                        (!pkg.isNullOrBlank() && pkg.contains("inputmethod", ignoreCase = true))
                    if (!isFiltered) {
                        return activeRoot
                    }
                    recycleCompat(activeRoot)
                }
            }
            if (attempt + 1 < retries) {
                runCatching { Thread.sleep(90L) }
            }
        }
        return null
    }

    /** The active window is global and may belong to a secondary display. */
    private fun mainDisplayRoot(): AccessibilityNodeInfo? {
        val root = runCatching { rootInActiveWindow }.getOrNull() ?: return null
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R ||
            runCatching { root.window?.displayId }.getOrNull() == Display.DEFAULT_DISPLAY
        ) return root
        recycleCompat(root)
        return null
    }

    private fun waitForActiveRoot(retries: Int = 3): AccessibilityNodeInfo? {
        for (i in 0 until retries) {
            val r = mainDisplayRoot()
            if (r != null) return r
            if (i + 1 < retries) {
                runCatching { Thread.sleep(110L) }
            }
        }
        return null
    }

    @Suppress("DEPRECATION")
    private fun recycleCompat(node: AccessibilityNodeInfo?) {
        if (node != null && Build.VERSION.SDK_INT < Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            runCatching { node.recycle() }
        }
    }

    private fun copyNodeCompat(node: AccessibilityNodeInfo): AccessibilityNodeInfo =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            AccessibilityNodeInfo(node)
        } else {
            @Suppress("DEPRECATION")
            AccessibilityNodeInfo.obtain(node)
        }

    private fun nodeHintCompat(node: AccessibilityNodeInfo): String? =
        node.hintText?.toString()

    private fun isNodeOrAncestorsSensitive(node: AccessibilityNodeInfo?): Boolean {
        var cur = node
        var depth = 0
        try {
            while (cur != null && depth < 4) {
                val hintOrDesc = listOfNotNull(cur.contentDescription?.toString(), nodeHintCompat(cur)).joinToString(" ")
                val isPwd = runCatching { cur.isPassword }.getOrDefault(false)
                val editable = runCatching { cur.isEditable }.getOrDefault(false)
                // Check ancestors (`depth > 0`) regardless of `isEditable` so Material TextInputLayout /
                // custom PIN/OTP wrapper containers carrying "密码"/"验证码"/"银行卡号" are always caught.
                val textForCheck = if (depth == 0 && editable) cur.text?.toString() else null
                if (isPwd || SafetyGate.isSensitiveNode(false, textForCheck, hintOrDesc.ifBlank { null }, cur.viewIdResourceName)) {
                    return true
                }
                val parent = cur.parent
                if (depth > 0) recycleCompat(cur)
                cur = parent
                depth++
            }
            return false
        } finally {
            if (cur != null && depth > 0) recycleCompat(cur)
        }
    }

    /**
     * Checks ONLY visible `TYPE_APPLICATION` windows (ignoring background OEM `TYPE_SYSTEM` daemons
     * and our own `TYPE_ACCESSIBILITY_OVERLAY` HUD/cards).
     */
    fun findBlockedVisibleWindowPackage(
        ignoreSelf: Boolean = false,
        displayId: Int = Display.DEFAULT_DISPLAY
    ): String? {
        if (displayId != Display.DEFAULT_DISPLAY && displayId == VirtualDisplayController.activeDisplayId()) {
            for (pkg in VirtualDisplayController.queryVisiblePackages(displayId)) {
                if (pkg.isBlank()) continue
                if (ignoreSelf && pkg == "dev.grassbag.grassbag") continue
                if (SafetyGate.isPackageBlocked(pkg)) return pkg
            }
        }
        return runCatching {
            val allWindows = windowsForDisplay(displayId) ?: return@runCatching null
            for (win in allWindows) {
                if (win.type != AccessibilityWindowInfo.TYPE_APPLICATION) continue
                val r = win.root ?: continue
                try {
                    val pkg = r.packageName?.toString()
                    if (pkg.isNullOrBlank()) continue
                    if (ignoreSelf && pkg == "dev.grassbag.grassbag") continue
                    if (SafetyGate.isPackageBlocked(pkg)) return@runCatching pkg
                } finally {
                    recycleCompat(r)
                }
            }
            null
        }.getOrNull()
    }

    private fun displaySizeFor(displayId: Int = Display.DEFAULT_DISPLAY): Pair<Int, Int> {
        if (displayId != Display.DEFAULT_DISPLAY && displayId == VirtualDisplayController.activeDisplayId()) {
            return VirtualDisplayController.displaySize()
        }
        return physicalScreenSize()
    }

    private fun physicalScreenSize(): Pair<Int, Int> {
        val wm = getSystemService(Context.WINDOW_SERVICE) as? WindowManager
        if (wm != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val b = runCatching { wm.maximumWindowMetrics.bounds }.getOrNull()
            if (b != null && b.width() > 0 && b.height() > 0) {
                return b.width() to b.height()
            }
        }
        val dm = android.util.DisplayMetrics()
        @Suppress("DEPRECATION")
        val gotReal = wm != null && runCatching {
            wm.defaultDisplay?.getRealMetrics(dm)
            dm.widthPixels > 0 && dm.heightPixels > 0
        }.getOrDefault(false)
        if (gotReal) return dm.widthPixels to dm.heightPixels
        val fallback = resources.displayMetrics
        return fallback.widthPixels.coerceAtLeast(1) to fallback.heightPixels.coerceAtLeast(1)
    }

    private fun clampPoint(x: Float, y: Float, displayId: Int = Display.DEFAULT_DISPLAY): Pair<Float, Float> {
        val (w, h) = displaySizeFor(displayId)
        val maxW = (w - 1).coerceAtLeast(1).toFloat()
        val maxH = (h - 1).coerceAtLeast(1).toFloat()
        return x.coerceIn(0f, maxW) to y.coerceIn(0f, maxH)
    }

    /** Inspects the visible leaf node at `(x, y)` on [displayId] to find its label & whether it is a password/OTP input. */
    fun inspectPointTarget(x: Float, y: Float, displayId: Int = Display.DEFAULT_DISPLAY): Pair<String?, Boolean> {
        val (cx, cy) = clampPoint(x, y, displayId)
        val root = findActiveAppRoot(retries = 2, displayId = displayId) ?: return Pair(null, false)
        try {
            val rect = Rect()
            var bestLabel: String? = null
            var bestArea = Long.MAX_VALUE
            var hitsSensitive = false
            var visited = 0

            fun walk(node: AccessibilityNodeInfo?, depth: Int) {
                if (node == null || depth > 42 || visited >= 1200) return
                val visible = runCatching { node.isVisibleToUser }.getOrDefault(true)
                if (!visible) return
                visited++
                rect.setEmpty()
                runCatching { node.getBoundsInScreen(rect) }

                if (!rect.isEmpty && rect.contains(cx.toInt(), cy.toInt())) {
                    val isPwd = runCatching { node.isPassword }.getOrDefault(false)
                    val editable = runCatching { node.isEditable }.getOrDefault(false)
                    val text = runCatching { node.text?.toString() }.getOrNull()?.trim()
                    val desc = runCatching { node.contentDescription?.toString() }.getOrNull()?.trim()
                    val hint = runCatching { nodeHintCompat(node) }.getOrNull()?.trim()
                    val viewId = runCatching { node.viewIdResourceName }.getOrNull()
                    val hintDesc = listOfNotNull(desc, hint).joinToString(" ").ifBlank { null }
                    if (isPwd || SafetyGate.isSensitiveNode(false, if (editable) text else null, hintDesc, viewId)) {
                        hitsSensitive = true
                    }
                    val area = rect.width().toLong() * rect.height().toLong()
                    val candidateLabel = text?.takeIf { it.isNotEmpty() }
                        ?: desc?.takeIf { it.isNotEmpty() }
                        ?: hint?.takeIf { it.isNotEmpty() }
                    if (candidateLabel != null && area <= bestArea) {
                        bestArea = area
                        bestLabel = candidateLabel.take(40)
                    }
                }
                val childCount = runCatching { node.childCount }.getOrDefault(0)
                for (i in 0 until childCount) {
                    val child = runCatching { node.getChild(i) }.getOrNull() ?: continue
                    try {
                        walk(child, depth + 1)
                    } finally {
                        recycleCompat(child)
                    }
                }
            }
            walk(root, 0)
            return Pair(bestLabel, hitsSensitive)
        } finally {
            recycleCompat(root)
        }
    }

    private fun normalizeShortRole(rawClass: String?, clickable: Boolean, editable: Boolean, scrollable: Boolean): String {
        val simple = rawClass?.substringAfterLast('.')?.lowercase() ?: ""
        return when {
            editable || simple.contains("edittext") || simple.contains("autocompletetext") -> "input"
            simple.contains("checkbox") -> "chk"
            simple.contains("switch") || simple.contains("toggle") -> "switch"
            simple.contains("radiobutton") -> "radio"
            simple.contains("seekbar") || simple.contains("slider") -> "slider"
            simple.contains("tab") -> "tab"
            simple.contains("webview") -> "web"
            scrollable || simple.contains("recycler") || simple.contains("listview") || simple.contains("scrollview") -> "list"
            simple.contains("imagebutton") || (clickable && simple.contains("image")) -> "imgbtn"
            simple.contains("button") || clickable -> "btn"
            simple.contains("imageview") || simple.contains("icon") -> "img"
            simple.contains("textview") -> "txt"
            else -> "view"
        }
    }

    /**
     * Captures the screen accessibility tree on [displayId] using Codex-inspired compact pruned
     * indented lines + incremental diffing (70-85% fewer tokens than raw JSON) while retaining
     * full backward compatibility when `format == "json"`.
     */
    fun captureScreenTree(
        maxNodes: Int = 120,
        displayId: Int = Display.DEFAULT_DISPLAY,
        disableDiff: Boolean = false,
        format: String = "compact"
    ): JSONObject {
        val safeMax = maxNodes.coerceIn(10, 260)
        val root = findActiveAppRoot(retries = 3, displayId = displayId)
        try {
            val pkg = root?.packageName?.toString()
                ?: currentForegroundPackage(displayId)
                ?: (if (displayId == Display.DEFAULT_DISPLAY) lastForegroundPackage else lastForegroundPkgByDisplay[displayId])
                ?: "unknown"
            if (displayId == Display.DEFAULT_DISPLAY && pkg == "dev.grassbag.grassbag") {
                return JSONObject()
                    .put("ok", true)
                    .put("package", pkg)
                    .put("display", "main")
                    .put("displayId", displayId)
                    .put("inGrassBag", true)
                    .put("message", "当前前台为 GrassBag 本身（安全隔离）。请先调用 phone_open(appName/package) 打开目标应用，或 phone_apps 查看已安装应用，或 phone_key(action=home) 返回桌面。")
                    .put("elements", JSONArray())
            }
            val blockedMultiWin = findBlockedVisibleWindowPackage(ignoreSelf = true, displayId = displayId)
            if (blockedMultiWin != null) {
                return JSONObject()
                    .put("ok", false)
                    .put("blocked", true)
                    .put("package", blockedMultiWin)
                    .put("reason", "blocked_sensitive_package")
            }
            if (SafetyGate.isPackageBlocked(pkg)) {
                return JSONObject()
                    .put("ok", false)
                    .put("blocked", true)
                    .put("package", pkg)
                    .put("reason", "blocked_sensitive_package")
            }

            // Clear only cached nodes belonging to this displayId so main & virtual IDs stay coherent
            lastScreenNodes.entries.removeIf { it.value.displayId == displayId }
            val (sw, sh) = displaySizeFor(displayId)
            val elements = if (format == "json") JSONArray() else null
            val compactLines = ArrayList<String>(96)
            val nowMs = System.currentTimeMillis()
            val idPrefix = if (displayId == Display.DEFAULT_DISPLAY) "n" else "v"
            var emittedCount = 0
            var visited = 0

            if (root != null) {
                val rect = Rect()
                fun walk(
                    node: AccessibilityNodeInfo?,
                    depth: Int,
                    indentLevel: Int,
                    parentSensitive: Boolean,
                    ancestorInteractiveText: String?
                ) {
                    if (node == null || emittedCount >= safeMax || depth > 48 || visited >= 1400) return
                    val visible = runCatching { node.isVisibleToUser }.getOrDefault(false)
                    if (depth > 0 && !visible) return
                    visited++
                    val editable = runCatching { node.isEditable }.getOrDefault(false)
                    val clickable = runCatching { node.isClickable }.getOrDefault(false)
                    val scrollable = runCatching { node.isScrollable }.getOrDefault(false)
                    val text = runCatching { node.text?.toString() }.getOrNull()?.trim()
                    val desc = runCatching { node.contentDescription?.toString() }.getOrNull()?.trim()
                    val hint = runCatching { nodeHintCompat(node) }.getOrNull()?.trim()
                    val viewId = runCatching { node.viewIdResourceName }.getOrNull()
                    val shortViewId = viewId?.substringAfterLast('/')?.takeIf { it.isNotBlank() }
                    val sensitive = if (parentSensitive) {
                        true
                    } else {
                        val isPwd = runCatching { node.isPassword }.getOrDefault(false)
                        if (isPwd) {
                            true
                        } else {
                            val combinedHint = listOfNotNull(desc, hint).joinToString(" ").ifBlank { null }
                            SafetyGate.isSensitiveNode(false, if (editable) text else null, combinedHint, viewId)
                        }
                    }

                    val interactive = clickable || editable || scrollable
                    val primaryText = text?.takeIf { it.isNotEmpty() }
                        ?: desc?.takeIf { it.isNotEmpty() }
                        ?: hint?.takeIf { it.isNotEmpty() }

                    // Codex pruning rule #1: drop non-interactive static child text already subsumed
                    // by an interactive parent's label/contentDescription!
                    val isRedundantChildText = !interactive && !sensitive &&
                        !primaryText.isNullOrEmpty() &&
                        !ancestorInteractiveText.isNullOrEmpty() &&
                        ancestorInteractiveText.contains(primaryText)

                    var nextIndent = indentLevel
                    var nextAncestorText = ancestorInteractiveText

                    if (visible && !isRedundantChildText && (interactive || !primaryText.isNullOrEmpty())) {
                        rect.setEmpty()
                        runCatching { node.getBoundsInScreen(rect) }
                        val onScreen = !rect.isEmpty &&
                            rect.right > 0 &&
                            rect.bottom > 0 &&
                            rect.left < sw &&
                            rect.top < sh
                        if (onScreen) {
                            val checked = runCatching {
                                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.BAKLAVA) {
                                    node.checked == AccessibilityNodeInfo.CHECKED_STATE_TRUE
                                } else {
                                    @Suppress("DEPRECATION")
                                    node.isChecked
                                }
                            }.getOrDefault(false)
                            val selected = runCatching { node.isSelected }.getOrDefault(false)
                            val focused = runCatching { node.isFocused }.getOrDefault(false)
                            val enabled = runCatching { node.isEnabled }.getOrDefault(true)
                            val rawClass = runCatching { node.className?.toString() }.getOrNull()
                            val shortRole = normalizeShortRole(rawClass, clickable, editable, scrollable)
                            val nodeId = "$idPrefix$emittedCount"
                            val cx = (rect.left + rect.right) / 2f
                            val cy = (rect.top + rect.bottom) / 2f

                            val states = ArrayList<String>(4)
                            if (focused) states.add("focused")
                            if (editable) states.add("settable")
                            if (selected) states.add("selected")
                            if (checked) states.add("checked")
                            if (scrollable && shortRole != "list") states.add("scroll")
                            if (!enabled && interactive) states.add("disabled")

                            val displayLabel = if (sensitive) {
                                "[REDACTED_BY_SAFETY_GATE]"
                            } else {
                                buildString {
                                    if (!text.isNullOrEmpty()) append(text.replace('\n', ' ').take(100))
                                    if (!desc.isNullOrEmpty() && desc != text) {
                                        if (isNotEmpty()) append(" | ")
                                        append(desc.replace('\n', ' ').take(80))
                                    }
                                    if (isEmpty() && !hint.isNullOrEmpty()) {
                                        append("hint:").append(hint.replace('\n', ' ').take(60))
                                    }
                                }
                            }

                            val line = buildString {
                                repeat(indentLevel.coerceAtMost(4)) { append("  ") }
                                append(nodeId).append(' ').append(shortRole)
                                if (states.isNotEmpty()) {
                                    append(" (").append(states.joinToString(",")).append(')')
                                }
                                if (displayLabel.isNotEmpty()) {
                                    append(" \"").append(displayLabel.replace("\"", "'")).append('"')
                                } else if (!shortViewId.isNullOrEmpty()) {
                                    append(" #").append(shortViewId.take(36))
                                }
                                if (!sensitive && (clickable || editable || primaryText == null)) {
                                    append(" [").append(cx.toInt()).append(',').append(cy.toInt()).append(']')
                                }
                            }
                            compactLines.add(line)

                            if (!sensitive) {
                                val cachedLabel = primaryText ?: (shortViewId ?: "元素")
                                lastScreenNodes[nodeId] = CachedScreenNode(
                                    id = nodeId,
                                    label = cachedLabel.take(40),
                                    cx = cx,
                                    cy = cy,
                                    editable = editable,
                                    sensitive = false,
                                    packageName = pkg,
                                    bounds = Rect(rect),
                                    clickable = clickable,
                                    scrollable = scrollable,
                                    viewId = shortViewId,
                                    displayId = displayId,
                                    capturedAtMs = nowMs
                                )
                            }

                            if (elements != null) {
                                val item = JSONObject()
                                    .put("id", nodeId)
                                    .put("class", rawClass?.substringAfterLast('.') ?: "View")
                                    .put("clickable", clickable)
                                    .put("editable", editable)
                                    .put("sensitive", sensitive)
                                if (scrollable) item.put("scrollable", true)
                                if (checked) item.put("checked", true)
                                if (focused) item.put("focused", true)
                                if (sensitive) {
                                    item.put("text", "[REDACTED_BY_SAFETY_GATE]")
                                } else {
                                    item.put("bounds", JSONArray().put(rect.left).put(rect.top).put(rect.right).put(rect.bottom))
                                    item.put("center", JSONArray().put(cx.toInt()).put(cy.toInt()))
                                    if (!text.isNullOrEmpty()) item.put("text", text.take(160))
                                    if (!desc.isNullOrEmpty()) item.put("desc", desc.take(160))
                                }
                                if (!shortViewId.isNullOrEmpty()) item.put("viewId", shortViewId)
                                elements.put(item)
                            }

                            emittedCount++
                            nextIndent = (indentLevel + 1).coerceAtMost(4)
                            if (interactive && !displayLabel.isEmpty()) {
                                nextAncestorText = displayLabel
                            }
                        }
                    }

                    val childCount = runCatching { node.childCount }.getOrDefault(0)
                    for (i in 0 until childCount) {
                        if (emittedCount >= safeMax || visited >= 1400) break
                        val child = runCatching { node.getChild(i) }.getOrNull() ?: continue
                        try {
                            walk(child, depth + 1, nextIndent, sensitive, nextAncestorText)
                        } finally {
                            recycleCompat(child)
                        }
                    }
                }
                walk(root, 0, 0, false, null)
            }

            val rootClass = runCatching { root?.className?.toString().orEmpty() }.getOrDefault("")
            val isCanvasBlindSpot = emittedCount <= 2 &&
                (rootClass.contains("Flutter", ignoreCase = true) ||
                    rootClass.contains("SurfaceView", ignoreCase = true) ||
                    rootClass.contains("WebView", ignoreCase = true) ||
                    emittedCount == 0)

            val appLabel = resolveAppLabel(pkg) ?: pkg
            val dispTag = if (displayId == Display.DEFAULT_DISPLAY) "main" else "virtual#$displayId"
            val headerLine = "pkg: $pkg ($appLabel) display=$dispTag(${sw}x${sh}) nodes=$emittedCount"

            // Codex-style incremental AX tree diffing: when the same app & display are observed
            // again and <55% of lines changed, emit ONLY the diff to cut prompt tokens dramatically!
            val prevSnap = lastTreeSnapshotByDisplay[displayId]
            val canDiff = !disableDiff &&
                format != "json" &&
                prevSnap != null &&
                prevSnap.packageName == pkg &&
                (nowMs - prevSnap.capturedAtMs) < 45_000L &&
                prevSnap.lines.isNotEmpty()

            lastTreeSnapshotByDisplay[displayId] = TreeSnapshot(pkg, compactLines, nowMs)

            var usedDiff = false
            var unchanged = false
            val renderedTree = if (canDiff) {
                val prevNormalized = prevSnap!!.lines.map { stripNodeIdPrefix(it) }
                val currNormalized = compactLines.map { stripNodeIdPrefix(it) }
                if (prevNormalized == currNormalized) {
                    usedDiff = true
                    unchanged = true
                    "$headerLine\n(UI unchanged; existing nodeIds remain valid)"
                } else {
                    val prevSet = prevNormalized.toHashSet()
                    val currSet = currNormalized.toHashSet()
                    val removed = prevSnap.lines.filterIndexed { idx, _ -> !currSet.contains(prevNormalized[idx]) }
                    val added = compactLines.filterIndexed { idx, _ -> !prevSet.contains(currNormalized[idx]) }
                    val totalDelta = removed.size + added.size
                    if (totalDelta > 0 && totalDelta < (compactLines.size * 0.55f).toInt().coerceAtLeast(6)) {
                        usedDiff = true
                        buildString {
                            append(headerLine).append(" [diff]\n")
                            for (r in removed.take(20)) append("- ").append(r.trimStart()).append('\n')
                            for (a in added) append("+ ").append(a).append('\n')
                        }.trimEnd()
                    } else {
                        buildString {
                            append(headerLine).append('\n')
                            for (l in compactLines) append(l).append('\n')
                        }.trimEnd()
                    }
                }
            } else {
                buildString {
                    append(headerLine).append('\n')
                    for (l in compactLines) append(l).append('\n')
                }.trimEnd()
            }

            return JSONObject()
                .put("ok", true)
                .put("package", pkg)
                .put("appLabel", appLabel)
                .put("display", if (displayId == Display.DEFAULT_DISPLAY) "main" else "virtual")
                .put("displayId", displayId)
                .put("nodeCount", emittedCount)
                .put("diff", usedDiff)
                .apply { if (unchanged) put("unchanged", true) }
                .put("screen", JSONObject()
                    .put("width", sw)
                    .put("height", sh)
                    .put("density", resources.displayMetrics.density.toDouble()))
                .put("tree", renderedTree)
                .apply {
                    if (elements != null) put("elements", elements)
                    if (isCanvasBlindSpot) {
                        put("canvasBlindSpot", true)
                        put("recommendedTool", "phone_screenshot")
                    }
                }
        } finally {
            recycleCompat(root)
        }
    }

    private fun stripNodeIdPrefix(line: String): String {
        val trimmed = line.trimStart()
        val sp = trimmed.indexOf(' ')
        return if (sp > 0) trimmed.substring(sp + 1) else trimmed
    }

    /**
     * Captures a compact JPEG screenshot via Android 11+ `AccessibilityService.takeScreenshot`,
     * cleanly hiding GrassBag's own HUD & Edge Beam during capture.
     */
    fun captureScreenshotBase64(
        maxWidth: Int = 720,
        quality: Int = 68,
        displayId: Int = Display.DEFAULT_DISPLAY
    ): JSONObject {
        if (displayId != Display.DEFAULT_DISPLAY) {
            if (displayId != VirtualDisplayController.activeDisplayId()) {
                return VirtualDisplayController.inactiveError()
            }
            val vPkg = currentForegroundPackage(displayId)
            val blockedMultiWin = findBlockedVisibleWindowPackage(ignoreSelf = true, displayId = displayId)
            if (SafetyGate.isPackageBlocked(vPkg) || blockedMultiWin != null) {
                return JSONObject()
                    .put("ok", false)
                    .put("blocked", true)
                    .put("reason", "blocked_sensitive_package")
                    .apply { if (blockedMultiWin != null) put("blockedPackage", blockedMultiWin) }
            }
            return VirtualDisplayController.captureScreenshotBase64(maxWidth, quality, expectedDisplayId = displayId)
        }
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
            return JSONObject()
                .put("ok", false)
                .put("reason", "screenshot_requires_android_11")
                .put("hint", "截屏需要 Android 11 及以上，请改用 phone_screen 读取无障碍界面树。")
        }
        val pkg = currentForegroundPackage(displayId)
        val blockedMultiWin = findBlockedVisibleWindowPackage(ignoreSelf = true, displayId = displayId)
        if (SafetyGate.isPackageBlocked(pkg) || (displayId == Display.DEFAULT_DISPLAY && pkg == "dev.grassbag.grassbag") || blockedMultiWin != null) {
            return JSONObject()
                .put("ok", false)
                .put("blocked", true)
                .put("reason", "blocked_sensitive_package")
                .apply { if (blockedMultiWin != null) put("blockedPackage", blockedMultiWin) }
        }
        // Respect Android's 1000ms AccessibilityService.takeScreenshot cooldown gracefully instead of failing with code 3
        val elapsedSinceLast = android.os.SystemClock.elapsedRealtime() - lastMainScreenshotAtMs
        if (lastMainScreenshotAtMs > 0L && elapsedSinceLast in 0L..1020L) {
            runCatching { Thread.sleep(1030L - elapsedSinceLast) }
        }
        val overlay = PhoneOverlayController.getInstance(applicationContext)
        val hidVisibleOverlay = if (displayId == Display.DEFAULT_DISPLAY) overlay.hideForCapture(true) else false
        val overlayRestored = AtomicBoolean(false)
        fun restoreOverlayOnce() {
            if (displayId == Display.DEFAULT_DISPLAY && overlayRestored.compareAndSet(false, true)) {
                overlay.hideForCapture(false)
            }
        }
        var captureSucceeded = false
        try {
            if (screenshotExecutor.isShutdown) {
                return JSONObject().put("ok", false).put("reason", "service_shutting_down")
            }
            if (hidVisibleOverlay) {
                runCatching { Thread.sleep(36L) }
            }
            val latch = CountDownLatch(1)
            val resultRef = AtomicReference<JSONObject?>()
            val submitted = runCatching {
                takeScreenshot(
                    displayId,
                    screenshotExecutor,
                    object : TakeScreenshotCallback {
                        override fun onSuccess(screenshot: ScreenshotResult) {
                            // Frame buffer is already latched by SurfaceFlinger — restore overlay immediately
                            // before CPU bitmap copy/scale/JPEG encoding to eliminate visible HUD flicker!
                            restoreOverlayOnce()
                            try {
                                val hw = Bitmap.wrapHardwareBuffer(screenshot.hardwareBuffer, screenshot.colorSpace)
                                if (hw == null) {
                                    resultRef.set(JSONObject().put("ok", false).put("reason", "bitmap_wrap_failed"))
                                } else {
                                    val soft = try {
                                        runCatching { hw.copy(Bitmap.Config.RGB_565, false) }.getOrNull()
                                            ?: runCatching { hw.copy(Bitmap.Config.ARGB_8888, false) }.getOrNull()
                                    } finally {
                                        hw.recycle()
                                    }
                                if (soft == null) {
                                    resultRef.set(JSONObject().put("ok", false).put("reason", "bitmap_copy_failed"))
                                } else {
                                    var scaled: Bitmap? = null
                                    try {
                                        scaled = if (soft.width > maxWidth && maxWidth > 120) {
                                            val targetH = (soft.height.toFloat() * maxWidth / soft.width).toInt().coerceAtLeast(1)
                                            soft.scale(maxWidth, targetH)
                                        } else {
                                            soft
                                        }
                                        val baos = ExposedByteArrayOutputStream(65536)
                                        val w = scaled.width
                                        val h = scaled.height
                                        scaled.compress(Bitmap.CompressFormat.JPEG, quality.coerceIn(30, 90), baos)
                                        val b64 = Base64.encodeToString(baos.rawBuffer(), 0, baos.size(), Base64.NO_WRAP)
                                        resultRef.set(
                                            JSONObject()
                                                .put("ok", true)
                                                .put("package", pkg ?: "unknown")
                                                .put("appLabel", resolveAppLabel(pkg) ?: (pkg ?: "unknown"))
                                                .put("mimeType", "image/jpeg")
                                                .put("width", w)
                                                .put("height", h)
                                                .put("base64", b64)
                                        )
                                    } finally {
                                        if (scaled != null && scaled !== soft && !scaled.isRecycled) {
                                            scaled.recycle()
                                        }
                                        if (!soft.isRecycled) {
                                            soft.recycle()
                                        }
                                    }
                                }
                            }
                        } catch (t: Throwable) {
                            resultRef.set(JSONObject().put("ok", false).put("reason", "screenshot_encode_error:${t.message}"))
                        } finally {
                            runCatching { screenshot.hardwareBuffer.close() }
                            latch.countDown()
                        }
                    }

                    override fun onFailure(errorCode: Int) {
                        restoreOverlayOnce()
                        resultRef.set(JSONObject().put("ok", false).put("reason", "screenshot_failed_code_$errorCode"))
                        latch.countDown()
                    }
                }
            )
            true
            }.getOrDefault(false)
            if (!submitted) {
                return JSONObject().put("ok", false).put("reason", "screenshot_submit_failed")
            }
            val done = runCatching { latch.await(4500L, TimeUnit.MILLISECONDS) }.getOrDefault(false)
            val result = resultRef.get() ?: JSONObject().put("ok", false).put("reason", if (!done) "screenshot_timeout" else "screenshot_failed")
            captureSucceeded = result.optBoolean("ok", false)
            if (captureSucceeded && displayId == Display.DEFAULT_DISPLAY) {
                lastMainScreenshotAtMs = android.os.SystemClock.elapsedRealtime()
            }
            return result
        } finally {
            restoreOverlayOnce()
            if (captureSucceeded && displayId == Display.DEFAULT_DISPLAY) {
                overlay.showScreenshotPulse()
            }
        }
    }

    fun executeTapGesture(
        x: Float,
        y: Float,
        durationMs: Long = 35L,
        targetLabel: String? = null,
        displayId: Int = Display.DEFAULT_DISPLAY,
        virtualFrame: VirtualDisplayController.FrameTicket? = null,
        canWriteMain: (() -> Boolean)? = null
    ): JSONObject {
        val (cx, cy) = clampPoint(x, y, displayId)
        val clampedDur = durationMs.coerceIn(28L, 1800L)
        if (displayId == Display.DEFAULT_DISPLAY) {
            val overlay = PhoneOverlayController.getInstance(applicationContext)
            overlay.showTapFx(cx, cy, label = targetLabel, isLongPress = clampedDur >= 350L, durationMs = clampedDur)
        }
        val path = Path().apply { moveTo(cx, cy) }
        val stroke = GestureDescription.StrokeDescription(path, 0L, clampedDur)
        val builder = GestureDescription.Builder().addStroke(stroke)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R && displayId != Display.DEFAULT_DISPLAY) {
            builder.setDisplayId(displayId)
        }
        val gesture = builder.build()
        return dispatchSafeGesture(gesture, clampedDur + 1500L, cx, cy, displayId, virtualFrame, canWriteMain)
            .put("x", cx).put("y", cy)
    }

    fun executeSwipeGesture(
        x1: Float,
        y1: Float,
        x2: Float,
        y2: Float,
        durationMs: Long = 240L,
        displayId: Int = Display.DEFAULT_DISPLAY,
        virtualFrame: VirtualDisplayController.FrameTicket? = null,
        canWriteMain: (() -> Boolean)? = null
    ): JSONObject {
        val (cx1, cy1) = clampPoint(x1, y1, displayId)
        val (cx2, cy2) = clampPoint(x2, y2, displayId)
        val dur = durationMs.coerceIn(80L, 2000L)
        if (displayId == Display.DEFAULT_DISPLAY) {
            val overlay = PhoneOverlayController.getInstance(applicationContext)
            overlay.showSwipeFx(cx1, cy1, cx2, cy2, durationMs = dur)
        }
        val path = Path().apply {
            moveTo(cx1, cy1)
            lineTo(cx2, cy2)
        }
        val stroke = GestureDescription.StrokeDescription(path, 0L, dur)
        val builder = GestureDescription.Builder().addStroke(stroke)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R && displayId != Display.DEFAULT_DISPLAY) {
            builder.setDisplayId(displayId)
        }
        val gesture = builder.build()
        return dispatchSafeGesture(
            gesture,
            dur + 1500L,
            cx1,
            cy1,
            displayId,
            virtualFrame,
            canWriteMain,
            endX = cx2,
            endY = cy2
        ).put("x1", cx1).put("y1", cy1).put("x2", cx2).put("y2", cy2)
    }

    /**
     * Semantic viewport/container scroll (Codex `scroll(target, direction, pages)` equivalent).
     * Computes clean swipe vectors scoped to the target node's bounds or full display viewport.
     */
    fun computeScrollVectors(
        direction: String,
        pages: Double = 0.75,
        nodeId: String? = null,
        displayId: Int = Display.DEFAULT_DISPLAY
    ): FloatArray {
        val (sw, sh) = displaySizeFor(displayId)
        val cached = nodeId?.takeIf { it.isNotBlank() }?.let { lastScreenNodes[it] }
        val b = if (cached != null && !cached.bounds.isEmpty && cached.displayId == displayId) {
            cached.bounds
        } else {
            Rect(0, 0, sw, sh)
        }
        val bw = b.width().coerceAtLeast(sw / 3).toFloat()
        val bh = b.height().coerceAtLeast(sh / 3).toFloat()
        val cx = (b.left + b.right) / 2f
        val cy = (b.top + b.bottom) / 2f
        val frac = pages.coerceIn(0.25, 2.5).toFloat().coerceAtMost(1.0f)
        val spanY = (bh * 0.62f * frac).coerceIn(120f, sh * 0.72f)
        val spanX = (bw * 0.66f * frac).coerceIn(120f, sw * 0.76f)
        return when (direction.lowercase()) {
            // "down" scrolls content down (finger drags upward)
            "down", "d" -> floatArrayOf(cx, (cy + spanY * 0.5f).coerceIn(80f, sh - 80f), cx, (cy - spanY * 0.5f).coerceIn(80f, sh - 80f))
            "up", "u" -> floatArrayOf(cx, (cy - spanY * 0.5f).coerceIn(80f, sh - 80f), cx, (cy + spanY * 0.5f).coerceIn(80f, sh - 80f))
            "right", "r" -> floatArrayOf((cx + spanX * 0.5f).coerceIn(60f, sw - 60f), cy, (cx - spanX * 0.5f).coerceIn(60f, sw - 60f), cy)
            "left", "l" -> floatArrayOf((cx - spanX * 0.5f).coerceIn(60f, sw - 60f), cy, (cx + spanX * 0.5f).coerceIn(60f, sw - 60f), cy)
            else -> floatArrayOf(cx, (cy + spanY * 0.5f).coerceIn(80f, sh - 80f), cx, (cy - spanY * 0.5f).coerceIn(80f, sh - 80f))
        }
    }

    /** Android chooses a gesture's recipient on DOWN, not at the edge of its bounding box. */
    internal fun permitsMainGesture(x: Float, y: Float): Boolean {
        if (!x.isFinite() || !y.isFinite() || current() !== this) return false
        val (cx, cy) = clampPoint(x, y)
        if (cx != x || cy != y || !PhoneOverlayController.getInstance(applicationContext).permitsMainGesture(cx, cy)) {
            return false
        }
        return runCatching {
            windowsForDisplay(Display.DEFAULT_DISPLAY)?.none { window ->
                if (window.type != AccessibilityWindowInfo.TYPE_INPUT_METHOD) return@none false
                val rect = Rect()
                window.getBoundsInScreen(rect)
                MainHudPauseGeneration.touchesSurface(cx, cy, rect.left, rect.top, rect.width(), rect.height(), 0)
            } == true
        }.getOrDefault(false)
    }

    private fun dispatchSafeGesture(
        gesture: GestureDescription,
        timeoutMs: Long,
        startX: Float,
        startY: Float,
        displayId: Int = Display.DEFAULT_DISPLAY,
        virtualFrame: VirtualDisplayController.FrameTicket? = null,
        canWriteMain: (() -> Boolean)? = null,
        endX: Float? = null,
        endY: Float? = null
    ): JSONObject {
        val overlay = PhoneOverlayController.getInstance(applicationContext)
        val mainScreen = displayId == Display.DEFAULT_DISPLAY
        var dodgedHud = false
        if (mainScreen) {
            overlay.setInjectingGesture(true)
            dodgedHud = overlay.beginGestureAvoidance(startX, startY, endX, endY)
            if (dodgedHud) {
                runCatching { Thread.sleep(24L) }
            }
        }
        try {
            val latch = CountDownLatch(1)
            val ok = AtomicBoolean(false)
            val cancelled = AtomicBoolean(false)
            fun submit() = dispatchGesture(
                gesture,
                object : GestureResultCallback() {
                    override fun onCompleted(gestureDescription: GestureDescription?) {
                        ok.set(true)
                        latch.countDown()
                    }
                    override fun onCancelled(gestureDescription: GestureDescription?) {
                        cancelled.set(true)
                        ok.set(false)
                        latch.countDown()
                    }
                },
                null
            )
            val dispatched = if (mainScreen) {
                if (!permitsMainGesture(startX, startY)) {
                    return JSONObject().put("ok", false).put("blocked", true)
                        .put("reason", "main_gesture_target_obscured")
                        .put("hint", "无法确认触点避开了悬浮窗、确认卡或键盘。请移开遮挡后重新读取界面。")
                }
                if (canWriteMain?.invoke() == false) return staleMainHudAction()
                submit()
            } else {
                val frame = virtualFrame?.takeIf { it.displayId == displayId }
                    ?: return VirtualDisplayController.inputFrameError(displayId)
                VirtualDisplayController.withDeferredInputFrame(frame, ::submit)
                    ?: return VirtualDisplayController.inputFrameError(displayId)
            }
            if (!dispatched) {
                return JSONObject().put("ok", false).put("reason", "gesture_dispatch_rejected")
            }
            val finished = latch.await(timeoutMs, TimeUnit.MILLISECONDS)
            val res = JSONObject().put("ok", ok.get())
            if (!ok.get()) {
                res.put("reason", if (!finished) "gesture_timeout" else if (cancelled.get()) "gesture_cancelled" else "gesture_failed")
            }
            return res
        } finally {
            if (mainScreen) {
                if (dodgedHud) {
                    overlay.endGestureAvoidance()
                }
                overlay.setInjectingGesture(false)
            }
        }
    }

    private fun staleMainHudAction(): JSONObject = JSONObject()
        .put("ok", false).put("blocked", true).put("reason", MainHudPauseGeneration.FENCED_TRANSPORT_ERROR)
        .put("hint", "暂停或急停前的主屏操作已失效。请重新读取主屏，再按当前画面选择动作。")

    fun executeSystemAction(
        action: String,
        displayId: Int = Display.DEFAULT_DISPLAY,
        canWriteMain: (() -> Boolean)? = null
    ): JSONObject {
        if (displayId != Display.DEFAULT_DISPLAY) {
            return VirtualDisplayController.injectSystemKey(action, expectedDisplayId = displayId)
        }
        val normAction = action.lowercase()
        val globalAction = when (normAction) {
            "back" -> GLOBAL_ACTION_BACK
            "home" -> GLOBAL_ACTION_HOME
            "recents" -> GLOBAL_ACTION_RECENTS
            "notifications" -> GLOBAL_ACTION_NOTIFICATIONS
            "quick_settings" -> GLOBAL_ACTION_QUICK_SETTINGS
            "lock_screen" -> if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) GLOBAL_ACTION_LOCK_SCREEN else -1
            else -> -1
        }
        if (globalAction == -1) {
            return JSONObject().put("ok", false).put("reason", "unsupported_key_action:$action")
        }
        if (canWriteMain?.invoke() == false) return staleMainHudAction()
        val ok = performGlobalAction(globalAction)
        return JSONObject().put("ok", ok).put("action", normAction)
    }

    private fun findEditableNodeMatching(root: AccessibilityNodeInfo, target: CachedScreenNode): AccessibilityNodeInfo? {
        val rect = Rect()
        var best: AccessibilityNodeInfo? = null
        var bestDist = Float.MAX_VALUE
        var visited = 0
        fun walk(node: AccessibilityNodeInfo?, depth: Int) {
            if (node == null || depth > 42 || visited >= 1200) return
            if (!runCatching { node.isVisibleToUser }.getOrDefault(true)) return
            visited++
            val editable = runCatching { node.isEditable }.getOrDefault(false)
            if (editable) {
                rect.setEmpty()
                runCatching { node.getBoundsInScreen(rect) }
                if (!rect.isEmpty) {
                    val cx = (rect.left + rect.right) / 2f
                    val cy = (rect.top + rect.bottom) / 2f
                    val d = kotlin.math.hypot((cx - target.cx).toDouble(), (cy - target.cy).toDouble()).toFloat()
                    val vidMatch = !target.viewId.isNullOrBlank() &&
                        runCatching { node.viewIdResourceName?.substringAfterLast('/') }.getOrNull() == target.viewId
                    val score = if (vidMatch) d * 0.25f else d
                    if (score < bestDist && d < 160f) {
                        if (best != null && best !== root) recycleCompat(best)
                        best = copyNodeCompat(node)
                        bestDist = score
                    }
                }
            }
            val count = runCatching { node.childCount }.getOrDefault(0)
            for (i in 0 until count) {
                val child = runCatching { node.getChild(i) }.getOrNull() ?: continue
                try {
                    walk(child, depth + 1)
                } finally {
                    recycleCompat(child)
                }
            }
        }
        walk(root, 0)
        return best
    }

    fun inspectFocusedInput(displayId: Int = Display.DEFAULT_DISPLAY, nodeId: String? = null): Triple<Boolean, Boolean, String?> {
        val root = findActiveAppRoot(retries = 2, displayId = displayId) ?: return Triple(false, false, null)
        val cached = nodeId?.takeIf { it.isNotBlank() }?.let { lastScreenNodes[it] }
        val targetNode = (if (cached != null) findEditableNodeMatching(root, cached) else null)
            ?: root.findFocus(AccessibilityNodeInfo.FOCUS_INPUT)
        try {
            if (targetNode == null) return Triple(false, false, null)
            val editable = runCatching { targetNode.isEditable }.getOrDefault(false)
            val sensitive = isNodeOrAncestorsSensitive(targetNode)
            val label = runCatching { nodeHintCompat(targetNode) ?: targetNode.contentDescription?.toString() }.getOrNull()
            return Triple(editable, sensitive, label)
        } finally {
            if (targetNode != null && targetNode !== root) recycleCompat(targetNode)
            recycleCompat(root)
        }
    }

    fun executeType(
        text: String,
        submit: Boolean = false,
        nodeId: String? = null,
        displayId: Int = Display.DEFAULT_DISPLAY,
        virtualFrame: VirtualDisplayController.FrameTicket? = null,
        canWriteMain: (() -> Boolean)? = null
    ): JSONObject {
        val frame = if (displayId == Display.DEFAULT_DISPLAY) null else {
            val current = VirtualDisplayController.inputFrameTicket(displayId)
                ?: return VirtualDisplayController.inputFrameError(displayId)
            if (virtualFrame != null && (virtualFrame != current || !VirtualDisplayController.isDeferredInputCurrent(virtualFrame))) {
                return VirtualDisplayController.inputFrameError(displayId)
            }
            virtualFrame ?: current
        }
        val mainFenceRejected = AtomicBoolean(false)
        fun onFrame(action: () -> Boolean): Boolean? {
            if (frame != null) return VirtualDisplayController.withDeferredInputFrame(frame, action)
            if (displayId == Display.DEFAULT_DISPLAY && canWriteMain?.invoke() == false) {
                mainFenceRejected.set(true)
                return null
            }
            return action()
        }
        fun inputChangedError() = if (mainFenceRejected.get()) staleMainHudAction()
            else VirtualDisplayController.inputFrameError(displayId)
        val root = findActiveAppRoot(retries = 3, displayId = displayId)
            ?: return JSONObject().put("ok", false).put("reason", "active_window_unavailable")
        val cached = nodeId?.takeIf { it.isNotBlank() }?.let { lastScreenNodes[it] }
        var focused = (if (cached != null) findEditableNodeMatching(root, cached) else null)
            ?: root.findFocus(AccessibilityNodeInfo.FOCUS_INPUT)
        try {
            if (focused == null || !focused.isEditable) {
                return JSONObject().put("ok", false).put("reason", "no_editable_field_focused")
                    .put("hint", "当前没有聚焦的输入框，请先传入输入框 nodeId 或先点击目标输入框后再输入。")
            }
            if (isNodeOrAncestorsSensitive(focused)) {
                return JSONObject().put("ok", false).put("blocked", true).put("reason", "blocked_sensitive_input_field")
            }
            if (!runCatching { focused.isFocused }.getOrDefault(false)) {
                runCatching { onFrame { focused.performAction(AccessibilityNodeInfo.ACTION_FOCUS) } }
            }
            val args = Bundle().apply {
                putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, text)
            }
            var ok = onFrame { focused.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args) }
                ?: return inputChangedError()
            if (!ok && text.isNotEmpty()) {
                val clipSet = AtomicBoolean(false)
                val previousClip = AtomicReference<ClipData?>(null)
                val clipLatch = CountDownLatch(1)
                val guardedMainClipboard = canWriteMain != null && displayId == Display.DEFAULT_DISPLAY
                // Retire queued writes even while the virtual frame is still valid. A write
                // already admitted into the OS cannot be recalled here.
                val pendingClipboard = if (guardedMainClipboard || frame != null) AtomicBoolean(true) else null
                val clipDeadlineMs = if (pendingClipboard != null) android.os.SystemClock.elapsedRealtime() + 1500L else 0L
                val privateClipLabel = if (guardedMainClipboard)
                    "grassbag_input_" + java.util.UUID.randomUUID().toString() else "grassbag_input"
                fun restoreOwnedClipboard() {
                    mainHandler.postDelayed({
                        runCatching {
                            val cm = getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager ?: return@runCatching
                            val curLabel = cm.primaryClipDescription?.label?.toString()
                            val prev = previousClip.get()
                            if (curLabel == privateClipLabel && prev != null) cm.setPrimaryClip(prev)
                        }
                    }, 350L)
                }
                mainHandler.post {
                    runCatching {
                        if (frame != null && (pendingClipboard?.get() != true ||
                                android.os.SystemClock.elapsedRealtime() >= clipDeadlineMs)
                        ) return@runCatching
                        val cm = getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                        if (cm != null) {
                            val prev = runCatching { cm.primaryClip }.getOrNull()
                            onFrame {
                                if (pendingClipboard != null &&
                                    (android.os.SystemClock.elapsedRealtime() >= clipDeadlineMs ||
                                        !pendingClipboard.compareAndSet(true, false))
                                ) return@onFrame false
                                // The virtual write may expire while acquiring its claim.
                                if (frame != null && android.os.SystemClock.elapsedRealtime() >= clipDeadlineMs) {
                                    return@onFrame false
                                }
                                previousClip.set(prev)
                                cm.setPrimaryClip(ClipData.newPlainText(privateClipLabel, text))
                                clipSet.set(true)
                                true
                            }
                        }
                    }
                    // If a guarded main operation timed out during the system clipboard write,
                    // restore the prior clip even though the daemon may no longer reach paste.
                    if (guardedMainClipboard && clipSet.get()) restoreOwnedClipboard()
                    clipLatch.countDown()
                }
                val clipReady = runCatching { clipLatch.await(1500, TimeUnit.MILLISECONDS) }.getOrDefault(false)
                if (!clipReady) pendingClipboard?.set(false)
                if (clipReady && clipSet.get()) {
                    ok = runCatching { onFrame { focused.performAction(AccessibilityNodeInfo.ACTION_PASTE) } == true }
                        .getOrDefault(false)
                    // Keep existing restore scheduling for other callers / virtual screen.
                    if (!guardedMainClipboard) restoreOwnedClipboard()
                }
            }
            if (mainFenceRejected.get()) return staleMainHudAction()
            var submitted = false
            if (ok && submit) {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    runCatching { Thread.sleep(60L) }
                    runCatching { focused.refresh() }
                    submitted = runCatching {
                        onFrame { focused.performAction(AccessibilityNodeInfo.AccessibilityAction.ACTION_IME_ENTER.id) } == true
                    }.getOrDefault(false)
                }
                if (!submitted && displayId != Display.DEFAULT_DISPLAY) {
                    submitted = VirtualDisplayController.injectSystemKey(
                        "enter", expectedDisplayId = displayId, expectedFrame = frame
                    ).optBoolean("ok", false)
                }
            }
            // SET_TEXT may have completed before the user paused. Never imply it did not;
            // expose the suppressed follow-up Enter rather than retrying the entire input.
            return JSONObject().put("ok", ok).put("length", text.length).put("submitted", submitted)
                .apply {
                    if (mainFenceRejected.get()) {
                        put("submitSkippedByPauseOrStop", true)
                        if (ok && submit && !submitted) {
                            put("hint", "文字已输入，但暂停或急停阻止了后续提交。请先检查当前输入框，不要重复输入。")
                        }
                    }
                }
        } finally {
            if (focused != null && focused !== root) recycleCompat(focused)
            recycleCompat(root)
        }
    }

    companion object {
        @Volatile
        private var activeInstance: GrassBagAccessibilityService? = null

        private val serviceConnected = AtomicBoolean(false)

        @Volatile
        var lastForegroundPackage: String? = null
            private set

        private val stateListeners = CopyOnWriteArraySet<(Boolean) -> Unit>()

        fun addStateListener(listener: (Boolean) -> Unit) {
            stateListeners.add(listener)
        }

        fun removeStateListener(listener: (Boolean) -> Unit) {
            stateListeners.remove(listener)
        }

        private fun notifyStateChanged(connected: Boolean) {
            for (l in stateListeners) {
                runCatching { l(connected) }
            }
        }

        fun current(): GrassBagAccessibilityService? = activeInstance
        fun isRunning(): Boolean = activeInstance != null && serviceConnected.get()

        fun isSystemServiceActive(ctx: Context): Boolean = runCatching {
            val am = ctx.getSystemService(Context.ACCESSIBILITY_SERVICE) as? AccessibilityManager
                ?: return@runCatching false
            am.getEnabledAccessibilityServiceList(AccessibilityServiceInfo.FEEDBACK_ALL_MASK).any { info ->
                val si = info.resolveInfo?.serviceInfo
                si != null && si.packageName == ctx.packageName &&
                    (si.name == GrassBagAccessibilityService::class.java.name ||
                        si.name.endsWith(".${GrassBagAccessibilityService::class.java.simpleName}"))
            }
        }.getOrDefault(false)

        fun isSettingEnabled(ctx: Context, precheckedSystemBound: Boolean? = null): Boolean {
            if (precheckedSystemBound ?: isSystemServiceActive(ctx)) return true
            val masterOn = runCatching {
                Settings.Secure.getInt(ctx.contentResolver, Settings.Secure.ACCESSIBILITY_ENABLED, 0) == 1
            }.getOrDefault(false)
            if (!masterOn) return false
            val expectedComp = ComponentName(ctx.packageName, GrassBagAccessibilityService::class.java.name)
            val flattened = expectedComp.flattenToString()
            val shortFlattened = expectedComp.flattenToShortString()
            return runCatching {
                val enabled = Settings.Secure.getString(
                    ctx.contentResolver,
                    Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES
                ) ?: return@runCatching false
                enabled.split(':').any { entry ->
                    val trimmed = entry.trim()
                    trimmed.equals(flattened, ignoreCase = true) ||
                        trimmed.equals(shortFlattened, ignoreCase = true) ||
                        (trimmed.startsWith("${ctx.packageName}/") &&
                            trimmed.endsWith(GrassBagAccessibilityService::class.java.simpleName))
                }
            }.getOrDefault(false)
        }
    }
}
