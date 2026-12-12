package dev.grassbag.grassbag

import android.app.ActivityOptions
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.PixelFormat
import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import android.media.ImageReader
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import android.os.SystemClock
import android.util.Base64
import android.util.Log
import android.view.Display
import android.view.InputDevice
import android.view.InputEvent
import android.view.KeyCharacterMap
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.Surface
import android.view.WindowManager
import org.json.JSONObject
import rikka.shizuku.ShizukuBinderWrapper
import rikka.shizuku.SystemServiceHelper
import java.io.ByteArrayOutputStream
import java.util.concurrent.CopyOnWriteArraySet
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference

/**
 * Isolated Android Virtual Display engine for GrassBag background phone control.
 *
 * Allows AI agents to launch, observe, and control apps on a secondary virtual display
 * (`displayId > 0`) without stealing focus from the user's physical screen (`Display.DEFAULT_DISPLAY`),
 * while streaming live 60/120fps preview to [VirtualDisplayMonitorOverlay] and capturing
 * sub-10ms screenshots without hitting `AccessibilityService.takeScreenshot`'s 1-second OS throttle.
 */
object VirtualDisplayController {
    private const val TAG = "GrassBagVDisp"

    // Hidden Android DisplayManager flags (AOSP android.hardware.display.DisplayManager)
    private const val FLAG_PUBLIC = DisplayManager.VIRTUAL_DISPLAY_FLAG_PUBLIC // 1 shl 0 = 1
    private const val FLAG_PRESENTATION = DisplayManager.VIRTUAL_DISPLAY_FLAG_PRESENTATION // 1 shl 1 = 2
    private const val FLAG_OWN_CONTENT_ONLY = DisplayManager.VIRTUAL_DISPLAY_FLAG_OWN_CONTENT_ONLY // 1 shl 3 = 8
    private const val FLAG_SUPPORTS_TOUCH = 1 shl 6 // 64
    private const val FLAG_DESTROY_CONTENT_ON_REMOVAL = 1 shl 8 // 256
    private const val FLAG_SHOULD_SHOW_SYSTEM_DECORATIONS = 1 shl 9 // 512
    private const val FLAG_TRUSTED = 1 shl 10 // 1024
    private const val FLAG_OWN_FOCUS = 1 shl 14 // 16384

    data class StartResult(
        val ok: Boolean,
        val displayId: Int,
        val width: Int,
        val height: Int,
        val densityDpi: Int,
        val tier: String,
        val error: String? = null
    )

    private val lock = Any()
    private val mainHandler = Handler(Looper.getMainLooper())
    private val stateListeners = CopyOnWriteArraySet<(Map<String, Any?>) -> Unit>()

    @Volatile
    private var appCtx: Context? = null
    @Volatile
    private var virtualDisplay: VirtualDisplay? = null
    @Volatile
    private var imageReader: ImageReader? = null
    @Volatile
    private var readerThread: HandlerThread? = null
    @Volatile
    private var readerHandler: Handler? = null
    @Volatile
    private var activePreviewSurface: Surface? = null
    @Volatile
    private var previewBitmapProvider: ((Int, Int) -> Bitmap?)? = null
    @Volatile
    private var lastFrameBitmap: Bitmap? = null
    private val lastFrameLock = Any()

    @Volatile
    private var currentDisplayId: Int = Display.INVALID_DISPLAY
    @Volatile
    private var currentWidth: Int = 720
    @Volatile
    private var currentHeight: Int = 1560
    @Volatile
    private var currentDensityDpi: Int = 320
    @Volatile
    private var currentTier: String = "inactive"
    @Volatile
    private var lastLaunchedPackage: String = ""
    @Volatile
    private var lastLaunchedLabel: String = ""
    @Volatile
    private var lastError: String? = null

    private val frameArrived = AtomicBoolean(false)

    // Cached reflection handles for direct sub-5ms IInputManager injection via Shizuku
    private val inputReflectionLock = Any()
    @Volatile
    private var cachedInputSetDisplayId: java.lang.reflect.Method? = null
    @Volatile
    private var inputReflectionAttempted: Boolean = false

    fun addStateListener(listener: (Map<String, Any?>) -> Unit) {
        stateListeners.add(listener)
    }

    fun removeStateListener(listener: (Map<String, Any?>) -> Unit) {
        stateListeners.remove(listener)
    }

    private fun notifyStateChanged() {
        val snap = statusMap()
        for (l in stateListeners) {
            runCatching { l(snap) }
        }
    }

    fun isActive(): Boolean {
        val vd = virtualDisplay ?: return false
        val id = currentDisplayId
        return id != Display.INVALID_DISPLAY && id != Display.DEFAULT_DISPLAY &&
            runCatching { vd.display != null }.getOrDefault(false)
    }

    fun activeDisplayId(): Int = if (isActive()) currentDisplayId else Display.INVALID_DISPLAY

