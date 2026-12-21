package dev.grassbag.grassbag

import android.content.ComponentCallbacks2
import android.content.Context
import android.content.Intent
import android.content.res.Configuration
import android.graphics.Color
import android.graphics.drawable.ColorDrawable
import android.hardware.display.DisplayManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.view.Display
import android.view.Surface
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import android.view.ViewGroup
import android.view.ViewTreeObserver
import android.view.WindowManager
import androidx.core.graphics.drawable.toDrawable
import androidx.core.graphics.toColorInt
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsControllerCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.android.FlutterSurfaceView
import io.flutter.embedding.engine.FlutterEngine
import java.lang.ref.WeakReference
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.abs

class MainActivity : FlutterActivity() {
    private val mainHandler = Handler(Looper.getMainLooper())
    private var bridgePlugin: GrassBagBridgePlugin? = null
    private var displayListener: DisplayManager.DisplayListener? = null
    private var surfaceRedrawGuard: BoundedSurfaceRedrawCallback? = null
    private var finishingDuplicateLaunch = false
    @Volatile
    private var flutterUiReady = false
    @Volatile
    private var lastForegroundTransitionAtMs = 0L

    private val applyRefreshRateRunnable = Runnable {
        if (LaunchLifecyclePolicy.shouldApplyDisplayRefreshRate(
                isResumed = resumedActivityRef.get() === this,
                isFinishing = isFinishing || finishingDuplicateLaunch,
                isDestroyed = isDestroyed,
                hasWindowFocus = hasWindowFocus(),
                flutterUiReady = flutterUiReady
            )
        ) {
            applyBestDisplayRefreshRate()
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        // Guard against OEM PackageInstaller / launcher duplicate root-task launches
        // (`!isTaskRoot` + launcher intent / `FLAG_ACTIVITY_BROUGHT_TO_FRONT`) so tapping
        // the desktop icon immediately reveals the live task instead of spawning a dead shell
        // or clobbering the live Activity's GrassBagBridgePlugin singleton reference.
        if (LaunchLifecyclePolicy.shouldFinishDuplicateLauncherInstance(
                isTaskRoot = isTaskRoot,
                action = intent?.action,
                hasLauncherCategory = intent?.hasCategory(Intent.CATEGORY_LAUNCHER) == true,
                flags = intent?.flags ?: 0
            )
        ) {
            finishingDuplicateLaunch = true
            super.onCreate(savedInstanceState)
            clearFlutterDelegateUnboundedPreDraw()
            finish()
            return
        }

        lastForegroundTransitionAtMs = SystemClock.elapsedRealtime()
        // Eagerly pre-warm Keystore, RuntimeController & local Ubuntu/DSH engine OFF the UI thread
        // before Flutter initializes its engine & first frame (zero main-thread jank!).
        RuntimeController.prewarmInBackground(applicationContext)
        super.onCreate(savedInstanceState)
        // Immediately strip FlutterActivity's unbounded OnPreDrawListener (`return isFlutterUiDisplayed;`)
        // and NEVER register a blocking OnPreDrawListener of our own. LaunchTheme +
        // applySavedLaunchSurfaceTheme() already paint the exact theme-matched surface on draw 0,
        // so letting ViewRootImpl finish draw 0 immediately guarantees Android 13-16 BLASTSyncEngine
        // and OEM Shell Transitions (ColorOS / OxygenOS / HyperOS) NEVER stall in DRAW_PENDING on
        // launcher icon tap!
        clearFlutterDelegateUnboundedPreDraw()

        WindowCompat.setDecorFitsSystemWindows(window, false)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            window.attributes = window.attributes.apply {
                layoutInDisplayCutoutMode =
                    WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS
            }
        } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            window.attributes = window.attributes.apply {
                layoutInDisplayCutoutMode =
                    WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
            }
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            window.isNavigationBarContrastEnforced = false
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.VANILLA_ICE_CREAM) {
                @Suppress("DEPRECATION")
                window.isStatusBarContrastEnforced = false
            }
        }
        applySavedLaunchSurfaceTheme()
        ensureFlutterViewVisible()
        registerDisplayRefreshListener()
    }

    override fun onFlutterSurfaceViewCreated(flutterSurfaceView: FlutterSurfaceView) {
        super.onFlutterSurfaceViewCreated(flutterSurfaceView)
        if (finishingDuplicateLaunch) return
        installBoundedSurfaceRedrawGuard(flutterSurfaceView)
    }

    /**
     * Wraps Flutter 3.41's `SurfaceHolderCallbackCompat` so `surfaceRedrawNeededAsync(holder, finishDrawing)`
     * can NEVER hang Android 14-16 `ViewRootImpl` / `BLASTSyncEngine` / ColorOS `RemoteTransition`
     * indefinitely when `flutterRenderer` is momentarily null, `surfaceDestroyed` fires mid-sync,
     * or a warm reopen frame is delayed.
     */
    private fun installBoundedSurfaceRedrawGuard(flutterSurfaceView: FlutterSurfaceView) {
        runCatching {
            val compatField = FlutterSurfaceView::class.java
                .getDeclaredField("surfaceHolderCallbackCompat")
                .apply { isAccessible = true }
            val original = compatField.get(flutterSurfaceView) as? SurfaceHolder.Callback2 ?: return
            if (original is BoundedSurfaceRedrawCallback) return
            val holder = flutterSurfaceView.holder ?: return
            val wrapped = BoundedSurfaceRedrawCallback(
                delegate = original,
                scheduleTimeout = { delayMs, task -> mainHandler.postDelayed(task, delayMs) },
                cancelTimeout = { task -> mainHandler.removeCallbacks(task) }
            )
            holder.removeCallback(original)
            holder.addCallback(wrapped)
            surfaceRedrawGuard?.flushPendingRedrawSync()
            surfaceRedrawGuard = wrapped
        }
    }

    /**
     * Returns cleanly to the Android Home screen while keeping `MainActivity`, `FlutterEngine`,
     * and the local Ubuntu/DSH runtime hot in background.
     *
     * Uses a standard `ACTION_MAIN` + `CATEGORY_HOME` intent instead of `moveTaskToBack(true)`:
     * on ColorOS 15/16 (Android 15/16), calling `moveTaskToBack(true)` from a root-back handler
     * on a `singleTask` Activity frequently desyncs `OplusLauncher`'s `RemoteTransition` / `Athena`
     * state machine, locking the desktop icon so taps only play the press-shrink animation and
     * even long-press uninstall/app-info menus fail to appear.
     */
    internal fun navigateToHomeSafely(): Boolean {
        if (isFinishing || isDestroyed || finishingDuplicateLaunch) return false
        mainHandler.removeCallbacks(applyRefreshRateRunnable)
        clearFlutterDelegateUnboundedPreDraw()
        surfaceRedrawGuard?.flushPendingRedrawSync()
        val launchedHome = runCatching {
            startActivity(LaunchLifecyclePolicy.buildNavigateHomeIntent())
            true
        }.getOrDefault(false)
        if (launchedHome) return true
        return runCatching { moveTaskToBack(true) }.getOrDefault(false)
    }

    private fun clearFlutterDelegateUnboundedPreDraw() {
        runCatching {
            val flutterView = findViewById<View>(FLUTTER_VIEW_ID)
            val delegateField = FlutterActivity::class.java.getDeclaredField("delegate").apply {
                isAccessible = true
            }
            val del = delegateField.get(this) ?: return
            val listenerField = del.javaClass.getDeclaredField("activePreDrawListener").apply {
                isAccessible = true
            }
            val existing = listenerField.get(del) as? ViewTreeObserver.OnPreDrawListener ?: return
            val targetView = flutterView ?: runCatching {
                del.javaClass.getDeclaredField("flutterView").apply { isAccessible = true }.get(del) as? View
            }.getOrNull()
            val contentView = findViewById<View>(android.R.id.content)
            val parentView = targetView?.parent as? View
            for (v in listOfNotNull(targetView, parentView, contentView, window?.decorView)) {
                val vto = v.viewTreeObserver
                if (vto.isAlive) {
                    vto.removeOnPreDrawListener(existing)
                }
            }
            listenerField.set(del, null)
            (targetView ?: contentView ?: window?.decorView)?.invalidate()
        }
    }

    /**
     * Guards against `FlutterActivityAndFragmentDelegate.onStop()` capturing a stale `View.GONE`
     * into `previousVisibility` across rapid background/foreground transitions before `super.onStart()`
     * restores visibility.
     */
    private fun normalizeFlutterDelegatePreviousVisibility() {
        runCatching {
            val delegateField = FlutterActivity::class.java.getDeclaredField("delegate").apply {
                isAccessible = true
            }
            val del = delegateField.get(this) ?: return
            val prevVisField = del.javaClass.getDeclaredField("previousVisibility").apply {
                isAccessible = true
            }
            val prevVis = prevVisField.get(del) as? Int ?: return
            if (LaunchLifecyclePolicy.shouldRestoreFlutterViewVisibility(prevVis)) {
                prevVisField.set(del, View.VISIBLE)
            }
        }
    }

    /**
     * Restores `FlutterView` / `FlutterSurfaceView` to `View.VISIBLE` once the Activity is started.
     * Never call this while stopped (e.g. from `onNewIntent()` prior to `onStart()`), because
     * recreating `FlutterSurfaceView` while `SchedulerBinding` is still paused can trigger a
     * `surfaceRedrawNeededAsync` sync wait before Dart can render a frame.
     */
    private fun ensureFlutterViewVisible() {
        val flutterView = findViewById<View>(FLUTTER_VIEW_ID) ?: return
        if (LaunchLifecyclePolicy.shouldRestoreFlutterViewVisibility(flutterView.visibility)) {
            flutterView.visibility = View.VISIBLE
        }
        findFlutterSurfaceView(flutterView)?.let { surfaceView ->
            if (LaunchLifecyclePolicy.shouldRestoreFlutterViewVisibility(surfaceView.visibility)) {
                surfaceView.visibility = View.VISIBLE
            }
        }
    }

    private fun scheduleRefreshRateApply(
        delayMs: Long = LaunchLifecyclePolicy.refreshRateApplyDelayMs(
            flutterUiReady = flutterUiReady,
            elapsedSinceForegroundMs = SystemClock.elapsedRealtime() - lastForegroundTransitionAtMs
        )
    ) {
        if (finishingDuplicateLaunch) return
        mainHandler.removeCallbacks(applyRefreshRateRunnable)
        if (delayMs <= 0L) {
            mainHandler.post(applyRefreshRateRunnable)
        } else {
            mainHandler.postDelayed(applyRefreshRateRunnable, delayMs)
        }
    }

    private fun applySavedLaunchSurfaceTheme() {
        val sp = applicationContext.getSharedPreferences("gb_native_ui_v1", Context.MODE_PRIVATE)
        val systemDark = (resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK) ==
            Configuration.UI_MODE_NIGHT_YES
        val followSystem = sp.getBoolean("followSystemTheme", !sp.contains("isDark"))
        val savedDark = sp.getBoolean("isDark", systemDark)
        val isDark = if (followSystem) systemDark else savedDark
        val fallbackBg = (if (isDark) "#192130" else "#EDF4FB").toColorInt()
        val bgColor = if (sp.contains("bgSolid") && (!followSystem || isDark == savedDark)) {
            sp.getInt("bgSolid", fallbackBg)
        } else {
            fallbackBg
        }
        window.setBackgroundDrawable(bgColor.toDrawable())
        val controller = WindowInsetsControllerCompat(window, window.decorView)
        controller.isAppearanceLightStatusBars = !isDark
        controller.isAppearanceLightNavigationBars = !isDark
    }

    override fun onFlutterUiDisplayed() {
        super.onFlutterUiDisplayed()
        if (finishingDuplicateLaunch) return
        flutterUiReady = true
        clearFlutterDelegateUnboundedPreDraw()
        ensureFlutterViewVisible()
        scheduleRefreshRateApply()
    }

    override fun onFlutterUiNoLongerDisplayed() {
        super.onFlutterUiNoLongerDisplayed()
        flutterUiReady = false
    }

    override fun onStart() {
        if (!finishingDuplicateLaunch) {
            lastForegroundTransitionAtMs = SystemClock.elapsedRealtime()
            normalizeFlutterDelegatePreviousVisibility()
        }
        super.onStart()
        if (finishingDuplicateLaunch) return
        startedActivityRef = WeakReference(this)
        clearFlutterDelegateUnboundedPreDraw()
        ensureFlutterViewVisible()
    }

    override fun onResume() {
        super.onResume()
        if (finishingDuplicateLaunch) return
        lastForegroundTransitionAtMs = SystemClock.elapsedRealtime()
        startedActivityRef = WeakReference(this)
        resumedActivityRef = WeakReference(this)
        clearFlutterDelegateUnboundedPreDraw()
        ensureFlutterViewVisible()
        // Defer display mode / preferredRefreshRate window-attribute mutation until after the
        // Activity Shell Transition (~350-400ms on ColorOS) and recreated FlutterSurfaceView
        // settle so relayoutWindow never collides with Android 14-16 launcher animations.
        scheduleRefreshRateApply()
        RuntimeController.ensureForegroundServiceIfRunning(applicationContext)
        bridgePlugin?.notifyForegroundResumed()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (finishingDuplicateLaunch) return
        if (hasFocus) {
            clearFlutterDelegateUnboundedPreDraw()
            ensureFlutterViewVisible()
            scheduleRefreshRateApply()
        }
    }

    override fun onPause() {
        mainHandler.removeCallbacks(applyRefreshRateRunnable)
        clearFlutterDelegateUnboundedPreDraw()
        if (!finishingDuplicateLaunch) {
            // Reinforce foreground service + CPU/Wi-Fi locks BEFORE the Activity loses foreground
            // importance so switching to other apps never freezes the DSH container or drops LLM sockets!
            RuntimeController.onActivityBackgrounded(applicationContext)
            if (resumedActivityRef.get() === this) {
                resumedActivityRef = WeakReference(null)
            }
        }
        super.onPause()
    }

    override fun onStop() {
        mainHandler.removeCallbacks(applyRefreshRateRunnable)
        // Flush any in-flight surfaceRedrawNeededAsync sync callback before tearing down the surface
        // so ViewRootImpl / BLASTSyncEngine never keeps a dangling sync wait across stop/start!
        surfaceRedrawGuard?.flushPendingRedrawSync()
        // FlutterActivityAndFragmentDelegate.onStop() hides FlutterView and tears down the surface.
        flutterUiReady = false
        if (!finishingDuplicateLaunch) {
            bridgePlugin?.stopTemporaryCapture()
            if (startedActivityRef.get() === this) {
                startedActivityRef = WeakReference(null)
            }
        }
        super.onStop()
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        if (finishingDuplicateLaunch) return
        applySavedLaunchSurfaceTheme()
        scheduleRefreshRateApply()
        PhoneOverlayController.peekInstance()?.onConfigurationChanged()
    }

    private fun registerDisplayRefreshListener() {
        if (displayListener != null) return
        val dm = getSystemService(Context.DISPLAY_SERVICE) as? DisplayManager ?: return
        val listener = object : DisplayManager.DisplayListener {
            override fun onDisplayAdded(displayId: Int) {}
            override fun onDisplayRemoved(displayId: Int) {}
            override fun onDisplayChanged(displayId: Int) {
                // Debounce LTPO refresh-rate notifications through scheduleRefreshRateApply()
                // rather than mutating window.attributes synchronously during transitions!
                if (displayId == Display.DEFAULT_DISPLAY &&
                    resumedActivityRef.get() === this@MainActivity &&
                    !finishingDuplicateLaunch &&
                    !isFinishing &&
                    !isDestroyed
                ) {
                    scheduleRefreshRateApply()
                }
            }
        }
        displayListener = listener
        runCatching { dm.registerDisplayListener(listener, null) }
    }

    private fun unregisterDisplayRefreshListener() {
        val l = displayListener ?: return
        displayListener = null
        val dm = getSystemService(Context.DISPLAY_SERVICE) as? DisplayManager
        runCatching { dm?.unregisterDisplayListener(l) }
    }

    private fun findFlutterSurfaceView(root: View?): SurfaceView? {
        if (root == null) return null
        if (root is SurfaceView) return root
        if (root is ViewGroup) {
            for (i in 0 until root.childCount) {
                findFlutterSurfaceView(root.getChildAt(i))?.let { return it }
            }
        }
        return null
    }

    internal fun refreshDisplayRefreshRateForThermal() {
        if (isFinishing || isDestroyed) return
        applyBestDisplayRefreshRate()
    }

    @Suppress("DEPRECATION")
    override fun onTrimMemory(level: Int) {
        super.onTrimMemory(level)
        if (MemoryTrimPolicy.shouldNotifyMemoryPressure(level)) {
            bridgePlugin?.notifyMemoryPressure(level, MemoryTrimPolicy.isSevereMemoryPressure(level))
        }
    }

    @Suppress("DEPRECATION")
    override fun onLowMemory() {
        super.onLowMemory()
        bridgePlugin?.notifyMemoryPressure(ComponentCallbacks2.TRIM_MEMORY_RUNNING_CRITICAL, true)
    }

    private fun applyBestDisplayRefreshRate() {
        val win = window ?: return
        runCatching {
            val pm = getSystemService(Context.POWER_SERVICE) as? PowerManager
            val powerSave = pm?.isPowerSaveMode == true
            val thermalStatus = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                pm?.currentThermalStatus ?: PowerManager.THERMAL_STATUS_NONE
            } else {
                0
            }
            val severeThermal = Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q &&
                thermalStatus >= PowerManager.THERMAL_STATUS_SEVERE
            val moderateThermal = Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q &&
                thermalStatus >= PowerManager.THERMAL_STATUS_MODERATE

            if (powerSave || severeThermal) {
                // Release high-Hz window lock completely so the OS/LTPO compositor can drop to 60Hz or lower.
                val attrs = win.attributes
                if (attrs.preferredDisplayModeId != 0 || attrs.preferredRefreshRate != 0f) {
                    win.attributes = attrs.apply {
                        preferredDisplayModeId = 0
                        preferredRefreshRate = 0f
                    }
                }
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    findFlutterSurfaceView(win.decorView)?.holder?.surface
                        ?.takeIf { it.isValid }
                        ?.setFrameRate(0f, Surface.FRAME_RATE_COMPATIBILITY_DEFAULT)
                }
                return
            }

            val disp: Display? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                display
            } else {
                @Suppress("DEPRECATION")
                windowManager.defaultDisplay
            }
            val activeMode = disp?.mode ?: return
            val modes = disp.supportedModes ?: return
            val sameResModes = modes.filter {
                it.physicalWidth == activeMode.physicalWidth &&
                    it.physicalHeight == activeMode.physicalHeight
            }.ifEmpty { modes.toList() }

            if (moderateThermal) {
                // Step down from 120Hz/144Hz -> 60Hz at MODERATE thermal while keeping
                // Kyant0 single-pass Liquid Glass optics crisp and intact!
                val cap60Mode = sameResModes
                    .filter { it.refreshRate <= 61.0f }
                    .maxByOrNull { it.refreshRate }
                val attrs = win.attributes
                if (cap60Mode != null) {
                    if (attrs.preferredDisplayModeId != cap60Mode.modeId ||
                        abs(attrs.preferredRefreshRate - cap60Mode.refreshRate) > 0.1f
                    ) {
                        win.attributes = attrs.apply {
                            preferredDisplayModeId = cap60Mode.modeId
                            preferredRefreshRate = cap60Mode.refreshRate
                        }
                    }
                } else if (attrs.preferredDisplayModeId != 0 || attrs.preferredRefreshRate != 0f) {
                    win.attributes = attrs.apply {
                        preferredDisplayModeId = 0
                        preferredRefreshRate = 0f
                    }
                }
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    val targetHz = cap60Mode?.refreshRate ?: 60f
                    findFlutterSurfaceView(win.decorView)?.holder?.surface
                        ?.takeIf { it.isValid }
                        ?.setFrameRate(targetHz, Surface.FRAME_RATE_COMPATIBILITY_DEFAULT)
                }
                return
            }

            var bestMode = activeMode
            for (candidate in sameResModes) {
                if (candidate.refreshRate > bestMode.refreshRate + 0.05f ||
                    (abs(candidate.refreshRate - bestMode.refreshRate) <= 0.05f &&
                        candidate.modeId == activeMode.modeId)
                ) {
                    bestMode = candidate
                }
            }

            val attrs = win.attributes
            if (attrs.preferredDisplayModeId != bestMode.modeId ||
                abs(attrs.preferredRefreshRate - bestMode.refreshRate) > 0.1f
            ) {
                win.attributes = attrs.apply {
                    preferredDisplayModeId = bestMode.modeId
                    preferredRefreshRate = bestMode.refreshRate
                }
            }

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R && bestMode.refreshRate > 61f) {
                findFlutterSurfaceView(win.decorView)?.holder?.surface
                    ?.takeIf { it.isValid }
                    ?.setFrameRate(bestMode.refreshRate, Surface.FRAME_RATE_COMPATIBILITY_DEFAULT)
            }
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        if (finishingDuplicateLaunch) return
        super.configureFlutterEngine(flutterEngine)
        bridgePlugin?.detach()
        bridgePlugin = GrassBagBridgePlugin(this).also {
            it.attach(flutterEngine)
            it.handleNotificationIntent(intent)
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        if (finishingDuplicateLaunch) return
        lastForegroundTransitionAtMs = SystemClock.elapsedRealtime()
        setIntent(intent)
        // Clear any stale Flutter OnPreDrawListener immediately, but NEVER force FlutterView to
        // VISIBLE while the Activity is still stopped (`!isStarted`): recreating FlutterSurfaceView
        // before `onStart()`/`onResume()` triggers `surfaceRedrawNeededAsync` while Dart's
        // SchedulerBinding still has frames disabled. `onStart()` restores visibility right after.
        clearFlutterDelegateUnboundedPreDraw()
        if (LaunchLifecyclePolicy.shouldRestoreVisibilityOnNewIntent(
                isActivityStarted = startedActivityRef.get() === this
            )
        ) {
            ensureFlutterViewVisible()
        }
        bridgePlugin?.handleNotificationIntent(intent)
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        if (finishingDuplicateLaunch) {
            super.cleanUpFlutterEngine(flutterEngine)
            return
        }
        bridgePlugin?.detach()
        bridgePlugin = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (bridgePlugin?.handleActivityResult(requestCode, resultCode, data) == true) {
            return
        }
        super.onActivityResult(requestCode, resultCode, data)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        if (bridgePlugin?.handleRequestPermissionsResult(requestCode, permissions, grantResults) == true) {
            return
        }
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
    }

    override fun onDestroy() {
        unregisterDisplayRefreshListener()
        surfaceRedrawGuard?.flushPendingRedrawSync()
        surfaceRedrawGuard = null
        if (!finishingDuplicateLaunch) {
            if (resumedActivityRef.get() === this) {
                resumedActivityRef = WeakReference(null)
            }
            if (startedActivityRef.get() === this) {
                startedActivityRef = WeakReference(null)
            }
        }
        flutterUiReady = false
        mainHandler.removeCallbacksAndMessages(null)
        clearFlutterDelegateUnboundedPreDraw()
        bridgePlugin?.detach()
        bridgePlugin = null
        super.onDestroy()
    }

    companion object {
        @Volatile
        private var resumedActivityRef: WeakReference<MainActivity?> = WeakReference(null)
        @Volatile
        private var startedActivityRef: WeakReference<MainActivity?> = WeakReference(null)

        val isMainActivityResumed: Boolean
            get() = resumedActivityRef.get() != null

        val isMainActivityStarted: Boolean
            get() = startedActivityRef.get() != null
    }
}

