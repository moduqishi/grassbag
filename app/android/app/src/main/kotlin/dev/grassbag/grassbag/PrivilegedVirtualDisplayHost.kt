package dev.grassbag.grassbag

import android.annotation.SuppressLint
import android.app.ActivityManager
import android.app.ActivityOptions
import android.app.PendingIntent
import android.content.ComponentName
import android.content.ContentProvider
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.database.Cursor
import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import android.hardware.input.InputManager
import android.net.Uri
import android.os.Binder
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.HandlerThread
import android.os.IBinder
import android.os.IInterface
import android.os.Looper
import android.os.Parcel
import android.os.Process
import android.os.SystemClock
import android.util.Log
import android.view.Display
import android.view.InputDevice
import android.view.InputEvent
import android.view.KeyCharacterMap
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.Surface
import androidx.annotation.Keep
import androidx.annotation.RequiresApi
import androidx.core.net.toUri
import rikka.shizuku.Shizuku
import java.io.FileOutputStream
import java.lang.reflect.InvocationTargetException
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference
import java.util.concurrent.locks.ReentrantLock
import kotlin.concurrent.withLock
import kotlin.system.exitProcess

/**
 * Privileged Android Virtual Display Isolation Architecture for GrassBag.
 *
 * Root problem solved:
 * Creating a [VirtualDisplay] from an unprivileged app UID cannot acquire `FLAG_TRUSTED`,
 * `FLAG_OWN_FOCUS`, `FLAG_STEAL_TOP_FOCUS_DISABLED`, or kernel-honored `FLAG_DESTROY_CONTENT_ON_REMOVAL`.
 * Without those flags, Android's `ActivityTaskManagerService` (`TaskLaunchParamsModifier`) reparents
 * child Activities, `singleTask` launches, and multi-activity transitions onto `Display.DEFAULT_DISPLAY`
 * (the user's physical main screen), turning the virtual screen black and wedging background control.
 *
 * This module runs [PrivilegedVirtualDisplayCore] inside `UID 2000` (`com.android.shell`) or `UID 0`
 * (`root`) via either:
 *  1. Shizuku / Sui `UserService` ([PrivilegedVirtualDisplayService]), or
 *  2. Persistent `app_process` daemon ([PrivilegedVirtualDisplayMain]) bootstrapped over Wireless ADB
 *     or Shizuku Rish and connected back via [PrivilegedDisplayBridgeProvider] with a one-time
 *     256-bit token + `UID 2000/0` check so real `Surface` (`IGraphicBufferProducer`) and sub-2ms
 *     `MotionEvent`/`KeyEvent` transactions run directly over native Binder at 60fps.
 */
interface IPrivilegedVirtualDisplayHost : IInterface {
    fun call(request: Bundle): Bundle

    abstract class Stub : Binder(), IPrivilegedVirtualDisplayHost {
        init {
            attachInterface(this, DESCRIPTOR)
        }

        override fun asBinder(): IBinder = this

        override fun onTransact(code: Int, data: Parcel, reply: Parcel?, flags: Int): Boolean {
            if (code == TXN_CALL) {
                data.enforceInterface(DESCRIPTOR)
                val req = data.readBundle(javaClass.classLoader) ?: Bundle()
                val res = call(req)
                reply?.writeNoException()
                reply?.writeBundle(res)
                return true
            }
            return super.onTransact(code, data, reply, flags)
        }

        private class Proxy(private val remote: IBinder) : IPrivilegedVirtualDisplayHost {
            override fun asBinder(): IBinder = remote

            override fun call(request: Bundle): Bundle {
                val data = Parcel.obtain()
                val reply = Parcel.obtain()
                try {
                    data.writeInterfaceToken(DESCRIPTOR)
                    data.writeBundle(request)
                    val ok = remote.transact(TXN_CALL, data, reply, 0)
                    if (!ok) {
                        return Bundle().apply {
                            putBoolean(PrivDispProto.KEY_OK, false)
                            putString(PrivDispProto.KEY_ERROR, "binder_transact_rejected")
                        }
                    }
                    reply.readException()
                    return reply.readBundle(javaClass.classLoader) ?: Bundle()
                } finally {
                    reply.recycle()
                    data.recycle()
                }
            }
        }

        companion object {
            const val DESCRIPTOR = "dev.grassbag.grassbag.IPrivilegedVirtualDisplayHost"
            const val TXN_CALL = IBinder.FIRST_CALL_TRANSACTION

            fun asInterface(binder: IBinder?): IPrivilegedVirtualDisplayHost? {
                if (binder == null) return null
                val local = binder.queryLocalInterface(DESCRIPTOR)
                return if (local is IPrivilegedVirtualDisplayHost) local else Proxy(binder)
            }
        }
    }
}

internal object PrivDispProto {
    const val PROTOCOL_VERSION = 2

    const val KEY_OP = "op"
    const val KEY_OK = "ok"
    const val KEY_ERROR = "error"
    const val KEY_DETAIL = "detail"
    const val KEY_VERSION = "version"
    const val KEY_HOST_UID = "hostUid"
    const val KEY_DISPLAY_ID = "displayId"
    const val KEY_DISPLAY_VALID = "displayValid"
    const val KEY_DISPLAY_STATE = "displayState"
    const val KEY_WIDTH = "width"
    const val KEY_HEIGHT = "height"
    const val KEY_DPI = "dpi"
    const val KEY_SURFACE = "surface"
    const val KEY_CLIENT_TOKEN = "clientToken"
    const val KEY_FLAGS_MASK = "flagsMask"
    const val KEY_IME_HIDDEN = "imeHidden"
    const val KEY_PACKAGE = "package"
    const val KEY_COMPONENT = "component"
    const val KEY_URI = "uri"
    const val KEY_IS_URL = "isUrl"
    const val KEY_TOP_PACKAGE = "topPackage"
    const val KEY_TOP_ACTIVITY = "topActivity"
    const val KEY_ALL_PACKAGES = "allPackages"
    const val KEY_TASK_COUNT = "taskCount"
    const val KEY_MAIN_TOP_PACKAGE = "mainTopPackage"
    const val KEY_VIA = "via"

    const val KEY_MOTION_ACTION = "motionAction"
    const val KEY_DOWN_TIME = "downTime"
    const val KEY_EVENT_TIME = "eventTime"
    const val KEY_X = "x"
    const val KEY_Y = "y"
    const val KEY_X2 = "x2"
    const val KEY_Y2 = "y2"
    const val KEY_DURATION_MS = "durationMs"
    const val KEY_KEY_CODE = "keyCode"

    const val OP_PROBE = "probe"
    const val OP_CREATE_DISPLAY = "create_display"
    const val OP_SET_SURFACE = "set_surface"
    const val OP_QUERY_STATE = "query_state"
    const val OP_LAUNCH = "launch"
    const val OP_INJECT_TAP = "inject_tap"
    const val OP_INJECT_SWIPE = "inject_swipe"
    const val OP_INJECT_MOTION = "inject_motion"
    const val OP_INJECT_KEY = "inject_key"
    const val OP_RELEASE_DISPLAY = "release_display"
    const val OP_DESTROY = "destroy"
}

/**
 * Core privileged display & input engine running inside `UID 2000` (`shell`) or `UID 0` (`root`).
 */