    fun displaySize(): Pair<Int, Int> = currentWidth to currentHeight

    fun currentAppPackage(): String = lastLaunchedPackage

    fun currentAppLabel(): String = lastLaunchedLabel

    fun statusMap(): Map<String, Any?> = mapOf(
        "active" to isActive(),
        "enabled" to SafetyGate.isVirtualDisplayEnabled(),
        "displayId" to activeDisplayId(),
        "width" to currentWidth,
        "height" to currentHeight,
        "densityDpi" to currentDensityDpi,
        "tier" to currentTier,
        "appPackage" to lastLaunchedPackage,
        "appLabel" to lastLaunchedLabel,
        "monitorVisible" to VirtualDisplayMonitorOverlay.peekInstance()?.isVisible().let { it == true },
        "monitorDocked" to VirtualDisplayMonitorOverlay.peekInstance()?.isDocked().let { it == true },
        "monitorInteractive" to VirtualDisplayMonitorOverlay.peekInstance()?.isInteractive().let { it == true },
        "privilegeChannel" to AdbPrivilegeController.activePrivilegeChannel(),
        "lastError" to lastError
    )

    fun statusJson(): JSONObject = JSONObject().apply {
        for ((k, v) in statusMap()) {
            put(k, v ?: JSONObject.NULL)
        }
    }

    private fun computeAspectMatchedDimensions(ctx: Context): Triple<Int, Int, Int> {
        val wm = ctx.getSystemService(Context.WINDOW_SERVICE) as? WindowManager
        var physW = 1080
        var physH = 2340
        if (wm != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val b = runCatching { wm.maximumWindowMetrics.bounds }.getOrNull()
            if (b != null && b.width() > 0 && b.height() > 0) {
                physW = minOf(b.width(), b.height())
                physH = maxOf(b.width(), b.height())
            }
        } else {
            val dm = ctx.resources.displayMetrics
            if (dm.widthPixels > 0 && dm.heightPixels > 0) {
                physW = minOf(dm.widthPixels, dm.heightPixels)
                physH = maxOf(dm.widthPixels, dm.heightPixels)
            }
        }
        // Keep virtual width at 720px (even-aligned) for crisp mobile layouts + ultra-fast frame reads.
        val targetW = 720
        val aspect = (physH.toFloat() / physW.toFloat()).coerceIn(1.75f, 2.35f)
        val targetH = (((targetW * aspect).toInt() + 7) / 8) * 8
        val dpi = 320
        return Triple(targetW, targetH, dpi)
    }

    /**
     * Ensures an isolated background VirtualDisplay is running (creating it if needed) and optionally
     * shows the Liquid Glass floating monitor window.
     */
    fun ensureStarted(
        context: Context,
        showMonitor: Boolean = true,
        width: Int? = null,
        height: Int? = null,
        densityDpi: Int? = null
    ): StartResult {
        val ctx = context.applicationContext
        appCtx = ctx
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
            lastError = "虚拟屏隔离模式需要 Android 11 及以上系统"
            return StartResult(false, Display.INVALID_DISPLAY, 0, 0, 0, "unsupported", lastError)
        }
        synchronized(lock) {
            if (isActive()) {
                if (showMonitor) {
                    VirtualDisplayMonitorOverlay.getInstance(ctx).show(
                        width = currentWidth,
                        height = currentHeight,
                        appLabel = lastLaunchedLabel.ifBlank { null }
                    )
                }
                return StartResult(true, currentDisplayId, currentWidth, currentHeight, currentDensityDpi, currentTier)
            }

            val (defW, defH, defDpi) = computeAspectMatchedDimensions(ctx)
            val w = (width ?: defW).coerceIn(480, 1080) and 0x7FFFFFF8
            val h = (height ?: defH).coerceIn(800, 2400) and 0x7FFFFFF8
            val dpi = (densityDpi ?: defDpi).coerceIn(160, 480)

            val dm = ctx.getSystemService(Context.DISPLAY_SERVICE) as? DisplayManager
                ?: return StartResult(false, Display.INVALID_DISPLAY, 0, 0, 0, "error", "display_manager_unavailable")

            val thread = HandlerThread("gb-vdisp-reader").apply { start() }
            val handler = Handler(thread.looper)
            val reader = ImageReader.newInstance(w, h, PixelFormat.RGBA_8888, 2)
            reader.setOnImageAvailableListener({ r ->
                val img = runCatching { r.acquireLatestImage() }.getOrNull() ?: return@setOnImageAvailableListener
                try {
                    val plane = img.planes.firstOrNull() ?: return@setOnImageAvailableListener
                    val pixelStride = plane.pixelStride
                    val rowStride = plane.rowStride
                    val rowPadding = rowStride - pixelStride * w
                    val rawW = w + rowPadding / pixelStride
                    val bmp = Bitmap.createBitmap(rawW, h, Bitmap.Config.ARGB_8888)
                    bmp.copyPixelsFromBuffer(plane.buffer)
                    val cropped = if (rawW != w) {
                        Bitmap.createBitmap(bmp, 0, 0, w, h).also { bmp.recycle() }
                    } else {
                        bmp
                    }
                    synchronized(lastFrameLock) {
                        val old = lastFrameBitmap
                        lastFrameBitmap = cropped
                        if (old != null && !old.isRecycled) old.recycle()
                    }
                    frameArrived.set(true)
                } catch (_: Throwable) {
                } finally {
                    runCatching { img.close() }
                }
            }, handler)

            val targetSurface = activePreviewSurface?.takeIf { it.isValid } ?: reader.surface
            val created = createVirtualDisplayWithFallbackLadder(dm, w, h, dpi, targetSurface)
            if (created == null) {
                runCatching { reader.close() }
                runCatching { thread.quitSafely() }
                lastError = lastError ?: "无法创建虚拟屏幕（系统限制）"
                return StartResult(false, Display.INVALID_DISPLAY, 0, 0, 0, "failed", lastError)
            }

            val (vd, tier) = created
            val dispId = runCatching { vd.display?.displayId ?: Display.INVALID_DISPLAY }.getOrDefault(Display.INVALID_DISPLAY)
            if (dispId == Display.INVALID_DISPLAY || dispId == Display.DEFAULT_DISPLAY) {
                runCatching { vd.release() }
                runCatching { reader.close() }
                runCatching { thread.quitSafely() }
                lastError = "虚拟屏幕分配 Display ID 失败"
                return StartResult(false, Display.INVALID_DISPLAY, 0, 0, 0, "failed", lastError)
            }

            virtualDisplay = vd
            imageReader = reader
            readerThread = thread
            readerHandler = handler
            currentDisplayId = dispId
            currentWidth = w
            currentHeight = h
            currentDensityDpi = dpi
            currentTier = tier
            lastError = null
            frameArrived.set(false)
            Log.i(TAG, "VirtualDisplay created: id=$dispId ${w}x${h}@${dpi}dpi tier=$tier")
        }