/**
 * Wraps Flutter's `SurfaceHolderCallbackCompat` (`SurfaceHolder.Callback2`) with a strict
 * upper bound on `surfaceRedrawNeededAsync(holder, finishDrawing)`.
 *
 * In Flutter 3.41, `SurfaceHolderCallbackCompat.surfaceRedrawNeededAsync()` returns early without
 * running `finishDrawing` if `flutterRenderer == null`, and otherwise waits indefinitely for
 * `onFlutterUiDisplayed()` with no timeout and no `surfaceDestroyed()` cleanup. Under Android
 * 14-16 `BLASTSyncEngine` + OEM Shell Transitions (ColorOS / OxygenOS / HyperOS), a missed or
 * stalled `finishDrawing.run()` holds the Launcher's `RemoteTransition` open until system timeout
 * (or wedges the icon state), preventing both icon taps and long-press menus.
 */
internal class BoundedSurfaceRedrawCallback(
    private val delegate: SurfaceHolder.Callback2,
    private val scheduleTimeout: (Long, Runnable) -> Unit,
    private val cancelTimeout: (Runnable) -> Unit,
    private val timeoutMs: Long = LaunchLifecyclePolicy.SURFACE_REDRAW_SYNC_TIMEOUT_MS
) : SurfaceHolder.Callback2 {
    private val lock = Any()
    private var pendingFinish: Runnable? = null
    private var pendingTimeout: Runnable? = null

    override fun surfaceCreated(holder: SurfaceHolder) {
        delegate.surfaceCreated(holder)
    }

    override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {
        delegate.surfaceChanged(holder, format, width, height)
    }

    override fun surfaceDestroyed(holder: SurfaceHolder) {
        try {
            delegate.surfaceDestroyed(holder)
        } finally {
            flushPendingRedrawSync()
        }
    }

    override fun surfaceRedrawNeeded(holder: SurfaceHolder) {
        delegate.surfaceRedrawNeeded(holder)
    }

    override fun surfaceRedrawNeededAsync(holder: SurfaceHolder, drawingFinished: Runnable) {
        // Complete any superseded sync callback first so ViewRootImpl never leaks a sync count.
        flushPendingRedrawSync()

        val completed = AtomicBoolean(false)
        lateinit var timeoutTask: Runnable
        val completeOnce = Runnable {
            if (!completed.compareAndSet(false, true)) return@Runnable
            synchronized(lock) {
                if (pendingTimeout === timeoutTask) {
                    pendingTimeout = null
                }
                if (pendingFinish === drawingFinished) {
                    pendingFinish = null
                }
            }
            cancelTimeout(timeoutTask)
            drawingFinished.run()
        }
        timeoutTask = Runnable { completeOnce.run() }

        synchronized(lock) {
            pendingFinish = drawingFinished
            pendingTimeout = timeoutTask
        }
        scheduleTimeout(timeoutMs.coerceAtLeast(1L), timeoutTask)

        try {
            delegate.surfaceRedrawNeededAsync(holder, completeOnce)
        } catch (t: Throwable) {
            completeOnce.run()
            throw t
        }
    }

    fun flushPendingRedrawSync() {
        val toComplete: Runnable?
        val toCancel: Runnable?
        synchronized(lock) {
            toComplete = pendingTimeout
            toCancel = pendingTimeout
            pendingFinish = null
            pendingTimeout = null
        }
        if (toCancel != null) {
            cancelTimeout(toCancel)
        }
        toComplete?.run()
    }
}