internal class PrivilegedVirtualDisplayCore(
    private val baseContext: Context,
    private val onClientDied: (() -> Unit)? = null
) {
    companion object {
        private const val TAG = "GBPrivVDispCore"
        private const val DISPLAY_IME_POLICY_HIDE = 2
        private const val INJECT_MODE_WAIT_FOR_FINISH = 2
        private const val INJECT_MODE_ASYNC = 0

        // Required DisplayManager flags for strict multi-activity & focus isolation.
        private val REQUIRED_FLAG_FIELDS = listOf(
            "VIRTUAL_DISPLAY_FLAG_PUBLIC",
            "VIRTUAL_DISPLAY_FLAG_OWN_CONTENT_ONLY",
            "VIRTUAL_DISPLAY_FLAG_SUPPORTS_TOUCH",
            "VIRTUAL_DISPLAY_FLAG_DESTROY_CONTENT_ON_REMOVAL",
            "VIRTUAL_DISPLAY_FLAG_TRUSTED",
            "VIRTUAL_DISPLAY_FLAG_OWN_FOCUS"
        )
        private const val OPTIONAL_STEAL_TOP_FOCUS_DISABLED_FIELD =
            "VIRTUAL_DISPLAY_FLAG_STEAL_TOP_FOCUS_DISABLED"

        fun resolveTrustedIsolatedDisplayFlags(): Int {
            var bits = 0
            for (fieldName in REQUIRED_FLAG_FIELDS) {
                val value = DisplayManager::class.java.getDeclaredField(fieldName).apply {
                    isAccessible = true
                }.getInt(null)
                bits = bits or value
            }
            // Android 12+ / 13+ defines VIRTUAL_DISPLAY_FLAG_STEAL_TOP_FOCUS_DISABLED (1 shl 16)
            // so touching or launching inside the virtual display can never steal top focus from Display 0.
            runCatching {
                val noSteal = DisplayManager::class.java
                    .getDeclaredField(OPTIONAL_STEAL_TOP_FOCUS_DISABLED_FIELD)
                    .apply { isAccessible = true }
                    .getInt(null)
                bits = bits or noSteal
            }
            return bits
        }
    }

    private val lock = ReentrantLock()
    private val callbackThread = HandlerThread("gb-priv-vdisp-cb").apply { start() }
    private val callbackHandler = Handler(callbackThread.looper)

    private val privilegedContext: Context by lazy {
        if (Process.myUid() == Process.SHELL_UID) {
            runCatching {
                baseContext.createPackageContext("com.android.shell", Context.CONTEXT_IGNORE_SECURITY)
            }.getOrDefault(baseContext)
        } else {
            baseContext
        }
    }

    private val displayManager: DisplayManager by lazy {
        privilegedContext.getSystemService(DisplayManager::class.java)
    }

    private val activityManager: ActivityManager? by lazy {
        privilegedContext.getSystemService(ActivityManager::class.java)
    }

    private val inputManager: InputManager? by lazy {
        privilegedContext.getSystemService(InputManager::class.java)
    }

    @Volatile
    private var cachedSetDisplayIdMethod: java.lang.reflect.Method? = null

    @Volatile
    private var cachedInjectInputMethod: java.lang.reflect.Method? = null

    @Volatile
    private var cachedAtmsService: Any? = null

    @Volatile
    private var cachedRootTasksMethod: java.lang.reflect.Method? = null

    @Volatile
    private var cachedRemoveTaskMethod: java.lang.reflect.Method? = null

    private val runningTaskDisplayIdField by lazy {
        runCatching {
            ActivityManager.RunningTaskInfo::class.java.getField("displayId")
        }.getOrNull()
    }

    @SuppressLint("PrivateApi")
    private fun ensureAtmsReflection(): Pair<Any?, java.lang.reflect.Method?> {
        var svc = cachedAtmsService
        var query = cachedRootTasksMethod
        if (svc == null || query == null) {
            svc = runCatching {
                Class.forName("android.app.ActivityTaskManager").getMethod("getService").invoke(null)
            }.getOrNull()
            val iface = runCatching { Class.forName("android.app.IActivityTaskManager") }.getOrNull()
            query = runCatching {
                iface?.getMethod("getAllRootTaskInfosOnDisplay", Int::class.javaPrimitiveType)
            }.getOrNull()
            if (cachedRemoveTaskMethod == null) {
                cachedRemoveTaskMethod = runCatching {
                    iface?.getMethod("removeTask", Int::class.javaPrimitiveType)
                }.getOrNull()
            }
            cachedAtmsService = svc
            cachedRootTasksMethod = query
        }
        return svc to query
    }

    @Volatile
    private var virtualDisplay: VirtualDisplay? = null

    @Volatile
    private var ownedDisplayId: Int = Display.INVALID_DISPLAY

    @Volatile
    private var width: Int = 720

    @Volatile
    private var height: Int = 1560

    @Volatile
    private var densityDpi: Int = 320

    private var clientToken: IBinder? = null
    private var clientDeathRecipient: IBinder.DeathRecipient? = null

    fun hasBoundClientToken(): Boolean = lock.withLock {
        val token = clientToken ?: return@withLock false
        runCatching { token.isBinderAlive && token.pingBinder() }.getOrDefault(false)
    }

    fun handle(request: Bundle): Bundle {
        val op = request.getString(PrivDispProto.KEY_OP).orEmpty()
        return try {
            when (op) {
                PrivDispProto.OP_PROBE -> handleProbe()
                PrivDispProto.OP_CREATE_DISPLAY -> lock.withLock { handleCreateDisplay(request) }
                PrivDispProto.OP_SET_SURFACE -> lock.withLock { handleSetSurface(request) }
                PrivDispProto.OP_QUERY_STATE -> handleQueryState(request)
                PrivDispProto.OP_LAUNCH -> lock.withLock { handleLaunch(request) }
                PrivDispProto.OP_INJECT_TAP -> handleInjectTap(request)
                PrivDispProto.OP_INJECT_SWIPE -> handleInjectSwipe(request)
                PrivDispProto.OP_INJECT_MOTION -> handleInjectMotion(request)
                PrivDispProto.OP_INJECT_KEY -> handleInjectKey(request)
                PrivDispProto.OP_RELEASE_DISPLAY -> lock.withLock { handleReleaseDisplay() }
                PrivDispProto.OP_DESTROY -> {
                    lock.withLock { releaseDisplayLocked(destroyCallbackThread = true) }
                    Bundle().apply { putBoolean(PrivDispProto.KEY_OK, true) }
                }
                else -> errorBundle("unknown_op", op)
            }
        } catch (t: Throwable) {
            val unwrapped = (t as? InvocationTargetException)?.targetException ?: t
            Log.w(TAG, "Op $op failed: ${unwrapped.javaClass.simpleName}: ${unwrapped.message}")
            errorBundle(
                code = when (unwrapped) {
                    is SecurityException -> "security_exception"
                    is IllegalArgumentException -> "illegal_argument"
                    else -> "host_exception"
                },
                detail = "${unwrapped.javaClass.simpleName}: ${unwrapped.message}"
            )
        }
    }

    private fun handleProbe(): Bundle {
        val flags = runCatching { resolveTrustedIsolatedDisplayFlags() }.getOrDefault(0)
        return Bundle().apply {
            putBoolean(PrivDispProto.KEY_OK, flags != 0)
            putInt(PrivDispProto.KEY_VERSION, PrivDispProto.PROTOCOL_VERSION)
            putInt(PrivDispProto.KEY_HOST_UID, Process.myUid())
            putInt(PrivDispProto.KEY_FLAGS_MASK, flags)
            if (flags == 0) putString(PrivDispProto.KEY_ERROR, "trusted_flags_unavailable")
        }
    }

    @Suppress("DEPRECATION")
    private fun <T : android.os.Parcelable> Bundle.readParcelableCompat(key: String, clazz: Class<T>): T? =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            getParcelable(key, clazz)
        } else {
            getParcelable(key)
        }

    private fun bindClientTokenLocked(token: IBinder?) {
        if (token == null || token === clientToken) return
        unlinkClientTokenLocked()
        val recipient = IBinder.DeathRecipient {
            Log.w(TAG, "GrassBag client process died; releasing isolated virtual display immediately")
            runCatching {
                lock.withLock { releaseDisplayLocked(destroyCallbackThread = true) }
            }
            onClientDied?.invoke()
        }
        if (runCatching { token.linkToDeath(recipient, 0) }.isSuccess) {
            clientToken = token
            clientDeathRecipient = recipient
        }
    }

    private fun unlinkClientTokenLocked() {
        val prevToken = clientToken
        val prevRec = clientDeathRecipient
        clientToken = null
        clientDeathRecipient = null
        if (prevToken != null && prevRec != null) {
            runCatching { prevToken.unlinkToDeath(prevRec, 0) }
        }
    }

    private fun handleCreateDisplay(request: Bundle): Bundle {
        bindClientTokenLocked(request.getBinder(PrivDispProto.KEY_CLIENT_TOKEN))
        val surface = request.readParcelableCompat(PrivDispProto.KEY_SURFACE, Surface::class.java)
            ?: return errorBundle("missing_surface", "Producer Surface is required")
        if (!surface.isValid) {
            return errorBundle("invalid_surface", "Producer Surface is not valid")
        }
        val reqW = request.getInt(PrivDispProto.KEY_WIDTH, 720).coerceIn(360, 1440)
        val reqH = request.getInt(PrivDispProto.KEY_HEIGHT, 1560).coerceIn(640, 3200)
        val reqDpi = request.getInt(PrivDispProto.KEY_DPI, 320).coerceIn(120, 640)

        // Tear down any previous display cleanly before creating a fresh one.
        if (virtualDisplay != null) {
            releaseDisplayLocked(destroyCallbackThread = false)
        }

        val flags = try {
            resolveTrustedIsolatedDisplayFlags()
        } catch (t: Throwable) {
            return errorBundle("trusted_flags_unsupported", t.message)
        }

        val vd = displayManager.createVirtualDisplay(
            "GrassBagIsolatedScreen",
            reqW,
            reqH,
            reqDpi,
            surface,
            flags,
            object : VirtualDisplay.Callback() {},
            callbackHandler
        ) ?: return errorBundle("create_virtual_display_null", "DisplayManager returned null")

        val disp = vd.display
        val dispId = disp?.takeIf { it.isValid }?.displayId ?: Display.INVALID_DISPLAY
        if (dispId <= Display.DEFAULT_DISPLAY) {
            runCatching { vd.release() }
            return errorBundle("invalid_display_id", "Allocated displayId=$dispId")
        }

        val imeHidden = applyHideImePolicy(dispId)
        width = reqW
        height = reqH
        densityDpi = reqDpi
        ownedDisplayId = dispId
        virtualDisplay = vd

        Log.i(
            TAG,
            "Created trusted isolated VirtualDisplay id=$dispId ${reqW}x${reqH}@${reqDpi}dpi " +
                "uid=${Process.myUid()} flags=0x${Integer.toHexString(flags)} imeHidden=$imeHidden"
        )

        return Bundle().apply {
            putBoolean(PrivDispProto.KEY_OK, true)
            putInt(PrivDispProto.KEY_DISPLAY_ID, dispId)
            putInt(PrivDispProto.KEY_HOST_UID, Process.myUid())
            putInt(PrivDispProto.KEY_FLAGS_MASK, flags)
            putBoolean(PrivDispProto.KEY_IME_HIDDEN, imeHidden)
        }
    }

    private fun handleSetSurface(request: Bundle): Bundle {
        val vd = virtualDisplay ?: return errorBundle("display_missing")
        val targetId = request.getInt(PrivDispProto.KEY_DISPLAY_ID, ownedDisplayId)
        if (targetId != ownedDisplayId || ownedDisplayId <= Display.DEFAULT_DISPLAY) {
            return errorBundle("display_mismatch")
        }
        val surface = request.readParcelableCompat(PrivDispProto.KEY_SURFACE, Surface::class.java)
        if (surface != null && !surface.isValid) {
            return errorBundle("invalid_surface")
        }
        vd.surface = surface
        return Bundle().apply {
            putBoolean(PrivDispProto.KEY_OK, true)
            putInt(PrivDispProto.KEY_DISPLAY_ID, ownedDisplayId)
        }
    }

    private data class DisplayTaskSnapshot(
        val taskIds: List<Int>,
        val topPackage: String?,
        val topActivity: String?,
        val allPackages: ArrayList<String>
    )

    private fun inspectTasksOnDisplay(displayId: Int): DisplayTaskSnapshot {
        val packages = LinkedHashSet<String>()
        val taskIds = ArrayList<Int>(4)
        var topPkg: String? = null
        var topAct: String? = null

        val (atms, method) = ensureAtmsReflection()
        if (atms != null && method != null) {
            val rows = runCatching { method.invoke(atms, displayId) as? List<*> }.getOrNull()
            if (rows != null) {
                for (row in rows) {
                    if (row == null) continue
                    val cls = row.javaClass
                    val rowDisp = runCatching { cls.getField("displayId").getInt(row) }.getOrDefault(displayId)
                    if (rowDisp != displayId) continue
                    val visible = runCatching { cls.getField("visible").getBoolean(row) }
                        .recoverCatching { cls.getField("isVisible").getBoolean(row) }
                        .getOrDefault(true)
                    val topComp = runCatching { cls.getField("topActivity").get(row) as? ComponentName }.getOrNull()
                    val baseComp = runCatching { cls.getField("baseActivity").get(row) as? ComponentName }.getOrNull()
                    val taskId = runCatching { cls.getField("taskId").getInt(row) }.getOrDefault(-1)
                    if (taskId > 0) taskIds.add(taskId)
                    val pkg = topComp?.packageName ?: baseComp?.packageName
                    if (!pkg.isNullOrBlank()) {
                        if (topPkg == null && (visible || rows.size == 1)) {
                            topPkg = pkg
                            topAct = topComp?.flattenToShortString()
                        }
                        packages.add(pkg)
                    }
                    // Also capture childTaskNames if present so multi-activity root stacks are covered.
                    if (topPkg == null && !pkg.isNullOrBlank()) {
                        topPkg = pkg
                        topAct = topComp?.flattenToShortString()
                    }
                }
                if (topPkg != null || rows.isEmpty()) {
                    return DisplayTaskSnapshot(taskIds, topPkg, topAct, ArrayList(packages))
                }
            }
        }

        // Fallback to ActivityManager.getRunningTasks(50) when ATMS reflection differs on custom ROMs.
        val dispField = runningTaskDisplayIdField
        val am = activityManager
        if (am != null && dispField != null) {
            @Suppress("DEPRECATION")
            val running = runCatching { am.getRunningTasks(50) }.getOrNull().orEmpty()
            for (info in running) {
                val d = runCatching { dispField.getInt(info) }.getOrDefault(-1)
                if (d != displayId) continue
                @Suppress("DEPRECATION")
                val tId = runCatching {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) info.taskId else info.id
                }.getOrDefault(-1)
                if (tId > 0) taskIds.add(tId)
                val pkg = info.topActivity?.packageName ?: info.baseActivity?.packageName
                if (!pkg.isNullOrBlank()) {
                    if (topPkg == null) {
                        topPkg = pkg
                        topAct = info.topActivity?.flattenToShortString()
                    }
                    packages.add(pkg)
                }
            }
        }
        return DisplayTaskSnapshot(taskIds, topPkg, topAct, ArrayList(packages))
    }

    private fun handleQueryState(request: Bundle): Bundle {
        val (currentOwnedId, vd) = lock.withLock { ownedDisplayId to virtualDisplay }
        val targetId = request.getInt(PrivDispProto.KEY_DISPLAY_ID, currentOwnedId)
        val disp = vd?.display
        val valid = disp != null && targetId > Display.DEFAULT_DISPLAY &&
            targetId == currentOwnedId && disp.displayId == targetId && disp.isValid
        if (!valid) {
            return Bundle().apply {
                putBoolean(PrivDispProto.KEY_OK, true)
                putBoolean(PrivDispProto.KEY_DISPLAY_VALID, false)
                putInt(PrivDispProto.KEY_DISPLAY_ID, targetId)
            }
        }
        val snap = inspectTasksOnDisplay(targetId)
        val mainSnap = inspectTasksOnDisplay(Display.DEFAULT_DISPLAY)
        return Bundle().apply {
            putBoolean(PrivDispProto.KEY_OK, true)
            putBoolean(PrivDispProto.KEY_DISPLAY_VALID, true)
            putInt(PrivDispProto.KEY_DISPLAY_ID, targetId)
            putInt(PrivDispProto.KEY_DISPLAY_STATE, disp!!.state)
            putInt(PrivDispProto.KEY_TASK_COUNT, snap.taskIds.size)
            if (snap.topPackage != null) putString(PrivDispProto.KEY_TOP_PACKAGE, snap.topPackage)
            if (snap.topActivity != null) putString(PrivDispProto.KEY_TOP_ACTIVITY, snap.topActivity)
            putStringArrayList(PrivDispProto.KEY_ALL_PACKAGES, snap.allPackages)
            if (mainSnap.topPackage != null) {
                putString(PrivDispProto.KEY_MAIN_TOP_PACKAGE, mainSnap.topPackage)
            }
        }
    }

    @RequiresApi(Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
    private fun backgroundActivityStartAllowMode(): Int =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.BAKLAVA) {
            ActivityOptions.MODE_BACKGROUND_ACTIVITY_START_ALLOW_ALWAYS
        } else {
            @Suppress("DEPRECATION")
            ActivityOptions.MODE_BACKGROUND_ACTIVITY_START_ALLOWED
        }

    private fun handleLaunch(request: Bundle): Bundle {
        val vd = virtualDisplay ?: return errorBundle("display_missing")
        val disp = vd.display ?: return errorBundle("display_invalid")
        val dispId = disp.displayId
        val reqDispId = request.getInt(PrivDispProto.KEY_DISPLAY_ID, dispId)
        if (!disp.isValid || dispId <= Display.DEFAULT_DISPLAY || reqDispId != dispId) {
            return errorBundle("display_mismatch")
        }

        val targetPkg = request.getString(PrivDispProto.KEY_PACKAGE).orEmpty().trim()
        val compStr = request.getString(PrivDispProto.KEY_COMPONENT).orEmpty().trim()
        val uriStr = request.getString(PrivDispProto.KEY_URI).orEmpty().trim()
        val isUrl = request.getBoolean(PrivDispProto.KEY_IS_URL, uriStr.isNotEmpty())
        if (targetPkg.isEmpty()) return errorBundle("missing_package")

        // Ensure IME stays hidden on the virtual display across every app launch.
        applyHideImePolicy(dispId)

        val intent = if (isUrl && uriStr.isNotEmpty()) {
            Intent(Intent.ACTION_VIEW, uriStr.toUri()).apply {
                if (compStr.isNotEmpty()) {
                    ComponentName.unflattenFromString(compStr)?.let { component = it }
                } else {
                    setPackage(targetPkg)
                }
            }
        } else {
            val resolved = runCatching {
                privilegedContext.packageManager.getLaunchIntentForPackage(targetPkg)
            }.getOrNull() ?: if (compStr.isNotEmpty()) {
                val cn = ComponentName.unflattenFromString(compStr)
                if (cn != null) {
                    Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER).setComponent(cn)
                } else null
            } else null
            resolved ?: return errorBundle("launch_intent_missing", targetPkg)
        }

        // NEW_TASK | MULTIPLE_TASK ensures an app already paused in Recents on Display 0 spawns/focuses
        // an isolated task on the virtual display rather than pulling Display 0's task to the front!
        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_MULTIPLE_TASK)

        val options = ActivityOptions.makeBasic().apply {
            launchDisplayId = dispId
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                runCatching {
                    setPendingIntentBackgroundActivityStartMode(backgroundActivityStartAllowMode())
                }
            }
        }

        var via = "privileged_pending_intent"
        var pending: PendingIntent? = null
        val piLaunched = try {
            val dispCtx = privilegedContext.createDisplayContext(disp)
            val creatorBundle = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.VANILLA_ICE_CREAM) {
                runCatching {
                    ActivityOptions.makeBasic()
                        .setPendingIntentCreatorBackgroundActivityStartMode(backgroundActivityStartAllowMode())
                        .toBundle()
                }.getOrNull()
            } else {
                null
            }
            pending = if (creatorBundle != null) {
                PendingIntent.getActivity(
                    dispCtx,
                    (dispId * 31 + targetPkg.hashCode()) and 0x7FFFFFFF,
                    intent,
                    PendingIntent.FLAG_ONE_SHOT or PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
                    creatorBundle
                )
            } else {
                PendingIntent.getActivity(
                    dispCtx,
                    (dispId * 31 + targetPkg.hashCode()) and 0x7FFFFFFF,
                    intent,
                    PendingIntent.FLAG_ONE_SHOT or PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
                )
            }
            pending?.send(privilegedContext, 0, null, null, null, null, options.toBundle())
            pending != null
        } catch (t: Throwable) {
            Log.w(TAG, "PendingIntent launch fallback for $targetPkg on display $dispId: ${t.message}")
            false
        } finally {
            runCatching { pending?.cancel() }
        }

        if (!piLaunched) {
            via = "privileged_context_start"
            val dispCtx = privilegedContext.createDisplayContext(disp)
            dispCtx.startActivity(intent, options.toBundle())
        }

        val snap = inspectTasksOnDisplay(dispId)
        val mainSnap = inspectTasksOnDisplay(Display.DEFAULT_DISPLAY)
        return Bundle().apply {
            putBoolean(PrivDispProto.KEY_OK, true)
            putInt(PrivDispProto.KEY_DISPLAY_ID, dispId)
            putString(PrivDispProto.KEY_VIA, via)
            if (snap.topPackage != null) putString(PrivDispProto.KEY_TOP_PACKAGE, snap.topPackage)
            putStringArrayList(PrivDispProto.KEY_ALL_PACKAGES, snap.allPackages)
            if (mainSnap.topPackage != null) {
                putString(PrivDispProto.KEY_MAIN_TOP_PACKAGE, mainSnap.topPackage)
            }
        }
    }

    /**
     * Runs exclusively inside the `shell`-uid (`UID 2000`) or `root`-uid (`UID 0`) privileged
     * process (Shizuku `UserService` or `app_process`), where ART's app-sandbox hidden-API
     * restriction that Lint models for `targetSdk` does not apply.
     */
    @SuppressLint("BlockedPrivateApi", "PrivateApi")
    private fun injectEventToOwnedDisplay(
        event: InputEvent,
        expectedDisplayId: Int,
        waitForFinish: Boolean = true
    ): Boolean {
        val disp = virtualDisplay?.display ?: return false
        val dispId = disp.displayId
        if (!disp.isValid || dispId <= Display.DEFAULT_DISPLAY || dispId != expectedDisplayId) {
            return false
        }
        val setter = cachedSetDisplayIdMethod ?: runCatching {
            InputEvent::class.java.getDeclaredMethod("setDisplayId", Int::class.javaPrimitiveType).apply {
                isAccessible = true
            }.also { cachedSetDisplayIdMethod = it }
        }.getOrNull() ?: return false
        val injector = cachedInjectInputMethod ?: runCatching {
            InputManager::class.java.getMethod(
                "injectInputEvent",
                InputEvent::class.java,
                Int::class.javaPrimitiveType
            ).also { cachedInjectInputMethod = it }
        }.getOrNull() ?: return false
        val im = inputManager ?: return false
        setter.invoke(event, dispId)
        val mode = if (waitForFinish) INJECT_MODE_WAIT_FOR_FINISH else INJECT_MODE_ASYNC
        val accepted = injector.invoke(im, event, mode) as? Boolean ?: false
        return if (waitForFinish) accepted else true
    }

    private fun handleInjectTap(request: Bundle): Bundle {
        val dispId = request.getInt(PrivDispProto.KEY_DISPLAY_ID, ownedDisplayId)
        val x = request.getFloat(PrivDispProto.KEY_X, 0f).coerceIn(0f, (width - 1).coerceAtLeast(1).toFloat())
        val y = request.getFloat(PrivDispProto.KEY_Y, 0f).coerceIn(0f, (height - 1).coerceAtLeast(1).toFloat())
        val dur = request.getLong(PrivDispProto.KEY_DURATION_MS, 45L).coerceIn(20L, 2_200L)

        val downTime = SystemClock.uptimeMillis()
        val down = MotionEvent.obtain(downTime, downTime, MotionEvent.ACTION_DOWN, x, y, 0).apply {
            source = InputDevice.SOURCE_TOUCHSCREEN
        }
        val downOk = try {
            injectEventToOwnedDisplay(down, dispId, waitForFinish = true)
        } finally {
            down.recycle()
        }
        if (!downOk) return errorBundle("inject_down_rejected")

        if (dur > 0L) {
            try {
                Thread.sleep(dur)
            } catch (_: InterruptedException) {
                val cancel = MotionEvent.obtain(downTime, SystemClock.uptimeMillis(), MotionEvent.ACTION_CANCEL, x, y, 0).apply {
                    source = InputDevice.SOURCE_TOUCHSCREEN
                }
                try {
                    injectEventToOwnedDisplay(cancel, dispId, waitForFinish = false)
                } finally {
                    cancel.recycle()
                }
                Thread.currentThread().interrupt()
                return errorBundle("interrupted")
            }
        }

        val up = MotionEvent.obtain(downTime, SystemClock.uptimeMillis(), MotionEvent.ACTION_UP, x, y, 0).apply {
            source = InputDevice.SOURCE_TOUCHSCREEN
        }
        val upOk = try {
            injectEventToOwnedDisplay(up, dispId, waitForFinish = true)
        } finally {
            up.recycle()
        }
        if (!upOk) return errorBundle("inject_up_rejected")

        return Bundle().apply {
            putBoolean(PrivDispProto.KEY_OK, true)
            putInt(PrivDispProto.KEY_DISPLAY_ID, dispId)
            putString(PrivDispProto.KEY_VIA, "privileged_input_manager")
        }
    }

    private fun handleInjectSwipe(request: Bundle): Bundle {
        val dispId = request.getInt(PrivDispProto.KEY_DISPLAY_ID, ownedDisplayId)
        val maxW = (width - 1).coerceAtLeast(1).toFloat()
        val maxH = (height - 1).coerceAtLeast(1).toFloat()
        val x1 = request.getFloat(PrivDispProto.KEY_X, 0f).coerceIn(0f, maxW)
        val y1 = request.getFloat(PrivDispProto.KEY_Y, 0f).coerceIn(0f, maxH)
        val x2 = request.getFloat(PrivDispProto.KEY_X2, x1).coerceIn(0f, maxW)
        val y2 = request.getFloat(PrivDispProto.KEY_Y2, y1).coerceIn(0f, maxH)
        val dur = request.getLong(PrivDispProto.KEY_DURATION_MS, 240L).coerceIn(60L, 2_200L)
        val steps = (dur / 14L).toInt().coerceIn(6, 36)
        val stepSleep = (dur / steps).coerceAtLeast(6L)

        val downTime = SystemClock.uptimeMillis()
        val down = MotionEvent.obtain(downTime, downTime, MotionEvent.ACTION_DOWN, x1, y1, 0).apply {
            source = InputDevice.SOURCE_TOUCHSCREEN
        }
        val downOk = try {
            injectEventToOwnedDisplay(down, dispId, waitForFinish = true)
        } finally {
            down.recycle()
        }
        if (!downOk) return errorBundle("inject_swipe_down_rejected")

        fun sendCancel(cx: Float, cy: Float) {
            val cancel = MotionEvent.obtain(
                downTime,
                SystemClock.uptimeMillis(),
                MotionEvent.ACTION_CANCEL,
                cx,
                cy,
                0
            ).apply {
                source = InputDevice.SOURCE_TOUCHSCREEN
            }
            try {
                runCatching { injectEventToOwnedDisplay(cancel, dispId, waitForFinish = false) }
            } finally {
                cancel.recycle()
            }
        }

        var lastX = x1
        var lastY = y1
        for (i in 1 until steps) {
            try {
                Thread.sleep(stepSleep)
            } catch (_: InterruptedException) {
                sendCancel(lastX, lastY)
                Thread.currentThread().interrupt()
                return errorBundle("interrupted")
            }
            val t = i.toFloat() / steps.toFloat()
            val mx = x1 + (x2 - x1) * t
            val my = y1 + (y2 - y1) * t
            val move = MotionEvent.obtain(downTime, SystemClock.uptimeMillis(), MotionEvent.ACTION_MOVE, mx, my, 0).apply {
                source = InputDevice.SOURCE_TOUCHSCREEN
            }
            val moveOk = try {
                injectEventToOwnedDisplay(move, dispId, waitForFinish = true)
            } finally {
                move.recycle()
            }
            if (!moveOk) {
                sendCancel(mx, my)
                return errorBundle("inject_swipe_move_rejected")
            }
            lastX = mx
            lastY = my
        }

        try {
            Thread.sleep(stepSleep)
        } catch (_: InterruptedException) {
            sendCancel(lastX, lastY)
            Thread.currentThread().interrupt()
            return errorBundle("interrupted")
        }
        val up = MotionEvent.obtain(downTime, SystemClock.uptimeMillis(), MotionEvent.ACTION_UP, x2, y2, 0).apply {
            source = InputDevice.SOURCE_TOUCHSCREEN
        }
        val upOk = try {
            injectEventToOwnedDisplay(up, dispId, waitForFinish = true)
        } finally {
            up.recycle()
        }
        if (!upOk) {
            sendCancel(x2, y2)
            return errorBundle("inject_swipe_up_rejected")
        }

        return Bundle().apply {
            putBoolean(PrivDispProto.KEY_OK, true)
            putInt(PrivDispProto.KEY_DISPLAY_ID, dispId)
            putString(PrivDispProto.KEY_VIA, "privileged_input_manager")
        }
    }

    /**
     * Real-time 1:1 streaming MotionEvent injection used when the user enters interactive
     * Takeover ("接管") inside the floating mini-phone window.
     */
    private fun handleInjectMotion(request: Bundle): Bundle {
        val dispId = request.getInt(PrivDispProto.KEY_DISPLAY_ID, ownedDisplayId)
        val action = request.getInt(PrivDispProto.KEY_MOTION_ACTION, MotionEvent.ACTION_CANCEL)
        val maxW = (width - 1).coerceAtLeast(1).toFloat()
        val maxH = (height - 1).coerceAtLeast(1).toFloat()
        val x = request.getFloat(PrivDispProto.KEY_X, 0f).coerceIn(0f, maxW)
        val y = request.getFloat(PrivDispProto.KEY_Y, 0f).coerceIn(0f, maxH)
        val now = SystemClock.uptimeMillis()
        val rawDown = request.getLong(PrivDispProto.KEY_DOWN_TIME, now)
        val rawEvent = request.getLong(PrivDispProto.KEY_EVENT_TIME, now)
        val delta = (rawEvent - rawDown).coerceIn(0L, 60_000L)
        val downTime = (now - delta).coerceAtLeast(1L)
        val ev = MotionEvent.obtain(downTime, now, action, x, y, 0).apply {
            source = InputDevice.SOURCE_TOUCHSCREEN
        }
        val ok = try {
            // Use async mode on intermediate MOVE events for silky 60/120Hz user drag responsiveness.
            val wait = action != MotionEvent.ACTION_MOVE
            injectEventToOwnedDisplay(ev, dispId, waitForFinish = wait)
        } finally {
            ev.recycle()
        }
        return if (ok) {
            Bundle().apply {
                putBoolean(PrivDispProto.KEY_OK, true)
                putInt(PrivDispProto.KEY_DISPLAY_ID, dispId)
            }
        } else {
            errorBundle("inject_motion_rejected")
        }
    }

    private fun handleInjectKey(request: Bundle): Bundle {
        val dispId = request.getInt(PrivDispProto.KEY_DISPLAY_ID, ownedDisplayId)
        val keyCode = request.getInt(PrivDispProto.KEY_KEY_CODE, 0)
        if (keyCode <= 0) return errorBundle("invalid_key_code")
        val now = SystemClock.uptimeMillis()
        val down = KeyEvent(
            now,
            now,
            KeyEvent.ACTION_DOWN,
            keyCode,
            0,
            0,
            KeyCharacterMap.VIRTUAL_KEYBOARD,
            0,
            0,
            InputDevice.SOURCE_KEYBOARD
        )
        if (!injectEventToOwnedDisplay(down, dispId, waitForFinish = true)) {
            return errorBundle("inject_key_down_rejected")
        }
        val up = KeyEvent(
            now,
            SystemClock.uptimeMillis(),
            KeyEvent.ACTION_UP,
            keyCode,
            0,
            0,
            KeyCharacterMap.VIRTUAL_KEYBOARD,
            0,
            0,
            InputDevice.SOURCE_KEYBOARD
        )
        if (!injectEventToOwnedDisplay(up, dispId, waitForFinish = true)) {
            return errorBundle("inject_key_up_rejected")
        }
        return Bundle().apply {
            putBoolean(PrivDispProto.KEY_OK, true)
            putInt(PrivDispProto.KEY_DISPLAY_ID, dispId)
            putString(PrivDispProto.KEY_VIA, "privileged_input_manager")
        }
    }

    private fun handleReleaseDisplay(): Bundle {
        val prevId = releaseDisplayLocked(destroyCallbackThread = false)
        return Bundle().apply {
            putBoolean(PrivDispProto.KEY_OK, true)
            putInt(PrivDispProto.KEY_DISPLAY_ID, prevId)
        }
    }

    private fun releaseDisplayLocked(destroyCallbackThread: Boolean): Int {
        val prevId = ownedDisplayId
        val vd = virtualDisplay
        ownedDisplayId = Display.INVALID_DISPLAY
        virtualDisplay = null

        if (prevId > Display.DEFAULT_DISPLAY) {
            // Proactively remove root tasks hosted on this virtual display before & during release
            // so even non-compliant OEM ROMs never attempt to reparent tasks onto Display 0.
            val snap = runCatching { inspectTasksOnDisplay(prevId) }.getOrNull()
            val (atms, _) = ensureAtmsReflection()
            val rm = cachedRemoveTaskMethod
            if (snap != null && atms != null && rm != null) {
                for (taskId in snap.taskIds) {
                    runCatching { rm.invoke(atms, taskId) }
                }
            }
        }

        runCatching { vd?.surface = null }
        runCatching { vd?.release() }

        if (prevId > Display.DEFAULT_DISPLAY) {
            val deadline = SystemClock.uptimeMillis() + 650L
            while (SystemClock.uptimeMillis() < deadline) {
                val remaining = runCatching { inspectTasksOnDisplay(prevId).taskIds.isEmpty() }.getOrDefault(true)
                if (remaining) break
                runCatching { Thread.sleep(35L) }
            }
        }

        if (destroyCallbackThread) {
            unlinkClientTokenLocked()
            runCatching { callbackThread.quitSafely() }
        }
        return prevId
    }

    @SuppressLint("PrivateApi")
    private fun applyHideImePolicy(displayId: Int): Boolean = runCatching {
        val sm = Class.forName("android.os.ServiceManager")
        val binder = sm.getMethod("getService", String::class.java).invoke(null, "window") as? IBinder
            ?: return@runCatching false
        val wm = Class.forName("android.view.IWindowManager\$Stub")
            .getMethod("asInterface", IBinder::class.java)
            .invoke(null, binder) ?: return@runCatching false
        wm.javaClass
            .getMethod("setDisplayImePolicy", Int::class.javaPrimitiveType, Int::class.javaPrimitiveType)
            .invoke(wm, displayId, DISPLAY_IME_POLICY_HIDE)
        true
    }.getOrDefault(false)

    private fun errorBundle(code: String, detail: String? = null): Bundle = Bundle().apply {
        putBoolean(PrivDispProto.KEY_OK, false)
        putString(PrivDispProto.KEY_ERROR, code)
        if (!detail.isNullOrBlank()) putString(PrivDispProto.KEY_DETAIL, detail)
    }
}

