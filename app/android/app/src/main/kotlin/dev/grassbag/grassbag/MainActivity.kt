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
import android.view.Display
import android.view.Surface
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
import io.flutter.embedding.engine.FlutterEngine
import java.lang.ref.WeakReference
import kotlin.math.abs

class MainActivity : FlutterActivity() {
    private val mainHandler = Handler(Looper.getMainLooper())
    private var bridgePlugin: GrassBagBridgePlugin? = null
    private var displayListener: DisplayManager.DisplayListener? = null
    @Volatile
    private var flutterUiReady = false

    private val applyRefreshRateRunnable = Runnable {
        if (LaunchLifecyclePolicy.shouldApplyDisplayRefreshRate(
                isResumed = resumedActivityRef.get() === this,
                isFinishing = isFinishing,
                isDestroyed = isDestroyed,
                hasWindowFocus = hasWindowFocus()
            )
        ) {
            applyBestDisplayRefreshRate()
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        // Guard against OEM PackageInstaller / launcher duplicate root-task launches
        // (`!isTaskRoot` + launcher intent / `FLAG_ACTIVITY_BROUGHT_TO_FRONT`) so tapping
        // the desktop icon immediately reveals the live task instead of spawning a dead shell.
        if (LaunchLifecyclePolicy.shouldFinishDuplicateLauncherInstance(
                isTaskRoot = isTaskRoot,
                action = intent?.action,
                hasLauncherCategory = intent?.hasCategory(Intent.CATEGORY_LAUNCHER) == true,
                flags = intent?.flags ?: 0
            )
        ) {
            super.onCreate(savedInstanceState)
            clearFlutterDelegateUnboundedPreDraw()
            finish()
            return
        }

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
     * into `previousVisibility` across rapid background/foreground transitions, which would
     * otherwise leave `FlutterView` / `FlutterSurfaceView` invisible when tapping the desktop icon.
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

    private fun scheduleRefreshRateApply(delayMs: Long = LaunchLifecyclePolicy.refreshRateApplyDelayMs(flutterUiReady)) {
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
        flutterUiReady = true
        clearFlutterDelegateUnboundedPreDraw()
        ensureFlutterViewVisible()
        scheduleRefreshRateApply(delayMs = 0L)
    }

    override fun onFlutterUiNoLongerDisplayed() {
        super.onFlutterUiNoLongerDisplayed()
        flutterUiReady = false
    }

    override fun onStart() {
        super.onStart()
        startedActivityRef = WeakReference(this)
        clearFlutterDelegateUnboundedPreDraw()
        ensureFlutterViewVisible()
    }

    override fun onResume() {
        super.onResume()
        startedActivityRef = WeakReference(this)
        resumedActivityRef = WeakReference(this)
        clearFlutterDelegateUnboundedPreDraw()
        ensureFlutterViewVisible()
        // Defer display mode / preferredRefreshRate window-attribute mutation until after the
        // Activity transition & recreated FlutterSurfaceView settle so relayoutWindow never
        // races with Android 13-16 Shell Transitions or SurfaceHolderCallbackCompat redraws.
        scheduleRefreshRateApply()
        RuntimeController.ensureForegroundServiceIfRunning(applicationContext)
        bridgePlugin?.notifyForegroundResumed()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) {
            clearFlutterDelegateUnboundedPreDraw()
            ensureFlutterViewVisible()
            scheduleRefreshRateApply()
        }
    }

    override fun onPause() {
        mainHandler.removeCallbacks(applyRefreshRateRunnable)
        clearFlutterDelegateUnboundedPreDraw()
        // Reinforce foreground service + CPU/Wi-Fi locks BEFORE the Activity loses foreground
        // importance so switching to other apps never freezes the DSH container or drops LLM sockets!
        RuntimeController.onActivityBackgrounded(applicationContext)
        if (resumedActivityRef.get() === this) {
            resumedActivityRef = WeakReference(null)
        }
        super.onPause()
    }

    override fun onStop() {
        mainHandler.removeCallbacks(applyRefreshRateRunnable)
        // FlutterActivityAndFragmentDelegate.onStop() hides FlutterView and tears down the surface.
        flutterUiReady = false
        bridgePlugin?.stopTemporaryCapture()
        if (startedActivityRef.get() === this) {
            startedActivityRef = WeakReference(null)
        }
        super.onStop()
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        applySavedLaunchSurfaceTheme()
        applyBestDisplayRefreshRate()
        PhoneOverlayController.peekInstance()?.onConfigurationChanged()
    }

    private fun registerDisplayRefreshListener() {
        if (displayListener != null) return
        val dm = getSystemService(Context.DISPLAY_SERVICE) as? DisplayManager ?: return
        val listener = object : DisplayManager.DisplayListener {
            override fun onDisplayAdded(displayId: Int) {}
            override fun onDisplayRemoved(displayId: Int) {}
            override fun onDisplayChanged(displayId: Int) {
                if (displayId == Display.DEFAULT_DISPLAY &&
                    resumedActivityRef.get() === this@MainActivity &&
                    !isFinishing &&
                    !isDestroyed
                ) {
                    applyBestDisplayRefreshRate()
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
        super.configureFlutterEngine(flutterEngine)
        bridgePlugin?.detach()
        bridgePlugin = GrassBagBridgePlugin(this).also {
            it.attach(flutterEngine)
            it.handleNotificationIntent(intent)
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        // Always ensure no stale Flutter OnPreDrawListener or GONE FlutterView can linger
        // on a fresh launcher/notification intent so tapping the desktop icon enters immediately.
        clearFlutterDelegateUnboundedPreDraw()
        ensureFlutterViewVisible()
        bridgePlugin?.handleNotificationIntent(intent)
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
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
        if (resumedActivityRef.get() === this) {
            resumedActivityRef = WeakReference(null)
        }
        if (startedActivityRef.get() === this) {
            startedActivityRef = WeakReference(null)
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

internal object LaunchLifecyclePolicy {
    const val DEFERRED_REFRESH_APPLY_MS = 120L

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
     * Returns true whenever `FlutterView` or its child `FlutterSurfaceView` was left hidden
     * (`View.INVISIBLE` / `View.GONE`) after `onStop()` and must be forced back to `View.VISIBLE`.
     */
    fun shouldRestoreFlutterViewVisibility(currentVisibility: Int): Boolean =
        currentVisibility != View.VISIBLE

    /**
     * Delays `preferredDisplayModeId` mutation briefly while a freshly created or resumed
     * `FlutterSurfaceView` has not yet rendered its frame, avoiding a mid-transition
     * `WindowManager.relayoutWindow()` race during desktop-icon launch animations.
     */
    fun refreshRateApplyDelayMs(flutterUiReady: Boolean): Long =
        if (flutterUiReady) 0L else DEFERRED_REFRESH_APPLY_MS

    fun shouldApplyDisplayRefreshRate(
        isResumed: Boolean,
        isFinishing: Boolean,
        isDestroyed: Boolean,
        hasWindowFocus: Boolean
    ): Boolean = isResumed && !isFinishing && !isDestroyed && hasWindowFocus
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