internal object LaunchLifecyclePolicy {
    // Exceeds ColorOS/OxygenOS 15-16 app-open Shell Transition duration (~350-400ms) so
    // `window.attributes = attrs` (`relayoutWindow()`) never collides with icon-launch animation.
    const val DEFERRED_REFRESH_APPLY_MS = 450L
    const val SURFACE_REDRAW_SYNC_TIMEOUT_MS = 450L

    internal data class HomeNavigationSpec(
        val action: String,
        val category: String,
        val flags: Int
    )

    fun homeNavigationIntentSpec(): HomeNavigationSpec = HomeNavigationSpec(
        action = Intent.ACTION_MAIN,
        category = Intent.CATEGORY_HOME,
        flags = Intent.FLAG_ACTIVITY_NEW_TASK
    )

    /**
     * Builds the standard Android Home screen intent (`ACTION_MAIN` + `CATEGORY_HOME` +
     * `FLAG_ACTIVITY_NEW_TASK`) used on Android root double-back exit instead of
     * `moveTaskToBack(true)`, avoiding ColorOS `OplusLauncher`/`Athena` transition deadlocks
     * while keeping `MainActivity` and `FlutterEngine` warm in background.
     */
    fun buildNavigateHomeIntent(): Intent {
        val spec = homeNavigationIntentSpec()
        return Intent(spec.action).apply {
            addCategory(spec.category)
            addFlags(spec.flags)
        }
    }