/**
 * Shizuku / Sui UserService entry point instantiated inside `UID 2000` (`shell`) or `UID 0` (`root`).
 */
@Keep
class PrivilegedVirtualDisplayService(context: Context) : IPrivilegedVirtualDisplayHost.Stub() {
    companion object {
        // Reserved Shizuku / Sui UserService destroy transaction code (API 13.1.5).
        private const val SHIZUKU_DESTROY_TRANSACTION = 16777115
    }

    private val appUid: Int = context.applicationInfo.uid
    private val core = PrivilegedVirtualDisplayCore(context)

    private fun assertCallerAuthorized() {
        val caller = Binder.getCallingUid()
        if (caller != appUid && caller != Process.myUid() && caller != Process.ROOT_UID && caller != Process.SHELL_UID) {
            throw SecurityException("Unauthorized caller UID $caller")
        }
    }

    override fun onTransact(code: Int, data: Parcel, reply: Parcel?, flags: Int): Boolean {
        if (code == SHIZUKU_DESTROY_TRANSACTION) {
            assertCallerAuthorized()
            data.enforceInterface(DESCRIPTOR)
            runCatching {
                core.handle(Bundle().apply { putString(PrivDispProto.KEY_OP, PrivDispProto.OP_DESTROY) })
            }
            exitProcess(0)
        }
        return super.onTransact(code, data, reply, flags)
    }