        if (showMonitor) {
            VirtualDisplayMonitorOverlay.getInstance(ctx).show(
                width = currentWidth,
                height = currentHeight,
                appLabel = lastLaunchedLabel.ifBlank { null }
            )
        }
        notifyStateChanged()
        return StartResult(true, currentDisplayId, currentWidth, currentHeight, currentDensityDpi, currentTier)
    }

    /**
     * Progressive flag fallback ladder handling Android 11-17 security boundaries gracefully:
     *  1. Trusted + OwnFocus + SupportsTouch + SystemDecorations (Android 11-14 / privileged builds)
     *  2. Public + Presentation + OwnContentOnly + DestroyOnRemoval + SupportsTouch
     *  3. Public + Presentation + OwnContentOnly (universal public API, works on Android 11-17 without ADD_TRUSTED_DISPLAY!)
     */
    private fun createVirtualDisplayWithFallbackLadder(
        dm: DisplayManager,
        width: Int,
        height: Int,
        dpi: Int,
        surface: Surface
    ): Pair<VirtualDisplay, String>? {
        val candidates = listOf(
            "trusted_interactive" to (
                FLAG_PUBLIC or FLAG_PRESENTATION or FLAG_OWN_CONTENT_ONLY or
                    FLAG_DESTROY_CONTENT_ON_REMOVAL or FLAG_SUPPORTS_TOUCH or
                    FLAG_TRUSTED or FLAG_OWN_FOCUS or FLAG_SHOULD_SHOW_SYSTEM_DECORATIONS
                ),
            "public_touch" to (
                FLAG_PUBLIC or FLAG_PRESENTATION or FLAG_OWN_CONTENT_ONLY or
                    FLAG_DESTROY_CONTENT_ON_REMOVAL or FLAG_SUPPORTS_TOUCH
                ),
            "standard_public" to (
                FLAG_PUBLIC or FLAG_PRESENTATION or FLAG_OWN_CONTENT_ONLY
                )
        )
        var lastErrMsg: String? = null
        for ((tier, flags) in candidates) {
            try {
                val vd = dm.createVirtualDisplay(
                    "GrassBagVirtualScreen",
                    width,
                    height,
                    dpi,
                    surface,
                    flags
                )
                if (vd != null) {
                    return vd to tier
                }
            } catch (t: Throwable) {
                lastErrMsg = "${t.javaClass.simpleName}: ${t.message}"
                Log.d(TAG, "createVirtualDisplay tier=$tier skipped: $lastErrMsg")
            }
        }
        lastError = lastErrMsg
        return null
    }

    /**
     * Attaches or detaches the live floating monitor [TextureView]'s surface.
     * When detached (e.g. monitor docked to side pill), seamlessly switches back to the offscreen
     * [ImageReader] surface so background app execution and screenshots never stall!
     */
    fun attachPreviewSurface(surface: Surface?, bitmapProvider: ((Int, Int) -> Bitmap?)?) {
        synchronized(lock) {
            activePreviewSurface = surface?.takeIf { it.isValid }
            previewBitmapProvider = if (activePreviewSurface != null) bitmapProvider else null
            val vd = virtualDisplay ?: return
            val target = activePreviewSurface ?: imageReader?.surface
            if (target != null && target.isValid) {
                runCatching { vd.surface = target }
            }
        }
    }

    fun stop(hideMonitor: Boolean = true) {
        val ctx = appCtx
        synchronized(lock) {
            val prevId = currentDisplayId
            runCatching { virtualDisplay?.release() }
            virtualDisplay = null
            runCatching { imageReader?.close() }
            imageReader = null
            runCatching { readerThread?.quitSafely() }
            readerThread = null
            readerHandler = null
            activePreviewSurface = null
            previewBitmapProvider = null
            currentDisplayId = Display.INVALID_DISPLAY
            currentTier = "inactive"
            lastLaunchedPackage = ""
            lastLaunchedLabel = ""
            frameArrived.set(false)
            synchronized(lastFrameLock) {
                val old = lastFrameBitmap
                lastFrameBitmap = null
                if (old != null && !old.isRecycled) old.recycle()
            }
            if (prevId != Display.INVALID_DISPLAY) {
                Log.i(TAG, "VirtualDisplay stopped: id=$prevId")
            }
        }
        if (hideMonitor && ctx != null) {
            VirtualDisplayMonitorOverlay.peekInstance()?.dismiss(immediate = false)
        }
        notifyStateChanged()
    }

    /**
     * Launches an Android app or URL directly onto the isolated VirtualDisplay without stealing
     * focus from Display 0. Prefers Tier-1 Shizuku/ADB `am start --display <id>`, and falls back
     * to Android's native `ActivityOptions.setLaunchDisplayId(id)` via AccessibilityService.
     */
    fun launchAppOnVirtualDisplay(
        context: Context,
        packageName: String?,
        appLabel: String? = null,
        url: String? = null
    ): JSONObject {
        val started = ensureStarted(context, showMonitor = true)
        if (!started.ok) {
            return JSONObject()
                .put("ok", false)
                .put("reason", "virtual_display_start_failed")
                .put("detail", started.error ?: "unable to create virtual display")
        }
        val dispId = started.displayId
        val ctx = context.applicationContext

        if (!url.isNullOrBlank() && packageName.isNullOrBlank()) {
            val privChannel = AdbPrivilegeController.activePrivilegeChannel()
            if (privChannel != "none") {
                val safeUrl = url.replace("\"", "\\\"")
                val sh = AdbPrivilegeController.execPrivilegedShellSync(
                    "am start --display $dispId -a android.intent.action.VIEW -d \"$safeUrl\"",
                    timeoutMs = 5_000L
                )
                if (sh.ok) {
                    lastLaunchedLabel = "浏览器"
                    VirtualDisplayMonitorOverlay.getInstance(ctx).updateStatus(
                        actionLabel = "打开网页链接",
                        appLabel = "浏览器"
                    )
                    notifyStateChanged()
                    return JSONObject()
                        .put("ok", true)
                        .put("opened", url)
                        .put("display", "virtual")
                        .put("displayId", dispId)
                        .put("via", "virtual_$privChannel")
                }
            }
            val intent = Intent(Intent.ACTION_VIEW, Uri.parse(url)).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_LAUNCH_ADJACENT)
            }
            val opts = ActivityOptions.makeBasic().setLaunchDisplayId(dispId).toBundle()
            val launchCtx: Context = GrassBagAccessibilityService.current() ?: ctx
            val err = runCatching { launchCtx.startActivity(intent, opts) }.exceptionOrNull()
            return if (err == null) {
                lastLaunchedLabel = "浏览器"
                VirtualDisplayMonitorOverlay.getInstance(ctx).updateStatus("打开网页链接", "浏览器")
                notifyStateChanged()
                JSONObject().put("ok", true).put("opened", url).put("display", "virtual").put("displayId", dispId).put("via", "virtual_api")
            } else {
                JSONObject().put("ok", false).put("reason", "virtual_launch_failed:${err.message}")
            }
        }

        val pkg = packageName?.trim().orEmpty()
        if (pkg.isEmpty()) {
            return JSONObject().put("ok", false).put("reason", "package_required")
        }
        val launchIntent = ctx.packageManager.getLaunchIntentForPackage(pkg)
            ?: return JSONObject().put("ok", false).put("reason", "launch_intent_missing")
        val resolvedLabel = appLabel?.takeIf { it.isNotBlank() }
            ?: GrassBagAccessibilityService.current()?.resolveAppLabel(pkg)
            ?: pkg
        val component = launchIntent.component?.flattenToShortString()

        // Tier 1: Direct privileged `am start --display <id>` (Shizuku Tier-1 Binder ~15ms or Wireless ADB)
        val privChannel = AdbPrivilegeController.activePrivilegeChannel()
        if (component != null && privChannel != "none") {
            val sh = AdbPrivilegeController.execPrivilegedShellSync(
                "am start --display $dispId -f 0x10000000 -n $component",
                timeoutMs = 5_000L
            )
            if (sh.ok) {
                lastLaunchedPackage = pkg
                lastLaunchedLabel = resolvedLabel
                VirtualDisplayMonitorOverlay.getInstance(ctx).updateStatus(
                    actionLabel = "打开「$resolvedLabel」",
                    appLabel = resolvedLabel
                )
                notifyStateChanged()
                return JSONObject()
                    .put("ok", true)
                    .put("opened", resolvedLabel)
                    .put("resolvedPackage", pkg)
                    .put("display", "virtual")
                    .put("displayId", dispId)
                    .put("via", "virtual_$privChannel")
            }
        }

        // Tier 2: Standard Android ActivityOptions.setLaunchDisplayId(dispId) via AccessibilityService
        launchIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        val opts = ActivityOptions.makeBasic().setLaunchDisplayId(dispId).toBundle()
        val launchCtx: Context = GrassBagAccessibilityService.current() ?: ctx
        val err = runCatching { launchCtx.startActivity(launchIntent, opts) }.exceptionOrNull()
        if (err == null) {
            lastLaunchedPackage = pkg
            lastLaunchedLabel = resolvedLabel
            VirtualDisplayMonitorOverlay.getInstance(ctx).updateStatus(
                actionLabel = "打开「$resolvedLabel」",
                appLabel = resolvedLabel
            )
            notifyStateChanged()
            return JSONObject()
                .put("ok", true)
                .put("opened", resolvedLabel)
                .put("resolvedPackage", pkg)
                .put("display", "virtual")
                .put("displayId", dispId)
                .put("via", "virtual_api")
        }
        return JSONObject()
            .put("ok", false)
            .put("reason", "virtual_launch_failed:${err.message ?: err.javaClass.simpleName}")
    }

    /** Moves the currently active virtual-display app onto the physical Display 0 for manual user control. */
    fun bringCurrentAppToMainDisplay(context: Context): Boolean {
        val ctx = context.applicationContext
        val svc = GrassBagAccessibilityService.current()
        val dispId = activeDisplayId()
        val pkg = (if (dispId > Display.DEFAULT_DISPLAY) svc?.currentForegroundPackage(dispId) else null)
            ?.takeIf { it.isNotBlank() && it != ctx.packageName }
            ?: lastLaunchedPackage.takeIf { it.isNotBlank() }
            ?: return false

        val intent = ctx.packageManager.getLaunchIntentForPackage(pkg) ?: return false
        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_REORDER_TO_FRONT)
        val opts = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            ActivityOptions.makeBasic().setLaunchDisplayId(Display.DEFAULT_DISPLAY).toBundle()
        } else {
            null
        }
        val launched = runCatching {
            val launchCtx: Context = svc ?: ctx
            if (opts != null) launchCtx.startActivity(intent, opts) else launchCtx.startActivity(intent)
            true
        }.getOrDefault(false)
        if (!launched) {
            val comp = intent.component?.flattenToShortString() ?: return false
            if (AdbPrivilegeController.activePrivilegeChannel() != "none") {
                return AdbPrivilegeController.execPrivilegedShellSync(
                    "am start --display 0 -f 0x10000000 -n $comp",
                    timeoutMs = 4_000L
                ).ok
            }
        }
        return launched
    }

    // -------------------------------------------------------------------------
    // Fast Input Injection for Virtual Display (sub-5ms Binder -> input -d -> A11y Gesture)
    // -------------------------------------------------------------------------

    private fun setInputEventDisplayId(event: InputEvent, displayId: Int): Boolean {
        if (!inputReflectionAttempted) {
            synchronized(inputReflectionLock) {
                if (!inputReflectionAttempted) {
                    cachedInputSetDisplayId = runCatching {
                        InputEvent::class.java.getMethod("setDisplayId", Int::class.javaPrimitiveType)
                    }.getOrNull()
                    inputReflectionAttempted = true
                }
            }
        }
        val m = cachedInputSetDisplayId ?: return false
        return runCatching {
            m.invoke(event, displayId)
            true
        }.getOrDefault(false)
    }

    /**
     * Injects a single [InputEvent] directly into `system_server`'s `IInputManager` via
     * `ShizukuBinderWrapper` (< 3ms per event, zero shell process fork, never steals Display 0 focus!).
     */
    private fun injectEventDirectViaShizuku(event: InputEvent, displayId: Int): Boolean {
        if (!AdbPrivilegeController.isShizukuAuthorized() || !AdbPrivilegeController.isShizukuHealthy(forceProbe = false)) {
            return false
        }
        if (!setInputEventDisplayId(event, displayId)) return false
        return runCatching {
            val rawBinder = SystemServiceHelper.getSystemService("input") ?: return@runCatching false
            val wrapped = ShizukuBinderWrapper(rawBinder)
            val stubClass = Class.forName("android.hardware.input.IInputManager\$Stub")
            val asInterface = stubClass.getMethod("asInterface", android.os.IBinder::class.java)
            val iInputManager = asInterface.invoke(null, wrapped) ?: return@runCatching false
            val injectMethod = iInputManager.javaClass.getMethod(
                "injectInputEvent",
                InputEvent::class.java,
                Int::class.javaPrimitiveType
            )
            // mode = 2 (INJECT_INPUT_EVENT_MODE_WAIT_FOR_FINISH)
            (injectMethod.invoke(iInputManager, event, 2) as? Boolean) == true
        }.getOrDefault(false)
    }

    fun injectTap(x: Float, y: Float, durationMs: Long = 35L, label: String? = null): JSONObject {
        val dispId = activeDisplayId()
        if (dispId <= Display.DEFAULT_DISPLAY) {
            return JSONObject().put("ok", false).put("reason", "virtual_display_not_active")
        }
        val cx = x.coerceIn(0f, (currentWidth - 1).coerceAtLeast(1).toFloat())
        val cy = y.coerceIn(0f, (currentHeight - 1).coerceAtLeast(1).toFloat())
        val dur = durationMs.coerceIn(25L, 1800L)

        VirtualDisplayMonitorOverlay.peekInstance()?.showTapFx(
            vx = cx,
            vy = cy,
            vWidth = currentWidth,
            vHeight = currentHeight,
            label = label,
            isLongPress = dur >= 350L,
            durationMs = dur
        )

        // Tier 1: Direct Shizuku IInputManager (< 5ms, zero interference with Display 0!)
        val now = SystemClock.uptimeMillis()
        val down = MotionEvent.obtain(now, now, MotionEvent.ACTION_DOWN, cx, cy, 0).apply {
            source = InputDevice.SOURCE_TOUCHSCREEN
        }
        val directDownOk = try {
            injectEventDirectViaShizuku(down, dispId)
        } finally {
            down.recycle()
        }
        if (directDownOk) {
            if (dur > 0L) runCatching { Thread.sleep(dur) }
            val upTime = SystemClock.uptimeMillis()
            val up = MotionEvent.obtain(now, upTime, MotionEvent.ACTION_UP, cx, cy, 0).apply {
                source = InputDevice.SOURCE_TOUCHSCREEN
            }
            val directUpOk = try {
                injectEventDirectViaShizuku(up, dispId)
            } finally {
                up.recycle()
            }
            if (directUpOk) {
                return JSONObject()
                    .put("ok", true)
                    .put("x", cx)
                    .put("y", cy)
                    .put("display", "virtual")
                    .put("displayId", dispId)
                    .put("via", "shizuku_iinput")
            }
        }

        // Tier 2: AccessibilityService GestureDescription.Builder.setDisplayId (API 30+, no Shizuku needed!)
        val svc = GrassBagAccessibilityService.current()
        if (svc != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val a11yRes = svc.executeTapGesture(cx, cy, dur, label, displayId = dispId)
            if (a11yRes.optBoolean("ok", false)) {
                return a11yRes.put("display", "virtual").put("displayId", dispId)
            }
        }

        // Tier 3: Privileged `input -d <id> tap/swipe` (Shizuku Tier-1 Binder / Wireless ADB)
        val channel = AdbPrivilegeController.activePrivilegeChannel()
        if (channel != "none") {
            val xi = cx.toInt()
            val yi = cy.toInt()
            val cmd = if (dur >= 350L) "input -d $dispId swipe $xi $yi $xi $yi $dur" else "input -d $dispId tap $xi $yi"
            val sh = AdbPrivilegeController.execPrivilegedShellSync(cmd, timeoutMs = 4_000L)
            if (sh.ok) {
                return JSONObject()
                    .put("ok", true)
                    .put("x", cx)
                    .put("y", cy)
                    .put("display", "virtual")
                    .put("displayId", dispId)
                    .put("via", "virtual_$channel")
            }
        }
        return JSONObject().put("ok", false).put("reason", "virtual_tap_failed")
    }

    fun injectSwipe(x1: Float, y1: Float, x2: Float, y2: Float, durationMs: Long = 240L): JSONObject {
        val dispId = activeDisplayId()
        if (dispId <= Display.DEFAULT_DISPLAY) {
            return JSONObject().put("ok", false).put("reason", "virtual_display_not_active")
        }
        val maxW = (currentWidth - 1).coerceAtLeast(1).toFloat()
        val maxH = (currentHeight - 1).coerceAtLeast(1).toFloat()
        val cx1 = x1.coerceIn(0f, maxW)
        val cy1 = y1.coerceIn(0f, maxH)
        val cx2 = x2.coerceIn(0f, maxW)
        val cy2 = y2.coerceIn(0f, maxH)
        val dur = durationMs.coerceIn(80L, 1800L)

        VirtualDisplayMonitorOverlay.peekInstance()?.showSwipeFx(
            x1 = cx1, y1 = cy1, x2 = cx2, y2 = cy2,
            vWidth = currentWidth, vHeight = currentHeight, durationMs = dur
        )

        // Tier 1: Direct Shizuku IInputManager smooth multi-step swipe
        if (AdbPrivilegeController.isShizukuAuthorized() && AdbPrivilegeController.isShizukuHealthy(forceProbe = false)) {
            val downTime = SystemClock.uptimeMillis()
            val steps = (dur / 16L).toInt().coerceIn(5, 24)
            val down = MotionEvent.obtain(downTime, downTime, MotionEvent.ACTION_DOWN, cx1, cy1, 0).apply {
                source = InputDevice.SOURCE_TOUCHSCREEN
            }
            val started = try { injectEventDirectViaShizuku(down, dispId) } finally { down.recycle() }
            if (started) {
                val stepSleep = (dur / steps).coerceAtLeast(8L)
                for (i in 1..steps) {
                    runCatching { Thread.sleep(stepSleep) }
                    val frac = i.toFloat() / steps.toFloat()
                    val mx = cx1 + (cx2 - cx1) * frac
                    val my = cy1 + (cy2 - cy1) * frac
                    val ev = MotionEvent.obtain(downTime, SystemClock.uptimeMillis(), MotionEvent.ACTION_MOVE, mx, my, 0).apply {
                        source = InputDevice.SOURCE_TOUCHSCREEN
                    }
                    try { injectEventDirectViaShizuku(ev, dispId) } finally { ev.recycle() }
                }
                val up = MotionEvent.obtain(downTime, SystemClock.uptimeMillis(), MotionEvent.ACTION_UP, cx2, cy2, 0).apply {
                    source = InputDevice.SOURCE_TOUCHSCREEN
                }
                val ended = try { injectEventDirectViaShizuku(up, dispId) } finally { up.recycle() }
                if (ended) {
                    return JSONObject()
                        .put("ok", true)
                        .put("x1", cx1).put("y1", cy1).put("x2", cx2).put("y2", cy2)
                        .put("display", "virtual")
                        .put("displayId", dispId)
                        .put("via", "shizuku_iinput")
                }
            }
        }

        // Tier 2: AccessibilityService multi-display gesture (API 30+)
        val svc = GrassBagAccessibilityService.current()
        if (svc != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val a11yRes = svc.executeSwipeGesture(cx1, cy1, cx2, cy2, dur, displayId = dispId)
            if (a11yRes.optBoolean("ok", false)) {
                return a11yRes.put("display", "virtual").put("displayId", dispId)
            }
        }

        // Tier 3: `input -d <id> swipe`
        val channel = AdbPrivilegeController.activePrivilegeChannel()
        if (channel != "none") {
            val cmd = "input -d $dispId swipe ${cx1.toInt()} ${cy1.toInt()} ${cx2.toInt()} ${cy2.toInt()} $dur"
            val sh = AdbPrivilegeController.execPrivilegedShellSync(cmd, timeoutMs = 4_500L)
            if (sh.ok) {
                return JSONObject()
                    .put("ok", true)
                    .put("x1", cx1).put("y1", cy1).put("x2", cx2).put("y2", cy2)
                    .put("display", "virtual")
                    .put("displayId", dispId)
                    .put("via", "virtual_$channel")
            }
        }
        return JSONObject().put("ok", false).put("reason", "virtual_swipe_failed")
    }

    fun injectSystemKey(action: String): JSONObject {
        val dispId = activeDisplayId()
        if (dispId <= Display.DEFAULT_DISPLAY) {
            return JSONObject().put("ok", false).put("reason", "virtual_display_not_active")
        }
        val norm = action.lowercase()
        val keyCode = when (norm) {
            "back" -> KeyEvent.KEYCODE_BACK
            "home" -> KeyEvent.KEYCODE_HOME
            "recents" -> KeyEvent.KEYCODE_APP_SWITCH
            "enter" -> KeyEvent.KEYCODE_ENTER
            else -> return JSONObject().put("ok", false).put("reason", "unsupported_virtual_key:$action")
        }

        // Tier 1: Direct Shizuku KeyEvent scoped to `displayId` (never presses Back on user's Display 0!)
        val now = SystemClock.uptimeMillis()
        val kDown = KeyEvent(
            now, now, KeyEvent.ACTION_DOWN, keyCode, 0, 0,
            KeyCharacterMap.VIRTUAL_KEYBOARD, 0, 0, InputDevice.SOURCE_KEYBOARD
        )
        if (injectEventDirectViaShizuku(kDown, dispId)) {
            val kUp = KeyEvent(
                now, SystemClock.uptimeMillis(), KeyEvent.ACTION_UP, keyCode, 0, 0,
                KeyCharacterMap.VIRTUAL_KEYBOARD, 0, 0, InputDevice.SOURCE_KEYBOARD
            )
            injectEventDirectViaShizuku(kUp, dispId)
            return JSONObject()
                .put("ok", true)
                .put("action", norm)
                .put("display", "virtual")
                .put("displayId", dispId)
                .put("via", "shizuku_iinput")
        }

        // Tier 2: `input -d <id> keyevent <code>`
        val channel = AdbPrivilegeController.activePrivilegeChannel()
        if (channel != "none") {
            val sh = AdbPrivilegeController.execPrivilegedShellSync("input -d $dispId keyevent $keyCode", timeoutMs = 3_500L)
            if (sh.ok) {
                return JSONObject()
                    .put("ok", true)
                    .put("action", norm)
                    .put("display", "virtual")
                    .put("displayId", dispId)
                    .put("via", "virtual_$channel")
            }
        }

        return JSONObject()
            .put("ok", false)
            .put("reason", "virtual_key_requires_shizuku_or_adb")
            .put("hint", "在虚拟屏上发送返回/主页键需要 Shizuku 或无线 ADB 通道；可改用点击界面内返回按钮。")
    }

    /**
     * Sub-10ms zero-throttle screenshot capture directly from the VirtualDisplay's live TextureView
     * or offscreen ImageReader — completely bypasses `AccessibilityService.takeScreenshot` 1s throttle!
     */
    fun captureScreenshotBase64(maxWidth: Int = 720, quality: Int = 68): JSONObject {
        val dispId = activeDisplayId()
        if (dispId <= Display.DEFAULT_DISPLAY) {
            return JSONObject().put("ok", false).put("reason", "virtual_display_not_active")
        }
        val clampedW = maxWidth.coerceIn(320, 1080)
        val targetW = minOf(clampedW, currentWidth)
        val targetH = ((currentHeight.toFloat() * targetW / currentWidth.coerceAtLeast(1)).toInt()).coerceAtLeast(1)

        var capturedBmp: Bitmap? = null
        val provider = previewBitmapProvider
        if (provider != null) {
            val latch = CountDownLatch(1)
            val ref = AtomicReference<Bitmap?>()
            if (Looper.myLooper() == Looper.getMainLooper()) {
                ref.set(runCatching { provider(targetW, targetH) }.getOrNull())
                latch.countDown()
            } else {
                mainHandler.post {
                    ref.set(runCatching { provider(targetW, targetH) }.getOrNull())
                    latch.countDown()
                }
            }
            runCatching { latch.await(450L, TimeUnit.MILLISECONDS) }
            capturedBmp = ref.get()
        }

        if (capturedBmp == null) {
            // Grab from offscreen ImageReader buffer (waiting briefly if first frame is still flushing)
            if (!frameArrived.get()) {
                runCatching { Thread.sleep(120L) }
            }
            synchronized(lastFrameLock) {
                val latest = lastFrameBitmap
                if (latest != null && !latest.isRecycled) {
                    capturedBmp = if (latest.width > targetW) {
                        Bitmap.createScaledBitmap(latest, targetW, targetH, true)
                    } else {
                        latest.copy(Bitmap.Config.RGB_565, false)
                    }
                }
            }
        }

        if (capturedBmp == null) {
            // Final fallback: Android 11+ AccessibilityService.takeScreenshot(dispId, ...)
            val svc = GrassBagAccessibilityService.current()
            if (svc != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                return svc.captureScreenshotBase64(maxWidth = clampedW, quality = quality, displayId = dispId)
            }
            return JSONObject().put("ok", false).put("reason", "virtual_frame_not_ready")
        }

        return try {
            val w = capturedBmp.width
            val h = capturedBmp.height
            val baos = ByteArrayOutputStream(49152)
            capturedBmp.compress(Bitmap.CompressFormat.JPEG, quality.coerceIn(35, 90), baos)
            val bytes = baos.toByteArray()
            val b64 = Base64.encodeToString(bytes, Base64.NO_WRAP)
            val svc = GrassBagAccessibilityService.current()
            val fgPkg = svc?.currentForegroundPackage(dispId)?.takeIf { it.isNotBlank() } ?: lastLaunchedPackage.ifBlank { "unknown" }
            val fgLabel = svc?.resolveAppLabel(fgPkg) ?: lastLaunchedLabel.ifBlank { fgPkg }
            JSONObject()
                .put("ok", true)
                .put("display", "virtual")
                .put("displayId", dispId)
                .put("package", fgPkg)
                .put("appLabel", fgLabel)
                .put("mimeType", "image/jpeg")
                .put("width", w)
                .put("height", h)
                .put("base64", b64)
        } finally {
            if (!capturedBmp.isRecycled) capturedBmp.recycle()
        }
    }
}