    /**
     * `MainActivity` must NEVER install a blocking `OnPreDrawListener` during `onCreate()`:
     * LaunchTheme + `applySavedLaunchSurfaceTheme()` already paint the exact theme background,
     * whereas returning `false` from `onPreDraw()` stalls Android 13-16 BLASTSyncEngine and OEM
     * Shell Transitions on launcher icon tap.
     */
    fun shouldHoldPreDrawOnCreate(): Boolean = false

    /**
     * Detects duplicate root-launcher launches created on top of an existing task (e.g., tapping
     * "Open" in an APK installer and later tapping the desktop icon). Legitimate share/deep-link
     * /notification intents are preserved.
     */
    fun shouldFinishDuplicateLauncherInstance(
        isTaskRoot: Boolean,
        action: String?,
        hasLauncherCategory: Boolean,
        flags: Int
    ): Boolean {
        if (isTaskRoot) return false
        if ((flags and Intent.FLAG_ACTIVITY_BROUGHT_TO_FRONT) != 0) return true
        return action == Intent.ACTION_MAIN && hasLauncherCategory
    }

    /**
     * Only restore `FlutterView` visibility inside `onNewIntent()` when the Activity is already
     * started. When stopped, defer visibility restoration to `onStart()` so `SurfaceView` is not
     * recreated while `SchedulerBinding` is still paused.
     */
    fun shouldRestoreVisibilityOnNewIntent(isActivityStarted: Boolean): Boolean = isActivityStarted