    override fun call(request: Bundle): Bundle {
        assertCallerAuthorized()
        return core.handle(request)
    }
}

/**
 * `app_process` entry point for Wireless Debugging ADB (and Shizuku Rish fallback).
 * Publishes its live [IBinder] directly back to GrassBag's [PrivilegedDisplayBridgeProvider]
 * so `Surface` (`IGraphicBufferProducer`) and input injection run over native Android Binder.
 */
@Keep
object PrivilegedVirtualDisplayMain {
    private const val TAG = "GBPrivVDispMain"

    @JvmStatic
    @SuppressLint("PrivateApi")
    fun main(args: Array<String>) {
        if (args.size < 3) {
            System.err.println("Usage: PrivilegedVirtualDisplayMain <authority> <token> <appUid>")
            exitProcess(2)
        }
        val authority = args[0]
        val token = args[1]
        val expectedAppUid = args[2].toIntOrNull() ?: -1
        if (expectedAppUid <= 0) exitProcess(2)

        if (Looper.myLooper() == null) {
            @Suppress("DEPRECATION")
            Looper.prepareMainLooper()
        }
        val sysContext = resolveSystemContext()
        val mainLooper = Looper.getMainLooper()

        val core = PrivilegedVirtualDisplayCore(sysContext) {
            mainLooper?.quitSafely()
            Process.killProcess(Process.myPid())
        }

        val binderStub = object : IPrivilegedVirtualDisplayHost.Stub() {
            override fun call(request: Bundle): Bundle {
                val caller = Binder.getCallingUid()
                if (caller != expectedAppUid && caller != Process.myUid()) {
                    throw SecurityException("Unauthorized caller UID $caller")
                }
                val resp = core.handle(request)
                if (request.getString(PrivDispProto.KEY_OP) == PrivDispProto.OP_DESTROY) {
                    Handler(Looper.getMainLooper()).postDelayed({
                        mainLooper?.quitSafely()
                        Process.killProcess(Process.myPid())
                    }, 60L)
                }
                return resp
            }
        }

        val published = publishBinderToApp(sysContext, authority, token, binderStub)
        if (!published) {
            Log.e(TAG, "Failed to publish privileged display binder to $authority")
            runCatching {
                core.handle(Bundle().apply { putString(PrivDispProto.KEY_OP, PrivDispProto.OP_DESTROY) })
            }
            exitProcess(3)
        }

        // Safety self-destruct if the app never binds a clientToken within 25s.
        Handler(Looper.getMainLooper()).postDelayed({
            if (!core.hasBoundClientToken()) {
                Log.w(TAG, "No clientToken bound within 25s; self-destructing privileged display daemon")
                runCatching {
                    core.handle(Bundle().apply { putString(PrivDispProto.KEY_OP, PrivDispProto.OP_DESTROY) })
                }
                mainLooper?.quitSafely()
                Process.killProcess(Process.myPid())
            }
        }, 25_000L)

        runCatching { Looper.loop() }
        runCatching {
            core.handle(Bundle().apply { putString(PrivDispProto.KEY_OP, PrivDispProto.OP_DESTROY) })
        }
        Process.killProcess(Process.myPid())
    }

