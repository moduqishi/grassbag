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
import android.os.PowerManager
import android.os.SystemClock
import android.view.Display
import android.view.Surface
import android.view.SurfaceView
import android.view.View
import android.view.ViewGroup
import android.view.ViewTreeObserver
import android.view.WindowManager
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsControllerCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import java.lang.ref.WeakReference
import kotlin.math.abs

class MainActivity : FlutterActivity() {
    private var bridgePlugin: GrassBagBridgePlugin? = null
    private var preDrawListener: ViewTreeObserver.OnPreDrawListener? = null
    private var displayListener: DisplayManager.DisplayListener? = null
    @Volatile
    private var flutterUiReady = false

    override fun onCreate(savedInstanceState: Bundle?) {
        // Eagerly pre-warm Keystore, RuntimeController & local Ubuntu/DSH engine OFF the UI thread
        // before Flutter initializes its engine & first frame (zero main-thread jank!).
        RuntimeController.prewarmInBackground(applicationContext)
        super.onCreate(savedInstanceState)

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
            window.isStatusBarContrastEnforced = false
        }
        applySavedLaunchSurfaceTheme()
        applyBestDisplayRefreshRate()
        registerDisplayRefreshListener()

        // Hold initial window draw briefly until Flutter's Frame 0 is rendered (max 900ms cap)
        // so there is ZERO white/black SurfaceView hole-punch flash between OS splash and Flutter!
        val holdDeadlineMs = SystemClock.elapsedRealtime() + 900L
        val contentView: View = findViewById<View>(android.R.id.content) ?: window.decorView
        val listener = object : ViewTreeObserver.OnPreDrawListener {
            override fun onPreDraw(): Boolean {
                if (flutterUiReady || SystemClock.elapsedRealtime() >= holdDeadlineMs) {
                    if (contentView.viewTreeObserver.isAlive) {
                        contentView.viewTreeObserver.removeOnPreDrawListener(this)
                    }
                    preDrawListener = null
                    return true
                }
                return false
            }
        }
        preDrawListener = listener
        contentView.viewTreeObserver.addOnPreDrawListener(listener)
    }

    private fun applySavedLaunchSurfaceTheme() {
        val sp = applicationContext.getSharedPreferences("gb_native_ui_v1", Context.MODE_PRIVATE)
        val systemDark = (resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK) ==
            Configuration.UI_MODE_NIGHT_YES
        val followSystem = sp.getBoolean("followSystemTheme", !sp.contains("isDark"))
        val savedDark = sp.getBoolean("isDark", systemDark)
        val isDark = if (followSystem) systemDark else savedDark
        val fallbackBg = if (isDark) Color.parseColor("#192130") else Color.parseColor("#EDF4FB")
        val bgColor = if (sp.contains("bgSolid") && (!followSystem || isDark == savedDark)) {
            sp.getInt("bgSolid", fallbackBg)
        } else {
            fallbackBg
        }
        window.setBackgroundDrawable(ColorDrawable(bgColor))
        val controller = WindowInsetsControllerCompat(window, window.decorView)
        controller.isAppearanceLightStatusBars = !isDark
        controller.isAppearanceLightNavigationBars = !isDark
    }

    override fun onFlutterUiDisplayed() {
        super.onFlutterUiDisplayed()
        flutterUiReady = true
        applyBestDisplayRefreshRate()
        val contentView: View? = findViewById<View>(android.R.id.content) ?: window?.decorView
        preDrawListener?.let { l ->
            val vto = contentView?.viewTreeObserver
            if (vto != null && vto.isAlive) {
                vto.removeOnPreDrawListener(l)
            }
            preDrawListener = null
        }
        contentView?.postInvalidateOnAnimation()
    }

    override fun onStart() {
        super.onStart()
        startedActivityRef = WeakReference(this)
    }

    override fun onResume() {
        super.onResume()
        startedActivityRef = WeakReference(this)
        resumedActivityRef = WeakReference(this)
        applyBestDisplayRefreshRate()
        RuntimeController.ensureForegroundServiceIfRunning(applicationContext)
        bridgePlugin?.notifyForegroundResumed()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) {
            applyBestDisplayRefreshRate()
        }
    }

    override fun onPause() {
        // Reinforce foreground service + CPU/Wi-Fi locks BEFORE the Activity loses foreground
        // importance so switching to other apps never freezes the DSH container or drops LLM sockets!
        RuntimeController.onActivityBackgrounded(applicationContext)
        if (resumedActivityRef.get() === this) {
            resumedActivityRef = WeakReference(null)
        }
        super.onPause()
    }

    override fun onStop() {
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
                if (!isFinishing && !isDestroyed) {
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
        if (level >= ComponentCallbacks2.TRIM_MEMORY_RUNNING_MODERATE ||
            level == ComponentCallbacks2.TRIM_MEMORY_UI_HIDDEN ||
            level >= ComponentCallbacks2.TRIM_MEMORY_BACKGROUND
        ) {
            val severe = level >= ComponentCallbacks2.TRIM_MEMORY_RUNNING_LOW ||
                level >= ComponentCallbacks2.TRIM_MEMORY_MODERATE
            bridgePlugin?.notifyMemoryPressure(level, severe)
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
            val lightThermal = Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q &&
                thermalStatus >= PowerManager.THERMAL_STATUS_LIGHT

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

            if (moderateThermal || lightThermal) {
                // Step down from 120Hz/144Hz -> 60Hz the moment the SoC starts warming up
                // (LIGHT or MODERATE), cutting Impeller compositor + display power roughly in half!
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
                    val targetHz = if (moderateThermal) 60f else (cap60Mode?.refreshRate ?: 60f)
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
        preDrawListener?.let { l ->
            val vto = (findViewById<View>(android.R.id.content) ?: window?.decorView)?.viewTreeObserver
            if (vto != null && vto.isAlive) {
                vto.removeOnPreDrawListener(l)
            }
        }
        preDrawListener = null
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