    /**
     * Returns true whenever `FlutterView` or its child `FlutterSurfaceView` was left hidden
     * (`View.INVISIBLE` / `View.GONE`) after `onStop()` and must be forced back to `View.VISIBLE`.
     */
    fun shouldRestoreFlutterViewVisibility(currentVisibility: Int): Boolean =
        currentVisibility != View.VISIBLE

    /**
     * Delays `preferredDisplayModeId` mutation until both Flutter UI is ready AND the OS launch
     * Shell Transition settle window ([DEFERRED_REFRESH_APPLY_MS]) has elapsed, avoiding a
     * mid-transition `WindowManager.relayoutWindow()` race during desktop-icon launch animations.
     */
    fun refreshRateApplyDelayMs(
        flutterUiReady: Boolean,
        elapsedSinceForegroundMs: Long = DEFERRED_REFRESH_APPLY_MS
    ): Long {
        if (!flutterUiReady) return DEFERRED_REFRESH_APPLY_MS
        val clampedElapsed = elapsedSinceForegroundMs.coerceAtLeast(0L)
        return (DEFERRED_REFRESH_APPLY_MS - clampedElapsed).coerceAtLeast(0L)
    }

    fun shouldApplyDisplayRefreshRate(
        isResumed: Boolean,
        isFinishing: Boolean,
        isDestroyed: Boolean,
        hasWindowFocus: Boolean,
        flutterUiReady: Boolean = true
    ): Boolean = isResumed && !isFinishing && !isDestroyed && hasWindowFocus && flutterUiReady
}

internal object MemoryTrimPolicy {
    @Suppress("DEPRECATION")
    fun shouldNotifyMemoryPressure(level: Int): Boolean =
        level >= ComponentCallbacks2.TRIM_MEMORY_RUNNING_MODERATE ||
            level == ComponentCallbacks2.TRIM_MEMORY_UI_HIDDEN ||
            level >= ComponentCallbacks2.TRIM_MEMORY_BACKGROUND

    @Suppress("DEPRECATION")
    fun isSevereMemoryPressure(level: Int): Boolean =
        level == ComponentCallbacks2.TRIM_MEMORY_RUNNING_LOW ||
            level == ComponentCallbacks2.TRIM_MEMORY_RUNNING_CRITICAL ||
            level >= ComponentCallbacks2.TRIM_MEMORY_MODERATE
}