    private fun publishBinderToApp(
        sysContext: Context,
        authority: String,
        token: String,
        binder: IBinder
    ): Boolean = runCatching {
        val uri = "content://$authority".toUri()
        val extras = Bundle().apply {
            putBinder(PrivilegedDisplayBridgeProvider.EXTRA_HOST_BINDER, binder)
            putInt(PrivilegedDisplayBridgeProvider.EXTRA_HOST_UID, Process.myUid())
            putInt(PrivilegedDisplayBridgeProvider.EXTRA_HOST_PID, Process.myPid())
        }
        val reply = sysContext.contentResolver.call(
            uri,
            PrivilegedDisplayBridgeProvider.METHOD_PUBLISH_BINDER,
            token,
            extras
        )
        reply?.getBoolean(PrivDispProto.KEY_OK, false) == true
    }.onFailure { err ->
        try {
            FileOutputStream(java.io.FileDescriptor.err).write(
                ("GB_VDISP_PUBLISH_ERR: ${err.javaClass.simpleName}: ${err.message}\n").toByteArray()
            )
        } catch (_: Throwable) {}
    }.getOrDefault(false)

    @SuppressLint("PrivateApi")
    private fun resolveSystemContext(): Context {
        val activityThreadClass = Class.forName("android.app.ActivityThread")
        val thread = activityThreadClass.getMethod("systemMain").invoke(null)
        return activityThreadClass.getMethod("getSystemContext").invoke(thread) as Context
    }
}

/**
 * System-permission-gated (`android.permission.DUMP`) ContentProvider used solely to receive
 * the one-time authenticated [IBinder] handshake from [PrivilegedVirtualDisplayMain] when
 * running via Wireless Debugging ADB or Shizuku Rish.
 */
@Keep
class PrivilegedDisplayBridgeProvider : ContentProvider() {
    companion object {
        const val METHOD_PUBLISH_BINDER = "publishHostBinder"
        const val EXTRA_HOST_BINDER = "hostBinder"
        const val EXTRA_HOST_UID = "hostUid"
        const val EXTRA_HOST_PID = "hostPid"

        fun authority(context: Context): String = "${context.packageName}.vdisp.bridge"
    }

    override fun onCreate(): Boolean = true

    override fun call(method: String, arg: String?, extras: Bundle?): Bundle {
        if (method != METHOD_PUBLISH_BINDER) {
            return Bundle().apply { putBoolean(PrivDispProto.KEY_OK, false) }
        }
        val callerUid = Binder.getCallingUid()
        if (callerUid != Process.SHELL_UID && callerUid != Process.ROOT_UID && callerUid != Process.SYSTEM_UID) {
            throw SecurityException("PrivilegedDisplayBridgeProvider rejects UID $callerUid")
        }
        val binder = extras?.getBinder(EXTRA_HOST_BINDER)
            ?: return Bundle().apply { putBoolean(PrivDispProto.KEY_OK, false) }
        val accepted = PrivilegedVirtualDisplayClient.onBridgeBinderPublished(
            token = arg.orEmpty(),
            binder = binder,
            callerUid = callerUid
        )
        return Bundle().apply { putBoolean(PrivDispProto.KEY_OK, accepted) }
    }

    override fun query(
        uri: Uri,
        projection: Array<out String>?,
        selection: String?,
        selectionArgs: Array<out String>?,
        sortOrder: String?
    ): Cursor? = null

    override fun getType(uri: Uri): String? = null
    override fun insert(uri: Uri, values: ContentValues?): Uri? = null
    override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?): Int = 0
    override fun update(uri: Uri, values: ContentValues?, selection: String?, selectionArgs: Array<out String>?): Int = 0
}

/**
 * App-side client managing the lifecycle of our privileged `UID 2000`/`UID 0` VirtualDisplay host
 * across Shizuku `UserService`, Shizuku Rish `app_process`, and Wireless ADB `app_process`.
 */
internal object PrivilegedVirtualDisplayClient {
    private const val TAG = "GBPrivVDispClient"

    data class DisplayHostState(
        val displayValid: Boolean,
        val displayId: Int,
        val displayState: Int,
        val taskCount: Int,
        val topPackage: String?,
        val topActivity: String?,
        val allPackages: List<String>,
        val mainTopPackage: String?
    )

    data class CreateOutcome(
        val ok: Boolean,
        val displayId: Int,
        val channelTier: String,
        val hostUid: Int = -1,
        val imeHidden: Boolean = false,
        val error: String? = null
    )

    private class ActiveSession(
        val host: IPrivilegedVirtualDisplayHost,
        val tier: String,
        val hostUid: Int,
        val shizukuArgs: Shizuku.UserServiceArgs? = null,
        val shizukuConn: ServiceConnection? = null
    ) {
        val alive = AtomicBoolean(true)
    }

    private class PendingHandshake(val token: String) {
        val latch = CountDownLatch(1)
        val consumed = AtomicBoolean(false)
        @Volatile var binder: IBinder? = null
        @Volatile var callerUid: Int = -1
    }

    private val connectLock = ReentrantLock()
    private val mainHandler = Handler(Looper.getMainLooper())
    private val clientDeathToken: IBinder = Binder()
    private val secureRandom = SecureRandom()
    private val bgLauncher = Executors.newCachedThreadPool { r ->
        Thread(r, "gb-priv-vdisp-boot").apply { isDaemon = true }
    }

    @Volatile
    private var activeSession: ActiveSession? = null

    @Volatile
    private var pendingHandshake: PendingHandshake? = null

    @Volatile
    private var onRemoteDiedListener: (() -> Unit)? = null

    fun setOnRemoteDiedListener(listener: (() -> Unit)?) {
        onRemoteDiedListener = listener
    }

    fun isConnected(): Boolean {
        val s = activeSession ?: return false
        return s.alive.get() && runCatching { s.host.asBinder().pingBinder() }.getOrDefault(false)
    }

    fun currentTier(): String? = activeSession?.takeIf { isConnected() }?.tier

    internal fun onBridgeBinderPublished(token: String, binder: IBinder, callerUid: Int): Boolean {
        val pending = pendingHandshake ?: return false
        if (token.isEmpty()) return false
        val matches = MessageDigest.isEqual(
            pending.token.toByteArray(Charsets.UTF_8),
            token.toByteArray(Charsets.UTF_8)
        )
        if (!matches) return false
        if (!pending.consumed.compareAndSet(false, true)) return false
        pending.binder = binder
        pending.callerUid = callerUid
        if (pendingHandshake === pending) {
            pendingHandshake = null
        }
        pending.latch.countDown()
        return true
    }

    fun createTrustedDisplay(
        context: Context,
        width: Int,
        height: Int,
        densityDpi: Int,
        producerSurface: Surface
    ): CreateOutcome {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            // Never block main thread during Binder/ADB bootstrap; caller runs on daemon worker or UI offload.
            val ref = AtomicReference<CreateOutcome>()
            val latch = CountDownLatch(1)
            bgLauncher.execute {
                ref.set(createTrustedDisplayInternal(context.applicationContext, width, height, densityDpi, producerSurface))
                latch.countDown()
            }
            return if (runCatching { latch.await(8_500L, TimeUnit.MILLISECONDS) }.getOrDefault(false)) {
                ref.get() ?: CreateOutcome(false, Display.INVALID_DISPLAY, "failed", error = "虚拟屏特权服务启动失败")
            } else {
                CreateOutcome(false, Display.INVALID_DISPLAY, "timeout", error = "虚拟屏特权服务连接超时")
            }
        }
        return createTrustedDisplayInternal(context.applicationContext, width, height, densityDpi, producerSurface)
    }

    private fun createTrustedDisplayInternal(
        appContext: Context,
        width: Int,
        height: Int,
        densityDpi: Int,
        producerSurface: Surface
    ): CreateOutcome = connectLock.withLock {
        val session = ensureConnectedLocked(appContext)
            ?: return@withLock CreateOutcome(
                ok = false,
                displayId = Display.INVALID_DISPLAY,
                channelTier = "privilege_required",
                error = buildMissingPrivilegeGuidance()
            )

        val req = Bundle().apply {
            putString(PrivDispProto.KEY_OP, PrivDispProto.OP_CREATE_DISPLAY)
            putBinder(PrivDispProto.KEY_CLIENT_TOKEN, clientDeathToken)
            putParcelable(PrivDispProto.KEY_SURFACE, producerSurface)
            putInt(PrivDispProto.KEY_WIDTH, width)
            putInt(PrivDispProto.KEY_HEIGHT, height)
            putInt(PrivDispProto.KEY_DPI, densityDpi)
        }
        val res = runCatching { session.host.call(req) }.getOrElse { err ->
            Log.w(TAG, "createTrustedDisplay Binder call failed; retrying fresh connection once: ${err.message}")
            disconnectSessionLocked(session, destroyProcess = true)
            val retrySession = ensureConnectedLocked(appContext)
                ?: return@withLock CreateOutcome(
                    ok = false,
                    displayId = Display.INVALID_DISPLAY,
                    channelTier = "privilege_required",
                    error = buildMissingPrivilegeGuidance()
                )
            runCatching { retrySession.host.call(req) }.getOrNull()
        } ?: return@withLock CreateOutcome(
            ok = false,
            displayId = Display.INVALID_DISPLAY,
            channelTier = "failed",
            error = "特权虚拟屏进程通信中断，请重试"
        )

        if (!res.getBoolean(PrivDispProto.KEY_OK, false)) {
            val code = res.getString(PrivDispProto.KEY_ERROR).orEmpty()
            val detail = res.getString(PrivDispProto.KEY_DETAIL).orEmpty()
            return@withLock CreateOutcome(
                ok = false,
                displayId = Display.INVALID_DISPLAY,
                channelTier = "failed",
                error = "系统拒绝创建受信任隔离虚拟屏（$code${if (detail.isNotEmpty()) ": $detail" else ""}）"
            )
        }

        val dispId = res.getInt(PrivDispProto.KEY_DISPLAY_ID, Display.INVALID_DISPLAY)
        val current = activeSession ?: session
        CreateOutcome(
            ok = dispId > Display.DEFAULT_DISPLAY,
            displayId = dispId,
            channelTier = current.tier,
            hostUid = res.getInt(PrivDispProto.KEY_HOST_UID, current.hostUid),
            imeHidden = res.getBoolean(PrivDispProto.KEY_IME_HIDDEN, false)
        )
    }

    private fun buildMissingPrivilegeGuidance(): String {
        val shizukuAuth = AdbPrivilegeController.isShizukuAuthorized()
        return if (shizukuAuth) {
            "Shizuku 服务当前无响应（可能被系统后台冻结），请打开 Shizuku 重新启动服务，或在「手机操控设置」中连接无线调试后再开启虚拟屏"
        } else {
            "稳定隔离虚拟屏需要 Shizuku 或无线调试 ADB 授权（防止应用跳回主屏与黑屏），请先在「手机操控设置」开启 Shizuku 或无线调试配对"
        }
    }

    private fun ensureConnectedLocked(context: Context): ActiveSession? {
        activeSession?.let { existing ->
            if (existing.alive.get() && runCatching { existing.host.asBinder().pingBinder() }.getOrDefault(false)) {
                val probe = runCatching {
                    existing.host.call(Bundle().apply { putString(PrivDispProto.KEY_OP, PrivDispProto.OP_PROBE) })
                }.getOrNull()
                if (probe?.getBoolean(PrivDispProto.KEY_OK, false) == true) {
                    return existing
                }
            }
            disconnectSessionLocked(existing, destroyProcess = true)
        }

        // Path 1: Shizuku / Sui UserService (fastest, zero shell command, direct Binder)
        if (AdbPrivilegeController.isShizukuAuthorized() && AdbPrivilegeController.isShizukuHealthy(forceProbe = false)) {
            connectViaShizukuUserServiceLocked(context)?.let { session ->
                activeSession = session
                return session
            }
            // Fallback 1b: Shizuku Rish `app_process` + ContentProvider Binder handshake (handles SDK 37 UserService quirks!)
            connectViaAppProcessHandshakeLocked(context, preferShizukuRish = true)?.let { session ->
                activeSession = session
                return session
            }
        }

        // Path 2: Connected local Wireless Debugging ADB `app_process` + ContentProvider Binder handshake
        connectViaAppProcessHandshakeLocked(context, preferShizukuRish = false)?.let { session ->
            activeSession = session
            return session
        }

        return null
    }

    @Suppress("DEPRECATION")
    private fun connectViaShizukuUserServiceLocked(context: Context): ActiveSession? {
        val pkgInfo = runCatching {
            context.packageManager.getPackageInfo(context.packageName, 0)
        }.getOrNull()
        val ver = ((pkgInfo?.versionCode ?: 1) * 10) + PrivDispProto.PROTOCOL_VERSION
        val args = Shizuku.UserServiceArgs(ComponentName(context, PrivilegedVirtualDisplayService::class.java))
            .tag("gb_isolated_vdisplay")
            .processNameSuffix("vdisplay")
            .version(ver)
            .daemon(false)

        val latch = CountDownLatch(1)
        val connectedBinder = AtomicReference<IBinder?>(null)
        val boundIssued = AtomicBoolean(false)
        val timedOut = AtomicBoolean(false)

        val conn = object : ServiceConnection {
            override fun onServiceConnected(name: ComponentName?, service: IBinder?) {
                if (timedOut.get()) {
                    unbindShizukuServiceOnMain(args, this)
                    return
                }
                if (service != null && service.pingBinder()) {
                    connectedBinder.compareAndSet(null, service)
                    latch.countDown()
                    if (timedOut.get()) {
                        unbindShizukuServiceOnMain(args, this)
                    }
                }
            }

            override fun onServiceDisconnected(name: ComponentName?) {
                val cur = activeSession
                if (cur?.shizukuConn === this && cur.alive.compareAndSet(true, false)) {
                    activeSession = null
                    onRemoteDiedListener?.invoke()
                }
            }
        }

        mainHandler.post {
            if (timedOut.get()) {
                latch.countDown()
                return@post
            }
            runCatching {
                boundIssued.set(true)
                Shizuku.bindUserService(args, conn)
            }.onFailure {
                latch.countDown()
            }
            if (timedOut.get()) {
                unbindShizukuServiceOnMain(args, conn)
            }
        }

        val got = runCatching { latch.await(4_200L, TimeUnit.MILLISECONDS) }.getOrDefault(false)
        val binder = if (got) connectedBinder.get() else null
        if (!got || binder == null) {
            timedOut.set(true)
            if (boundIssued.get() || connectedBinder.get() != null) {
                unbindShizukuServiceOnMain(args, conn)
            }
            return null
        }

        val host = IPrivilegedVirtualDisplayHost.Stub.asInterface(binder) ?: run {
            unbindShizukuServiceOnMain(args, conn)
            return null
        }
        val probe = runCatching {
            host.call(Bundle().apply { putString(PrivDispProto.KEY_OP, PrivDispProto.OP_PROBE) })
        }.getOrNull()
        if (probe?.getBoolean(PrivDispProto.KEY_OK, false) != true ||
            probe.getInt(PrivDispProto.KEY_VERSION, 0) != PrivDispProto.PROTOCOL_VERSION
        ) {
            unbindShizukuServiceOnMain(args, conn)
            return null
        }

        val hostUid = probe.getInt(PrivDispProto.KEY_HOST_UID, 2000)
        val tier = if (hostUid == Process.ROOT_UID) "trusted_root_shizuku" else "trusted_shell_shizuku"
        val session = ActiveSession(host, tier, hostUid, args, conn)
        attachDeathWatcher(binder, session)
        Log.i(TAG, "Bound PrivilegedVirtualDisplayService via Shizuku (uid=$hostUid tier=$tier)")
        return session
    }

    private fun connectViaAppProcessHandshakeLocked(
        context: Context,
        preferShizukuRish: Boolean
    ): ActiveSession? {
        val activeChannel = AdbPrivilegeController.activePrivilegeChannel()
        if (!preferShizukuRish && activeChannel != "wireless_adb" && activeChannel != "shizuku") {
            return null
        }

        val tokenBytes = ByteArray(24)
        secureRandom.nextBytes(tokenBytes)
        val token = tokenBytes.joinToString("") { "%02x".format(it) }
        val handshake = PendingHandshake(token)
        pendingHandshake = handshake

        try {
            val appInfo = context.applicationInfo
            val apkPaths = buildList {
                add(appInfo.sourceDir)
                appInfo.splitSourceDirs?.let { addAll(it) }
            }.filter { it.isNotBlank() }
            if (apkPaths.isEmpty()) return null

            val classpath = apkPaths.joinToString(":")
            val authority = PrivilegedDisplayBridgeProvider.authority(context)
            val appUid = appInfo.uid
            val entryClass = PrivilegedVirtualDisplayMain::class.java.name
            // Background daemon spawn returns immediately while app_process calls ContentProvider.call!
            val cmd = "CLASSPATH='${classpath.replace("'", "'\\''")}' " +
                "/system/bin/app_process /system/bin $entryClass '$authority' '$token' '$appUid' " +
                "</dev/null >/dev/null 2>&1 &"

            bgLauncher.execute {
                if (preferShizukuRish) {
                    AdbPrivilegeController.execViaShizukuSync(cmd, timeoutMs = 4_500L)
                } else {
                    AdbPrivilegeController.execPrivilegedShellSync(cmd, timeoutMs = 6_500L)
                }
            }

            val published = runCatching { handshake.latch.await(5_500L, TimeUnit.MILLISECONDS) }.getOrDefault(false)
            if (!published) {
                if (!handshake.consumed.compareAndSet(false, true)) {
                    runCatching { handshake.latch.await(200L, TimeUnit.MILLISECONDS) }
                    handshake.binder?.let { lateBinder ->
                        runCatching {
                            IPrivilegedVirtualDisplayHost.Stub.asInterface(lateBinder)?.call(
                                Bundle().apply { putString(PrivDispProto.KEY_OP, PrivDispProto.OP_DESTROY) }
                            )
                        }
                    }
                }
                return null
            }
            val binder = handshake.binder
            if (binder == null || !runCatching { binder.pingBinder() }.getOrDefault(false)) {
                return null
            }

            val host = IPrivilegedVirtualDisplayHost.Stub.asInterface(binder) ?: return null
            val probe = runCatching {
                host.call(Bundle().apply { putString(PrivDispProto.KEY_OP, PrivDispProto.OP_PROBE) })
            }.getOrNull()
            if (probe?.getBoolean(PrivDispProto.KEY_OK, false) != true ||
                probe.getInt(PrivDispProto.KEY_VERSION, 0) != PrivDispProto.PROTOCOL_VERSION
            ) {
                runCatching { host.call(Bundle().apply { putString(PrivDispProto.KEY_OP, PrivDispProto.OP_DESTROY) }) }
                return null
            }

            val hostUid = probe.getInt(PrivDispProto.KEY_HOST_UID, handshake.callerUid)
            val tier = if (preferShizukuRish) "trusted_shell_rish" else "trusted_shell_adb"
            val session = ActiveSession(host, tier, hostUid)
            attachDeathWatcher(binder, session)
            Log.i(TAG, "Connected PrivilegedVirtualDisplayMain via app_process (uid=$hostUid tier=$tier)")
            return session
        } finally {
            handshake.consumed.set(true)
            if (pendingHandshake === handshake) {
                pendingHandshake = null
            }
        }
    }

    private fun attachDeathWatcher(binder: IBinder, session: ActiveSession) {
        runCatching {
            binder.linkToDeath({
                if (session.alive.compareAndSet(true, false)) {
                    if (activeSession === session) {
                        activeSession = null
                    }
                    Log.w(TAG, "Privileged virtual display host binder died (tier=${session.tier})")
                    onRemoteDiedListener?.invoke()
                }
            }, 0)
        }
    }

    private fun unbindShizukuServiceOnMain(args: Shizuku.UserServiceArgs, conn: ServiceConnection) {
        mainHandler.post {
            // Shizuku 13.1.5 requires detaching local callback cache (remove=false) before remove=true.
            runCatching { Shizuku.unbindUserService(args, conn, false) }
            runCatching { Shizuku.unbindUserService(args, conn, true) }
        }
    }

    private fun disconnectSessionLocked(session: ActiveSession, destroyProcess: Boolean) {
        session.alive.set(false)
        if (activeSession === session) {
            activeSession = null
        }
        if (destroyProcess) {
            runCatching {
                session.host.call(Bundle().apply { putString(PrivDispProto.KEY_OP, PrivDispProto.OP_DESTROY) })
            }
        } else {
            runCatching {
                session.host.call(Bundle().apply { putString(PrivDispProto.KEY_OP, PrivDispProto.OP_RELEASE_DISPLAY) })
            }
        }
        if (destroyProcess && session.shizukuArgs != null && session.shizukuConn != null) {
            unbindShizukuServiceOnMain(session.shizukuArgs, session.shizukuConn)
        }
    }

    fun setSurface(displayId: Int, surface: Surface?): Boolean {
        val s = activeSession?.takeIf { isConnected() } ?: return false
        val res = runCatching {
            s.host.call(
                Bundle().apply {
                    putString(PrivDispProto.KEY_OP, PrivDispProto.OP_SET_SURFACE)
                    putInt(PrivDispProto.KEY_DISPLAY_ID, displayId)
                    if (surface != null) putParcelable(PrivDispProto.KEY_SURFACE, surface)
                }
            )
        }.getOrNull()
        return res?.getBoolean(PrivDispProto.KEY_OK, false) == true
    }

    fun queryDisplayState(displayId: Int): DisplayHostState? {
        val s = activeSession?.takeIf { isConnected() } ?: return null
        val res = runCatching {
            s.host.call(
                Bundle().apply {
                    putString(PrivDispProto.KEY_OP, PrivDispProto.OP_QUERY_STATE)
                    putInt(PrivDispProto.KEY_DISPLAY_ID, displayId)
                }
            )
        }.getOrNull() ?: return null
        if (!res.getBoolean(PrivDispProto.KEY_OK, false)) return null
        return DisplayHostState(
            displayValid = res.getBoolean(PrivDispProto.KEY_DISPLAY_VALID, false),
            displayId = res.getInt(PrivDispProto.KEY_DISPLAY_ID, displayId),
            displayState = res.getInt(PrivDispProto.KEY_DISPLAY_STATE, Display.STATE_UNKNOWN),
            taskCount = res.getInt(PrivDispProto.KEY_TASK_COUNT, 0),
            topPackage = res.getString(PrivDispProto.KEY_TOP_PACKAGE),
            topActivity = res.getString(PrivDispProto.KEY_TOP_ACTIVITY),
            allPackages = res.getStringArrayList(PrivDispProto.KEY_ALL_PACKAGES)?.toList().orEmpty(),
            mainTopPackage = res.getString(PrivDispProto.KEY_MAIN_TOP_PACKAGE)
        )
    }

    fun launchOnDisplay(
        displayId: Int,
        targetPackage: String,
        component: ComponentName?,
        uri: Uri?,
        isUrl: Boolean
    ): Bundle? {
        val s = activeSession?.takeIf { isConnected() } ?: return null
        return runCatching {
            s.host.call(
                Bundle().apply {
                    putString(PrivDispProto.KEY_OP, PrivDispProto.OP_LAUNCH)
                    putInt(PrivDispProto.KEY_DISPLAY_ID, displayId)
                    putString(PrivDispProto.KEY_PACKAGE, targetPackage)
                    if (component != null) putString(PrivDispProto.KEY_COMPONENT, component.flattenToShortString())
                    if (uri != null) putString(PrivDispProto.KEY_URI, uri.toString())
                    putBoolean(PrivDispProto.KEY_IS_URL, isUrl)
                }
            )
        }.getOrNull()
    }

    fun injectTap(displayId: Int, x: Float, y: Float, durationMs: Long): Boolean {
        val s = activeSession?.takeIf { isConnected() } ?: return false
        val res = runCatching {
            s.host.call(
                Bundle().apply {
                    putString(PrivDispProto.KEY_OP, PrivDispProto.OP_INJECT_TAP)
                    putInt(PrivDispProto.KEY_DISPLAY_ID, displayId)
                    putFloat(PrivDispProto.KEY_X, x)
                    putFloat(PrivDispProto.KEY_Y, y)
                    putLong(PrivDispProto.KEY_DURATION_MS, durationMs)
                }
            )
        }.getOrNull()
        return res?.getBoolean(PrivDispProto.KEY_OK, false) == true
    }

    fun injectSwipe(displayId: Int, x1: Float, y1: Float, x2: Float, y2: Float, durationMs: Long): Boolean {
        val s = activeSession?.takeIf { isConnected() } ?: return false
        val res = runCatching {
            s.host.call(
                Bundle().apply {
                    putString(PrivDispProto.KEY_OP, PrivDispProto.OP_INJECT_SWIPE)
                    putInt(PrivDispProto.KEY_DISPLAY_ID, displayId)
                    putFloat(PrivDispProto.KEY_X, x1)
                    putFloat(PrivDispProto.KEY_Y, y1)
                    putFloat(PrivDispProto.KEY_X2, x2)
                    putFloat(PrivDispProto.KEY_Y2, y2)
                    putLong(PrivDispProto.KEY_DURATION_MS, durationMs)
                }
            )
        }.getOrNull()
        return res?.getBoolean(PrivDispProto.KEY_OK, false) == true
    }

    fun injectMotionEvent(
        displayId: Int,
        action: Int,
        x: Float,
        y: Float,
        downTime: Long,
        eventTime: Long
    ): Boolean {
        val s = activeSession?.takeIf { isConnected() } ?: return false
        val res = runCatching {
            s.host.call(
                Bundle().apply {
                    putString(PrivDispProto.KEY_OP, PrivDispProto.OP_INJECT_MOTION)
                    putInt(PrivDispProto.KEY_DISPLAY_ID, displayId)
                    putInt(PrivDispProto.KEY_MOTION_ACTION, action)
                    putFloat(PrivDispProto.KEY_X, x)
                    putFloat(PrivDispProto.KEY_Y, y)
                    putLong(PrivDispProto.KEY_DOWN_TIME, downTime)
                    putLong(PrivDispProto.KEY_EVENT_TIME, eventTime)
                }
            )
        }.getOrNull()
        return res?.getBoolean(PrivDispProto.KEY_OK, false) == true
    }

    fun injectKey(displayId: Int, keyCode: Int): Boolean {
        val s = activeSession?.takeIf { isConnected() } ?: return false
        val res = runCatching {
            s.host.call(
                Bundle().apply {
                    putString(PrivDispProto.KEY_OP, PrivDispProto.OP_INJECT_KEY)
                    putInt(PrivDispProto.KEY_DISPLAY_ID, displayId)
                    putInt(PrivDispProto.KEY_KEY_CODE, keyCode)
                }
            )
        }.getOrNull()
        return res?.getBoolean(PrivDispProto.KEY_OK, false) == true
    }

    fun releaseDisplay(destroyDaemon: Boolean = false) {
        connectLock.withLock {
            val s = activeSession ?: return
            if (destroyDaemon) {
                disconnectSessionLocked(s, destroyProcess = true)
            } else {
                runCatching {
                    s.host.call(Bundle().apply { putString(PrivDispProto.KEY_OP, PrivDispProto.OP_RELEASE_DISPLAY) })
                }
            }
        }
    }
}
