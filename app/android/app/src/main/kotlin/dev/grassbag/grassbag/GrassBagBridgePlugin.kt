package dev.grassbag.grassbag

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.content.BroadcastReceiver
import android.content.ClipData
import android.content.ClipboardManager
import android.content.ComponentName
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Matrix
import android.graphics.drawable.ColorDrawable
import android.graphics.pdf.PdfRenderer
import android.location.Location
import android.location.LocationManager
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaPlayer
import android.media.MediaRecorder
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.Uri
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Bundle
import android.os.CancellationSignal
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.os.ParcelFileDescriptor
import android.os.PowerManager
import android.os.SystemClock
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.provider.Settings
import android.speech.RecognitionListener
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import android.system.ErrnoException
import android.system.Os
import android.system.OsConstants
import android.util.Base64
import android.util.Log
import android.view.DragEvent
import android.view.View
import android.webkit.CookieManager
import androidx.core.app.ActivityCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import androidx.core.content.FileProvider
import androidx.core.content.edit
import androidx.core.graphics.createBitmap
import androidx.core.graphics.drawable.toDrawable
import androidx.core.net.toUri
import androidx.exifinterface.media.ExifInterface
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.lang.ref.WeakReference
import java.net.HttpURLConnection
import java.net.Inet4Address
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.NetworkInterface
import java.net.Proxy
import java.net.Socket
import java.net.SocketAddress
import java.net.URI
import java.net.URL
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.channels.FileChannel
import java.nio.file.AtomicMoveNotSupportedException
import java.nio.file.Files
import java.nio.file.LinkOption
import java.nio.file.StandardCopyOption
import java.nio.file.StandardOpenOption
import java.nio.file.attribute.BasicFileAttributes
import java.nio.file.attribute.PosixFilePermissions
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Locale
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import javax.net.SocketFactory
import javax.net.ssl.HandshakeCompletedListener
import javax.net.ssl.HttpsURLConnection
import javax.net.ssl.SNIHostName
import javax.net.ssl.SSLParameters
import javax.net.ssl.SSLSession
import javax.net.ssl.SSLSocket
import javax.net.ssl.SSLSocketFactory
import org.json.JSONArray
import org.json.JSONObject

class GrassBagBridgePlugin(private val activity: Activity) :
    MethodChannel.MethodCallHandler,
    EventChannel.StreamHandler {

    private data class OpenPdfDoc(
        val file: File,
        val pfd: ParcelFileDescriptor,
        val renderer: PdfRenderer,
    )

    private val pdfLock = Any()
    private val openPdfDocs = LinkedHashMap<String, OpenPdfDoc>()
    private var pdfSeq = 0L

    private fun closePdfDocResources(doc: OpenPdfDoc) {
        runCatching { doc.renderer.close() }
        runCatching { doc.pfd.close() }
        deleteRegularFileNoFollow(doc.file)
    }

    private fun closePdfDocLocked(id: String): OpenPdfDoc? = openPdfDocs.remove(id)

    private fun closeAllPdfDocs() {
        val toClose = synchronized(pdfLock) {
            val docs = openPdfDocs.values.toList()
            openPdfDocs.clear()
            docs
        }
        for (doc in toClose) {
            closePdfDocResources(doc)
        }
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private val bgPool = Executors.newCachedThreadPool()
    private val privateCamera = TemporaryCamera(activity, bgPool)
    private val miniAppSystemBridge by lazy {
        MiniAppSystemBridge(activity, bgPool) { res, block -> replySafe(res, block) }
    }

    fun stopTemporaryCapture() = privateCamera.stop()
    // Ordered, lazy and off the UI thread; the launcher ledger uses a short
    // interprocess lock and a durable write. Don't stall input on either.
    private val cardIo = Executors.newSingleThreadExecutor { r ->
        Thread(r, "grassbag-card-io").apply { isDaemon = true }
    }

    private fun cardResult(result: MethodChannel.Result, fallback: Any?, work: () -> Any?) {
        if (detached) return
        runCatching {
            cardIo.execute {
                val reply = runCatching(work).getOrDefault(fallback)
                replySafe(result) { it.success(reply) }
            }
        }.onFailure { replySafe(result) { it.success(fallback) } }
    }
    // Single-threaded FIFO executor for local PTY writes/resizes/signals so rapid typing never reorders!
    private val termIoExecutor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "grassbag-term-io").apply { isDaemon = true }
    }
    private val vault by lazy { KeystoreVault.getInstance(activity.applicationContext) }
    private val runtimeReadyLatch = CountDownLatch(1)
    private val lifecycleLock = Any()
    private val lanScanLock = Any()
    @Volatile
    private var inFlightLanScan: java.util.concurrent.CompletableFuture<List<Map<String, Any>>>? = null
    @Volatile
    private var inFlightLanScanPort: Int = -1
    @Volatile
    private var runtime: RuntimeController? = null
    @Volatile
    private var runtimeInitError: String? = null
    @Volatile
    private var detached = false

    private var methodChannel: MethodChannel? = null
    private var eventChannel: EventChannel? = null
    @Volatile
    private var eventSink: EventChannel.EventSink? = null
    private val attachmentPickerCallbacks = AttachmentPickerCallbackScope<MethodChannel.Result>()
    private var pendingPermResult: MethodChannel.Result? = null
    private var pendingCameraPermResult: MethodChannel.Result? = null
    private var pendingCameraFile: File? = null
    private var pendingCameraUri: Uri? = null
    @Volatile
    private var pendingNotificationPayload: Map<String, String>? = null
    @Volatile
    private var pendingPairLinkUri: String? = null
    @Volatile
    private var pendingMiniAppHomeWake = false
    private val pendingSharedPayloads = ArrayList<Map<String, Any?>>()
    private val pendingScriptingImports = ArrayList<Map<String, Any?>>()
    private var mediaPlayer: MediaPlayer? = null
    private var audioPlayerGen: Long = 0L
    private var activeAudioDownloadConn: HttpURLConnection? = null
    private var activeAudioTempFile: File? = null
    private val audioLock = Any()
    @Volatile
    private var cachedVersionInfo: Map<String, Any>? = null
    @Volatile
    private var cachedShizukuInstalled: Boolean? = null
    @Volatile
    private var lastObservedNetworkHandle: Long? = null
    private var wifiNetworkCallback: ConnectivityManager.NetworkCallback? = null
    private var speechRecognizer: SpeechRecognizer? = null
    private val wavRecordLock = Any()
    private val storageLocks = java.util.concurrent.ConcurrentHashMap<String, Any>()
    @Volatile
    private var activeWavRecording = false
    private var wavRequestedActive = false
    private var wavSessionGen: Long = 0L
    private var wavRecordThread: Thread? = null
    private var wavBufferStream: ByteArrayOutputStream? = null
    private var ttsEngine: TextToSpeech? = null
    @Volatile
    private var ttsReady = false
    private var pendingTtsSpeech: Pair<String, String>? = null
    @Volatile
    private var currentTtsUtteranceId: String? = null
    private var windowDragListenerAttached = false
    private var powerSaveReceiver: BroadcastReceiver? = null
    private var thermalListenerObj: Any? = null
    @Volatile
    private var activeLocationCancelSignal: CancellationSignal? = null
    private val runtimeListener: (String, Map<String, Any?>) -> Unit = { type, payload ->
        sendEvent(type, payload)
    }
    private val a11yStateListener: (Boolean) -> Unit = { connected ->
        sendEvent("accessibility_state", mapOf("connected" to connected))
    }
    private val adbPrivilegeListener: (Map<String, Any?>) -> Unit = { payload ->
        sendEvent("adb_privilege_state", payload)
    }
    private val virtualDisplayListener: () -> Unit = { enqueueVirtualDisplayState() }

    private fun sanitizeCacheFileName(raw: String?): String? =
        Companion.sanitizeCacheFileName(raw)

    private fun runOnMainNowOrPost(action: () -> Unit) {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            runCatching(action)
        } else {
            Handler(Looper.getMainLooper()).post { runCatching(action) }
        }
    }

    private fun replySafe(result: MethodChannel.Result?, block: (MethodChannel.Result) -> Unit) {
        if (result == null || detached) return
        if (Looper.myLooper() == Looper.getMainLooper()) {
            if (!detached) runCatching { block(result) }
        } else {
            mainHandler.post {
                if (!detached) runCatching { block(result) }
            }
        }
    }

    private class OneShotResult(private val delegate: MethodChannel.Result) : MethodChannel.Result {
        private val answered = java.util.concurrent.atomic.AtomicBoolean(false)
        override fun success(result: Any?) {
            if (answered.compareAndSet(false, true)) delegate.success(result)
        }
        override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
            if (answered.compareAndSet(false, true)) delegate.error(errorCode, errorMessage, errorDetails)
        }
        override fun notImplemented() {
            if (answered.compareAndSet(false, true)) delegate.notImplemented()
        }
    }

    private fun wrapOnce(result: MethodChannel.Result): MethodChannel.Result =
        if (result is OneShotResult) result else OneShotResult(result)

    private fun runBg(result: MethodChannel.Result? = null, block: () -> Unit) {
        val guarded = result?.let { wrapOnce(it) }
        if (detached || bgPool.isShutdown) {
            replySafe(guarded) { it.error("detached", "Bridge plugin detached", null) }
            return
        }
        try {
            bgPool.execute {
                try {
                    block()
                } catch (t: Throwable) {
                    Log.e("GrassBagBridgePlugin", "Unhandled error in bgPool task: ${t.message}", t)
                    replySafe(guarded) {
                        it.error("native_worker_error", t.message ?: t.javaClass.simpleName, null)
                    }
                }
            }
        } catch (t: Throwable) {
            replySafe(guarded) {
                it.error("executor_rejected", t.message ?: "Executor rejected task", null)
            }
        }
    }

    private fun runTermIo(result: MethodChannel.Result, block: () -> Unit) {
        val guarded = wrapOnce(result)
        if (detached || termIoExecutor.isShutdown) {
            replySafe(guarded) { it.success(false) }
            return
        }
        try {
            termIoExecutor.execute {
                runCatching { block() }.onFailure { t ->
                    Log.e("GrassBagBridgePlugin", "Unhandled error in termIoExecutor: ${t.message}", t)
                    replySafe(guarded) { it.success(false) }
                }
            }
        } catch (_: Throwable) {
            replySafe(guarded) { it.success(false) }
        }
    }

    private inline fun withRuntime(
        result: MethodChannel.Result,
        crossinline block: (RuntimeController) -> Unit
    ) {
        val guarded = wrapOnce(result)
        runBg(guarded) {
            runCatching { runtimeReadyLatch.await() }
            val rt = runtime
            if (rt == null) {
                val err = runtimeInitError ?: "本机运行时控制器初始化失败"
                replySafe(guarded) { it.error("runtime_init_failed", err, null) }
                return@runBg
            }
            block(rt)
        }
    }

    private val emergencyStopListener: (List<String>) -> Unit = { sessionIds ->
        if (!detached) {
            sendEvent(
                "phone_emergency_stop",
                mapOf(
                    "stopped" to true,
                    "sessionIds" to sessionIds,
                    "sessionId" to (sessionIds.firstOrNull() ?: "")
                )
            )
        }
    }

    private val pauseStateListener: (Boolean) -> Unit = { paused ->
        if (!detached) {
            sendEvent("phone_pause_changed", mapOf("paused" to paused))
        }
    }

    private val supplementInputStateListener: (Boolean) -> Unit = { active ->
        if (!detached) {
            sendEvent(
                "onSupplementInputStateChanged",
                mapOf(
                    "active" to active,
                    "timestampMs" to System.currentTimeMillis()
                )
            )
        }
    }

    private val supplementInstructionListener: (PhoneOverlayController.Companion.SupplementInstructionEvent) -> Unit = { evt ->
        if (!detached) {
            sendEvent(
                "onSupplementInstruction",
                buildMap {
                    put("text", evt.text)
                    put("timestampMs", evt.timestampMs)
                    if (!evt.sessionId.isNullOrBlank()) {
                        put("sessionId", evt.sessionId)
                    }
                }
            )
        }
    }

    private val takeoverStateListener: (PhoneOverlayController.Companion.TakeoverStateEvent) -> Unit = { evt ->
        if (!detached) {
            sendEvent(
                "phone_takeover_state",
                buildMap {
                    put("phase", evt.phase)
                    put("paused", evt.paused)
                    put("takeoverNeeded", evt.takeoverNeeded)
                    if (!evt.reason.isNullOrBlank()) {
                        put("reason", evt.reason)
                    }
                }
            )
        }
    }

    @Volatile
    private var lastEmittedA11yConnected: Boolean? = null

    private fun emitAccessibilityStateIfChanged(force: Boolean = false) {
        if (detached || eventSink == null) return
        val running = GrassBagAccessibilityService.isRunning()
        if (!force && lastEmittedA11yConnected == running) return
        lastEmittedA11yConnected = running
        sendEvent("accessibility_state", mapOf("connected" to running))
    }

    fun attach(engine: FlutterEngine) {
        synchronized(lifecycleLock) {
            detached = false
        }
        activePluginRef = WeakReference(this)
        AdbPrivilegeController.init(activity.applicationContext)
        AdbPrivilegeController.addListener(adbPrivilegeListener)
        VirtualDisplayController.addStateListener(virtualDisplayListener)
        GrassBagAccessibilityService.addStateListener(a11yStateListener)
        SafetyGate.addEmergencyStopListener(emergencyStopListener)
        SafetyGate.addPauseListener(pauseStateListener)
        SafetyGate.addSupplementInputStateListener(supplementInputStateListener)
        PhoneOverlayController.addSupplementInstructionListener(supplementInstructionListener)
        PhoneOverlayController.addTakeoverStateListener(takeoverStateListener)
        registerPowerThermalMonitors()
        registerWindowDragAndDropListener()
        bgPool.execute {
            try {
                val rt = RuntimeController.getInstance(activity.applicationContext, vault)
                val shouldReplay = synchronized(lifecycleLock) {
                    runtime = rt
                    if (!detached) {
                        rt.addListener(runtimeListener)
                        true
                    } else {
                        false
                    }
                }
                if (shouldReplay) {
                    replayCurrentRuntimeSnapshot(rt)
                }
            } catch (t: Throwable) {
                runtimeInitError = t.message ?: t.javaClass.simpleName
            } finally {
                runtimeReadyLatch.countDown()
            }
            // Defer ConnectivityManager callback & non-critical init off the Android UI thread
            // and AFTER `runtimeReadyLatch` unblocks Flutter's first `runtime.status` IPC!
            runCatching { registerNetworkChangeCallback() }
            runCatching { SafetyGate.init(activity.applicationContext) }
            runCatching {
                listOf(File(activity.cacheDir, "ephemeral_camera"), File(activity.cacheDir, "ephemeral_share")).forEach { dir ->
                    runCatching { dir.deleteRecursively() }
                }
                val cutoff = System.currentTimeMillis() - 6 * 3600 * 1000L
                listOf(File(activity.cacheDir, "camera"), File(activity.cacheDir, "share")).forEach { dir ->
                    dir.listFiles()?.forEach { f ->
                        if (f.isFile && f.lastModified() < cutoff) runCatching { f.delete() }
                    }
                }
            }
        }
        methodChannel = MethodChannel(engine.dartExecutor.binaryMessenger, METHOD_CHANNEL).also {
            it.setMethodCallHandler(this)
        }
        eventChannel = EventChannel(engine.dartExecutor.binaryMessenger, EVENT_CHANNEL).also {
            it.setStreamHandler(this)
        }
    }

    private fun replayCurrentRuntimeSnapshot(rt: RuntimeController) {
        if (detached || eventSink == null) return
        val snap = rt.currentEngineStateEvent()
        if (snap["state"] == "running" && rt.isEngineAlive()) {
            // Prewarm finished before Flutter attached to EventChannel: replay `engine_ready`
            // directly so Dart connects immediately without an extra `runtime.status` round-trip!
            sendEvent("engine_ready", rt.currentEngineReadyEvent())
            return
        }
        sendEvent("engine_state", snap)
    }

    fun detach() {
        stopTemporaryCapture()
        val rtToRemove = synchronized(lifecycleLock) {
            detached = true
            runtime
        }
        if (activePluginRef?.get() === this) {
            activePluginRef = null
        }
        activeLocationCancelSignal?.let { sig ->
            activeLocationCancelSignal = null
            runCatching { sig.cancel() }
        }
        unregisterWindowDragAndDropListener()
        unregisterPowerThermalMonitors()
        teardownSpeechAndTts()
        stopAudioPlayer()
        AdbPrivilegeController.removeListener(adbPrivilegeListener)
        VirtualDisplayController.removeStateListener(virtualDisplayListener)
        GrassBagAccessibilityService.removeStateListener(a11yStateListener)
        SafetyGate.removeEmergencyStopListener(emergencyStopListener)
        SafetyGate.removePauseListener(pauseStateListener)
        SafetyGate.removeSupplementInputStateListener(supplementInputStateListener)
        PhoneOverlayController.removeSupplementInstructionListener(supplementInstructionListener)
        PhoneOverlayController.removeTakeoverStateListener(takeoverStateListener)
        closeAllPdfDocs()
        unregisterNetworkChangeCallback()
        methodChannel?.setMethodCallHandler(null)
        methodChannel = null
        eventChannel?.setStreamHandler(null)
        eventChannel = null
        eventSink = null
        attachmentPickerCallbacks.clear()?.let { runCatching { it.success(null) } }
        pendingPermResult?.let {
            runCatching { it.success(mapOf("granted" to false, "permanentlyDenied" to false)) }
        }
        pendingPermResult = null
        pendingCameraPermResult?.let { runCatching { it.success(null) } }
        pendingCameraPermResult = null
        pendingCameraUri?.let { uri ->
            runCatching {
                activity.revokeUriPermission(
                    uri,
                    Intent.FLAG_GRANT_WRITE_URI_PERMISSION or Intent.FLAG_GRANT_READ_URI_PERMISSION
                )
            }
        }
        pendingCameraUri = null
        pendingCameraFile?.let { file ->
            if (file.parentFile?.name == "ephemeral_camera") {
                runCatching { file.delete() }
            }
        }
        pendingCameraFile = null
        runCatching {
            File(activity.cacheDir, "ephemeral_camera").deleteRecursively()
            File(activity.cacheDir, "ephemeral_share").deleteRecursively()
            resolveSafeSubdirectory(
                activity.cacheDir,
                ANDROID_AUDIO_PREFETCH_DIR_NAME,
                createIfMissing = false,
            )?.deleteRecursively()
        }
        // Close interactive local shell tabs attached to this Activity's Flutter UI, while keeping
        // the singleton Ubuntu + DSH container engine alive in background!
        rtToRemove?.closeAllLocalShells()
        rtToRemove?.removeListener(runtimeListener)
        mainHandler.removeCallbacksAndMessages(null)
        // Graceful shutdown so in-flight Keystore writes / status reads / PTY I/O complete cleanly.
        runCatching { bgPool.shutdown() }
        runCatching { cardIo.shutdown() }
        runCatching { termIoExecutor.shutdown() }
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        eventSink = events
        lastEmittedA11yConnected = null
        emitAccessibilityStateIfChanged(force = true)
        emitPowerThermalState()
        runBg {
            if (!detached) {
                sendEvent("adb_privilege_state", AdbPrivilegeController.getStatusSync())
                enqueueVirtualDisplayState()
            }
        }
        flushPendingNotificationActions()
        flushPendingSharedPayloads()
        flushPendingMiniAppHomeWake()
        runtime?.let { rt ->
            runBg { replayCurrentRuntimeSnapshot(rt) }
        }
    }

    fun notifyForegroundResumed() {
        if (detached) return
        cachedShizukuInstalled = null
        emitAccessibilityStateIfChanged(force = false)
        runBg {
            if (!detached) {
                emitPowerThermalState()
                sendEvent("adb_privilege_state", AdbPrivilegeController.getStatusSync())
                enqueueVirtualDisplayState()
            }
        }
        flushPendingNotificationActions()
        flushPendingSharedPayloads()
        flushPendingMiniAppHomeWake()
        // Throttled off-UI native container health check on resume so hung Node or missing
        // `bridge.sock` self-heals immediately without waiting for manual restart.
        runtime?.let { rt ->
            runBg {
                runCatching { rt.ensureLocalEngineHealthy(trigger = "resume", throttled = true) }
            }
        }
        // Re-check slightly after resume because OEM AccessibilityManagerService may finish
        // `onServiceConnected()` 150-350ms after the user navigates back from System Settings.
        mainHandler.postDelayed({
            if (!detached) {
                emitAccessibilityStateIfChanged(force = false)
            }
        }, 400L)
    }

    fun handleNotificationIntent(intent: Intent?) {
        if (intent == null) return
        val act = intent.action ?: ""
        val isDebuggable =
            (activity.applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE) != 0
        if (isDebuggable && act == "dev.grassbag.grassbag.DEBUG_PHONE_OVERLAY_DEMO") {
            val demoMode = intent.getStringExtra("mode")?.trim().orEmpty().ifEmpty { "capsule" }
            val actionLabel = intent.getStringExtra("action")?.trim()
            val prefill = intent.getStringExtra("prefill")?.trim()
            val moveBack = intent.getBooleanExtra("move_back", false)
            intent.action = Intent.ACTION_MAIN
            val appCtx = activity.applicationContext
            if (moveBack) {
                (activity as? MainActivity)?.navigateToHomeSafely() ?: runCatching {
                    activity.startActivity(LaunchLifecyclePolicy.buildNavigateHomeIntent())
                }.onFailure {
                    runCatching { activity.moveTaskToBack(true) }
                }
                mainHandler.postDelayed({
                    PhoneOverlayController.getInstance(appCtx)
                        .showDebugShowcase(demoMode, actionLabel, prefill)
                }, 420L)
            } else {
                PhoneOverlayController.getInstance(appCtx)
                    .showDebugShowcase(demoMode, actionLabel, prefill)
            }
            return
        }
        if (act == MiniAppHome.WAKE) {
            // Clear action so configuration changes or warm resumes never replay a consumed wake intent.
            intent.action = Intent.ACTION_MAIN
            // An exported intent is only a wake signal. Never read its extras.
            if (eventSink != null && !detached) {
                sendEvent("miniapp.home", emptyMap())
            } else {
                synchronized(lifecycleLock) {
                    pendingMiniAppHomeWake = true
                }
            }
            return
        }
        if (act == Intent.ACTION_SEND ||
            act == Intent.ACTION_SEND_MULTIPLE ||
            act == Intent.ACTION_PROCESS_TEXT
        ) {
            handleIncomingShareOrProcessText(intent, act)
            return
        }
        // Handle `scripting://...`, `grassbag://pair?...`, and opened `.scripting`/`.tsx` files FIRST.
        val dataUri = intent.data
        if (dataUri != null) {
            val scheme = dataUri.scheme?.lowercase(Locale.ROOT) ?: ""
            val host = dataUri.host?.lowercase(Locale.ROOT) ?: ""
            val isTrustedScriptingDeepLink = isTrustedScriptingImportDeepLink(
                scheme = dataUri.scheme,
                host = dataUri.host,
                path = dataUri.path,
            ) && (scheme == "scripting" || dataUri.userInfo.isNullOrEmpty())
            if (isTrustedScriptingDeepLink) {
                val rawUri = dataUri.toString().trim()
                intent.data = null
                if (rawUri.isNotEmpty()) {
                    enqueueScriptingImport(mapOf("kind" to "url", "uri" to rawUri))
                }
                return
            }
            if (act == Intent.ACTION_VIEW && (scheme == "content" || scheme == "file")) {
                intent.data = null
                val validation = validateUriForRead(dataUri, allowOwnDocumentsProvider = false)
                if (!validation.allowed) {
                    runCatching {
                        Log.w(
                            "GrassBagBridgePlugin",
                            "Blocked untrusted ACTION_VIEW URI (scheme=$scheme, reason=${validation.reason})"
                        )
                    }
                    return
                }
                runBg {
                    val picked = runCatching {
                        readPickedUri(dataUri, allowOwnDocumentsProvider = false)
                    }.getOrNull()
                    val name = picked?.get("name")?.toString()?.lowercase(Locale.ROOT) ?: ""
                    if (picked != null && picked["error"] == null &&
                        (name.endsWith(".scripting") ||
                            name.endsWith(".zip") ||
                            name.endsWith(".tsx") ||
                            name.endsWith(".ts") ||
                            name.endsWith(".js"))
                    ) {
                        enqueueScriptingImport(
                            mapOf(
                                "kind" to "file",
                                "name" to picked["name"],
                                "uri" to dataUri.toString(),
                                "bytes" to picked["bytes"],
                            )
                        )
                    }
                }
                return
            }
            if (scheme == "grassbag" && host == "pair") {
                val rawUri = dataUri.toString().trim()
                intent.data = null
                if (rawUri.isNotEmpty()) {
                    if (eventSink != null && !detached) {
                        sendEvent("pairing.deeplink", mapOf("uri" to rawUri))
                    } else {
                        synchronized(lifecycleLock) {
                            pendingPairLinkUri = rawUri
                        }
                    }
                }
            }
        }
        val kind = intent.getStringExtra(GrassBagEngineService.EXTRA_NOTIFY_KIND)?.trim() ?: ""
        val hostId = intent.getStringExtra(GrassBagEngineService.EXTRA_HOST_ID)?.trim() ?: ""
        val sessionId = intent.getStringExtra(GrassBagEngineService.EXTRA_SESSION_ID)?.trim() ?: ""
        val interactionId = intent.getStringExtra(GrassBagEngineService.EXTRA_INTERACTION_ID)?.trim() ?: ""
        val jobId = intent.getStringExtra(GrassBagEngineService.EXTRA_JOB_ID)?.trim() ?: ""
        if (kind.isEmpty() && hostId.isEmpty() && sessionId.isEmpty() && interactionId.isEmpty() && jobId.isEmpty()) {
            return
        }
        intent.removeExtra(GrassBagEngineService.EXTRA_NOTIFY_KIND)
        intent.removeExtra(GrassBagEngineService.EXTRA_HOST_ID)
        intent.removeExtra(GrassBagEngineService.EXTRA_SESSION_ID)
        intent.removeExtra(GrassBagEngineService.EXTRA_INTERACTION_ID)
        intent.removeExtra(GrassBagEngineService.EXTRA_JOB_ID)
        val payload = buildMap {
            if (kind.isNotEmpty()) put("kind", kind)
            if (hostId.isNotEmpty()) put("hostId", hostId)
            if (sessionId.isNotEmpty()) put("sessionId", sessionId)
            if (interactionId.isNotEmpty()) put("interactionId", interactionId)
            if (jobId.isNotEmpty()) put("jobId", jobId)
        }
        if (eventSink != null && !detached) {
            sendEvent("notification.opened", payload)
        } else {
            synchronized(lifecycleLock) {
                pendingNotificationPayload = payload
            }
        }
    }

    override fun onCancel(arguments: Any?) {
        eventSink = null
    }

    private fun enqueueVirtualDisplayState() {
        mainHandler.post {
            if (!detached) {
                runCatching {
                    eventSink?.success(mapOf(
                        "type" to "virtual_display_state",
                        "data" to VirtualDisplayController.eventStatusMap()
                    ))
                }
            }
        }
    }

    private fun sendEvent(type: String, payload: Map<String, Any?>) {
        mainHandler.post {
            if (!detached) {
                runCatching { eventSink?.success(mapOf("type" to type, "data" to payload)) }
            }
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "miniapp.pinHome" -> {
                result.success(MiniAppHome.pin(activity,
                    call.argument<String>("key").orEmpty(),
                    call.argument<String>("label").orEmpty()))
            }
            "miniapp.pinProgress" -> cardResult(result, "unavailable") {
                MiniAppCards.pin(activity, ProgressCard(
                    call.argument<String>("key").orEmpty(),
                    call.argument<String>("label").orEmpty(),
                    call.argument<Int>("value") ?: -1, call.argument<Int>("goal") ?: -1))
            }
            "miniapp.progressActive" -> cardResult(result, false) {
                MiniAppCards.active(activity, call.argument<String>("key").orEmpty())
            }
            "miniapp.updateProgress" -> cardResult(result, false) {
                MiniAppCards.publish(activity, call.argument<String>("key").orEmpty(),
                    call.argument<Int>("value") ?: -1, call.argument<Int>("goal") ?: -1)
                true
            }
            "miniapp.retireProgress" -> cardResult(result, false) {
                MiniAppCards.retire(activity, call.argument<String>("prefix").orEmpty())
                true
            }
            "miniapp.takeHome" -> result.success(MiniAppHome.inbox.take())
            "miniapp.retireHome" -> cardResult(result, null) {
                MiniAppHome.retire(activity, call.argument<String>("prefix").orEmpty())
                null
            }
            "runtime.status" -> withRuntime(result) { rt ->
                val res = if (call.argument<Boolean>("forRebuild") == true) rt.getRebuildStatus() else rt.getStatus()
                replySafe(result) { it.success(res) }
            }
            "runtime.bootstrap" -> withRuntime(result) { rt ->
                rt.bootstrapRuntime { res ->
                    replySafe(result) { it.success(res) }
                }
            }
            "runtime.cancelBootstrap" -> withRuntime(result) { rt ->
                val res = rt.cancelBootstrap()
                replySafe(result) { it.success(res) }
            }
            "runtime.setRuntimeMirror" -> {
                val url = call.argument<String>("url") ?: ""
                withRuntime(result) { rt ->
                    val res = rt.setRuntimeMirrorUrl(url)
                    replySafe(result) { it.success(res) }
                }
            }
            "runtime.startEngine" -> withRuntime(result) { rt ->
                rt.startEngine { res ->
                    replySafe(result) { it.success(res) }
                }
            }
            "runtime.stopEngine" -> withRuntime(result) { rt ->
                val res = rt.stopEngine()
                replySafe(result) { it.success(res) }
            }
            "runtime.restartEngine" -> withRuntime(result) { rt ->
                rt.restartEngine { res ->
                    replySafe(result) { it.success(res) }
                }
            }
            "runtime.ensureHealthy" -> {
                val trigger = call.argument<String>("trigger") ?: "flutter"
                val allowRestart = call.argument<Boolean>("allowRestart") ?: true
                withRuntime(result) { rt ->
                    val res = rt.ensureLocalEngineHealthy(
                        trigger = trigger,
                        throttled = false,
                        allowRestart = allowRestart
                    )
                    replySafe(result) { it.success(res) }
                }
            }
            "runtime.enableLocalWebUi" -> withRuntime(result) { rt ->
                rt.enableLocalWebUi { res ->
                    replySafe(result) { it.success(res) }
                }
            }
            "runtime.cleanCache" -> withRuntime(result) { rt ->
                val res = rt.cleanCache()
                replySafe(result) { it.success(res) }
            }
            "runtime.rebuildContainer" -> withRuntime(result) { rt ->
                rt.rebuildContainerPreserveHome(call.argument<String>("rebuildToken")) { res ->
                    replySafe(result) { it.success(res) }
                }
            }
            "runtime.engineLogs" -> withRuntime(result) { rt ->
                val logs = rt.getEngineLogs()
                replySafe(result) { it.success(logs) }
            }
            "runtime.upgradeAb" -> {
                val version = normalizeUpgradeAbVersion(call.argument<String>("version"))
                if (version == null) {
                    replySafe(result) {
                        it.success(mapOf("ok" to false, "error" to "请先选择一个明确的 DSH 版本"))
                    }
                } else {
                    val url = call.argument<String>("remoteUrl")
                    withRuntime(result) { rt ->
                        rt.performAbUpgrade(version, url) { res ->
                            replySafe(result) { it.success(res) }
                        }
                    }
                }
            }
            "runtime.rollback" -> withRuntime(result) { rt ->
                rt.rollbackLkg { res ->
                    replySafe(result) { it.success(res) }
                }
            }
            "runtime.setExecutor" -> {
                val mode = call.argument<String>("mode") ?: "tawcroot"
                withRuntime(result) { rt ->
                    val res = rt.setExecutorMode(mode)
                    replySafe(result) { it.success(res) }
                }
            }
            "runtime.setSdcardMounted" -> {
                val enabled = call.argument<Boolean>("enabled") ?: false
                withRuntime(result) { rt ->
                    val res = rt.setSdcardMounted(enabled)
                    replySafe(result) { it.success(res) }
                }
            }
            "runtime.setSystemProxy" -> {
                val enabled = call.argument<Boolean>("enabled") ?: false
                withRuntime(result) { rt ->
                    val res = rt.setSystemProxy(enabled)
                    replySafe(result) { it.success(res) }
                }
            }
            "runtime.installToolkit" -> {
                val id = call.argument<String>("id") ?: ""
                val packages = call.argument<List<String>>("packages") ?: emptyList()
                withRuntime(result) { rt ->
                    rt.installToolkit(id, packages) { res ->
                        replySafe(result) { it.success(res) }
                    }
                }
            }
            "runtime.exportBackup" -> {
                val pass = call.argument<String>("passphrase") ?: ""
                withRuntime(result) { rt ->
                    val res = rt.exportEncryptedBackup(pass)
                    replySafe(result) { it.success(res) }
                }
            }
            "runtime.listBackups" -> {
                withRuntime(result) { rt ->
                    val res = rt.listEncryptedBackups()
                    replySafe(result) { it.success(res) }
                }
            }
            "runtime.previewBackup" -> {
                val path = call.argument<String>("path") ?: ""
                val pass = call.argument<String>("passphrase") ?: ""
                withRuntime(result) { rt ->
                    val res = rt.previewEncryptedBackup(path, pass)
                    replySafe(result) { it.success(res) }
                }
            }
            "runtime.restoreBackup" -> {
                val path = call.argument<String>("path") ?: ""
                val pass = call.argument<String>("passphrase") ?: ""
                withRuntime(result) { rt ->
                    rt.restoreEncryptedBackup(path, pass) { res ->
                        replySafe(result) { it.success(res) }
                    }
                }
            }
            "runtime.shareBackupFile" -> {
                val path = call.argument<String>("path") ?: ""
                val rawName = call.argument<String>("filename")?.trim() ?: "GrassBag-Backup.gbag.enc"
                runBg(result) {
                    runCatching {
                        runCatching { runtimeReadyLatch.await() }
                        val src = runtime?.resolveSafeBackupFile(path, allowImportCache = false)
                        if (src == null) {
                            replySafe(result) { it.success(false) }
                            return@runBg
                        }
                        val writeRes = prepareSafeBackupShareFile(
                            cacheDir = activity.cacheDir,
                            sourceFile = src,
                            rawFileName = rawName,
                        )
                        val dest = writeRes.file ?: run {
                            replySafe(result) { it.success(false) }
                            return@runBg
                        }
                        val safeName = dest.name
                        val uri = FileProvider.getUriForFile(activity, "${activity.packageName}.fileprovider", dest)
                        val intent = Intent(Intent.ACTION_SEND).apply {
                            type = "application/octet-stream"
                            putExtra(Intent.EXTRA_STREAM, uri)
                            clipData = ClipData.newRawUri(dest.name, uri)
                            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                        }
                        mainHandler.post {
                            val launched = runCatching {
                                val chooser = Intent.createChooser(intent, safeName).apply {
                                    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                                }
                                activity.startActivity(chooser)
                                true
                            }.getOrDefault(false)
                            replySafe(result) { it.success(launched) }
                        }
                    }.onFailure {
                        replySafe(result) { it.success(false) }
                    }
                }
            }

            // Local real shell sessions for xterm
            "term.start" -> {
                val tabId = call.argument<String>("tabId") ?: "local-1"
                val cwd = call.argument<String>("cwd")
                val cols = call.argument<Int>("cols") ?: 80
                val rows = call.argument<Int>("rows") ?: 24
                withRuntime(result) { rt ->
                    val res = rt.startLocalShell(tabId, cwd, cols, rows)
                    replySafe(result) { it.success(res) }
                }
            }
            "term.write" -> {
                val tabId = call.argument<String>("tabId") ?: "local-1"
                val data = call.argument<String>("data") ?: ""
                runTermIo(result) {
                    runCatching { runtimeReadyLatch.await() }
                    val rt = runtime
                    val ok = rt?.writeLocalShell(tabId, data) ?: false
                    replySafe(result) { it.success(ok) }
                }
            }
            "term.resize" -> {
                val tabId = call.argument<String>("tabId") ?: "local-1"
                val cols = call.argument<Int>("cols") ?: 80
                val rows = call.argument<Int>("rows") ?: 24
                runTermIo(result) {
                    runCatching { runtimeReadyLatch.await() }
                    val rt = runtime
                    val ok = rt?.resizeLocalShell(tabId, cols, rows) ?: false
                    replySafe(result) { it.success(ok) }
                }
            }
            "term.signal" -> {
                val tabId = call.argument<String>("tabId") ?: "local-1"
                val signal = call.argument<String>("signal") ?: "SIGINT"
                // Dispatch signals on bgPool (NEVER behind termIoExecutor) so a blocked stdin pipe
                // on one tab can never deadlock Ctrl+C / SIGTERM delivery!
                withRuntime(result) { rt ->
                    val ok = rt.signalLocalShell(tabId, signal)
                    replySafe(result) { it.success(ok) }
                }
            }
            "term.close" -> {
                val tabId = call.argument<String>("tabId") ?: "local-1"
                withRuntime(result) { rt ->
                    rt.closeLocalShell(tabId)
                    replySafe(result) { it.success(true) }
                }
            }

            // Keystore secrets (run off UI thread with OEM Keystore exception safety)
            "vault.put" -> {
                val k = call.argument<String>("key") ?: ""
                val v = call.argument<String>("value") ?: ""
                runBg(result) {
                    val ok = if (k.isNotEmpty()) runCatching { vault.putSecret(k, v); true }.getOrDefault(false) else false
                    replySafe(result) { it.success(ok) }
                }
            }
            "vault.get" -> {
                val k = call.argument<String>("key") ?: ""
                runBg(result) {
                    val v = if (k.isEmpty()) null else runCatching { vault.getSecret(k) }.getOrNull()
                    replySafe(result) { it.success(v) }
                }
            }
            "vault.getBatch" -> {
                val rawKeys = call.argument<List<*>>("keys") ?: emptyList<Any>()
                val keys = rawKeys.mapNotNull { it?.toString()?.trim() }.filter { it.isNotEmpty() }
                runBg(result) {
                    val batch = runCatching { vault.getSecretsBatch(keys) }.getOrDefault(emptyMap())
                    replySafe(result) { it.success(batch) }
                }
            }
            "vault.delete" -> {
                val k = call.argument<String>("key") ?: ""
                runBg(result) {
                    if (k.isNotEmpty()) runCatching { vault.deleteSecret(k) }
                    replySafe(result) { it.success(true) }
                }
            }

            // Dedicated fast JSON file storage outside `FlutterSharedPreferences.xml` so large caches
            // (offline history, startup UI snapshot) never bloat cold-start XML parsing!
            "storage.readJson" -> {
                val name = sanitizeCacheFileName(call.argument<String>("name"))
                runBg(result) {
                    val content = if (name == null) {
                        null
                    } else {
                        val lock = storageLocks.computeIfAbsent(name) { Any() }
                        synchronized(lock) {
                            readSafeJsonCache(activity.applicationContext.filesDir, name)
                        }
                    }
                    replySafe(result) { it.success(content) }
                }
            }
            "storage.writeJson" -> {
                val name = sanitizeCacheFileName(call.argument<String>("name"))
                val data = call.argument<String>("data")
                runBg(result) {
                    val ok = if (name == null || data == null) {
                        false
                    } else {
                        val lock = storageLocks.computeIfAbsent(name) { Any() }
                        synchronized(lock) {
                            writeSafeJsonCache(activity.applicationContext.filesDir, name, data)
                        }
                    }
                    replySafe(result) { it.success(ok) }
                }
            }
            "storage.deleteJson" -> {
                val name = sanitizeCacheFileName(call.argument<String>("name"))
                runBg(result) {
                    val ok = if (name == null) {
                        false
                    } else {
                        val lock = storageLocks.computeIfAbsent(name) { Any() }
                        synchronized(lock) {
                            deleteSafeJsonCache(activity.applicationContext.filesDir, name)
                        }
                    }
                    replySafe(result) { it.success(ok) }
                }
            }

            // SafetyGate & Phone Control (dispatched off Android UI thread!)
            "safety.status" -> {
                runBg(result) {
                    val snap = SafetyGate.statusSnapshot().toMutableMap()
                    snap["hudVisible"] = PhoneOverlayController.peekInstance()?.isHudVisible() == true
                    replySafe(result) { it.success(snap) }
                }
            }
            "safety.setPolicy" -> {
                val raw = (call.argument<String>("policy") ?: "ask").uppercase()
                val tier = runCatching { SafetyGate.PolicyTier.valueOf(raw) }
                    .getOrDefault(SafetyGate.PolicyTier.ASK)
                runBg(result) {
                    val ok = SafetyGate.setPolicy(tier)
                    replySafe(result) { it.success(ok) }
                }
            }
            "safety.setChatPermissionPreset" -> {
                val preset = call.argument<String>("preset") ?: "workspace-write"
                SafetyGate.setSyncedChatPermissionPreset(preset)
                replySafe(result) { it.success(true) }
            }
            "safety.setConfirmHighRisk" -> {
                val enabled = call.argument<Boolean>("enabled") ?: true
                runBg(result) {
                    SafetyGate.setConfirmHighRisk(enabled)
                    replySafe(result) { it.success(true) }
                }
            }
            "safety.setAutoReturn" -> {
                val enabled = call.argument<Boolean>("enabled") ?: true
                runBg(result) {
                    SafetyGate.setAutoReturnEnabled(enabled)
                    PhoneOverlayController.getInstance(activity.applicationContext).refreshVisualPreferences()
                    replySafe(result) { it.success(true) }
                }
            }
            "safety.setShowEdgeAurora" -> {
                val enabled = call.argument<Boolean>("enabled") ?: true
                runBg(result) {
                    SafetyGate.setShowEdgeAurora(enabled)
                    PhoneOverlayController.getInstance(activity.applicationContext).refreshVisualPreferences()
                    replySafe(result) { it.success(true) }
                }
            }
            "safety.setShowGestureFx" -> {
                val enabled = call.argument<Boolean>("enabled") ?: true
                runBg(result) {
                    SafetyGate.setShowGestureFx(enabled)
                    PhoneOverlayController.getInstance(activity.applicationContext).refreshVisualPreferences()
                    replySafe(result) { it.success(true) }
                }
            }
            "safety.setVirtualDisplayEnabled" -> {
                val enabled = call.argument<Boolean>("enabled") ?: false
                runBg(result) {
                    VirtualDisplayController.setVirtualModePreference(enabled)
                    if (!enabled && VirtualDisplayController.isActive()) {
                        VirtualDisplayController.stop(hideMonitor = true)
                    }
                    enqueueVirtualDisplayState()
                    replySafe(result) { it.success(true) }
                }
            }
            "virtualDisplay.status" -> {
                runBg(result) {
                    replySafe(result) { it.success(VirtualDisplayController.statusMap()) }
                }
            }
            "virtualDisplay.start" -> {
                val showMonitor = call.argument<Boolean>("showMonitor") ?: true
                runBg(result) {
                    val res = VirtualDisplayController.ensureStarted(activity.applicationContext, showMonitor = showMonitor)
                    val out = VirtualDisplayController.statusMap().toMutableMap()
                    out["ok"] = res.ok
                    if (res.error != null) out["error"] = res.error
                    replySafe(result) { it.success(out) }
                }
            }
            "virtualDisplay.stop" -> {
                runBg(result) {
                    VirtualDisplayController.stop(hideMonitor = true)
                    replySafe(result) { it.success(VirtualDisplayController.statusMap()) }
                }
            }
            "virtualDisplay.toggleMonitor" -> {
                val expand = call.argument<Boolean>("expand") ?: true
                runBg(result) {
                    if (expand) {
                        val started = VirtualDisplayController.ensureStarted(activity.applicationContext, showMonitor = false)
                        if (started.ok) {
                            VirtualDisplayMonitorOverlay.getInstance(activity.applicationContext).show(
                                width = started.width,
                                height = started.height,
                                expandFromDock = true,
                                displayId = started.displayId
                            )
                        }
                    } else {
                        VirtualDisplayMonitorOverlay.peekInstance()?.dock(toRight = true)
                    }
                    replySafe(result) { it.success(VirtualDisplayController.statusMap()) }
                }
            }
            "virtualDisplay.bringToMain" -> {
                val ticket = VirtualDisplayController.captureUiHandoff { !detached }
                    ?: return replySafe(result) { it.success(false) }
                runBg(result) {
                    val moved = VirtualDisplayController.handoffCurrentVirtualAppToMainFromUi(activity.applicationContext, ticket)
                    replySafe(result) { it.success(moved) }
                }
            }
            "safety.setPaused" -> {
                val paused = call.argument<Boolean>("paused") ?: false
                runBg(result) {
                    SafetyGate.setPaused(paused)
                    PhoneOverlayController.getInstance(activity.applicationContext).syncPausedState(paused)
                    replySafe(result) { it.success(true) }
                }
            }
            "safety.requestTakeover" -> {
                val reason = call.argument<String>("reason")
                val expand = call.argument<Boolean>("expand") ?: false
                runBg(result) {
                    PhoneOverlayController.getInstance(activity.applicationContext)
                        .requestUserTakeover(reason = reason, initiatedByAi = false, expandPanel = expand)
                    replySafe(result) { it.success(true) }
                }
            }
            "safety.handBackToAi" -> {
                val note = call.argument<String>("note")
                runBg(result) {
                    PhoneOverlayController.getInstance(activity.applicationContext)
                        .handBackToAi(optionalNote = note)
                    replySafe(result) { it.success(true) }
                }
            }
            "safety.returnToApp" -> {
                runBg(result) {
                    val ok = PhoneOverlayController.getInstance(activity.applicationContext).bringGrassBagToFrontNow()
                    replySafe(result) { it.success(ok) }
                }
            }
            "safety.notifyTurnStart" -> {
                val sid = call.argument<String>("sessionId")?.takeIf { it.isNotBlank() }
                val tid = call.argument<String>("turnId")?.takeIf { it.isNotBlank() }
                runBg(result) {
                    val reset = SafetyGate.onNewUserTurnStarted(sid, tid)
                    replySafe(result) { it.success(reset) }
                }
            }
            "safety.notifyTurnDone" -> {
                val sid = call.argument<String>("sessionId")?.takeIf { it.isNotBlank() }
                val reason = call.argument<String>("reason") ?: "completed"
                val summary = call.argument<String>("summary") ?: ""
                runBg(result) {
                    val virtualOnly = SafetyGate.displayTurns.virtualOnly(sid, null)
                    val ended = SafetyGate.endTurn(sid)
                    val overlay = PhoneOverlayController.getInstance(activity.applicationContext)
                    val shouldFinalize = ended || overlay.isHudSessionActive()
                    val isStopped = SafetyGate.isNonSuccessTurnEndReason(reason)
                    val autoReturn = shouldFinalize && !virtualOnly && !isStopped && SafetyGate.isAutoReturnEnabled()
                    if (shouldFinalize && !SafetyGate.hasActiveTurn()) {
                        if (virtualOnly) overlay.hideHud() else overlay.showCompletionAndReturn(
                            summary = summary,
                            reason = reason,
                            autoReturn = autoReturn
                        )
                        if (GrassBagEngineService.isServiceActive()) {
                            GrassBagEngineService.startOrUpdate(
                                ctx = activity.applicationContext,
                                heading = "GrassBag 本机引擎运行中",
                                detail = "手机操控已完成 · 后台待命保活",
                                releaseWakeLock = true,
                                preserveExistingBannerIfActive = hasActiveUi()
                            )
                        }
                    }
                    replySafe(result) { it.success(shouldFinalize) }
                }
            }
            "safety.emergencyStop" -> {
                runBg(result) {
                    val sessionIds = SafetyGate.triggerEmergencyStop()
                    PhoneOverlayController.getInstance(activity.applicationContext).dismissAll()
                    if (GrassBagEngineService.isServiceActive()) {
                        GrassBagEngineService.startOrUpdate(
                            ctx = activity.applicationContext,
                            heading = "GrassBag 本机引擎运行中",
                            detail = "手机操控已急停 · 后台待命保活",
                            releaseWakeLock = true,
                            preserveExistingBannerIfActive = hasActiveUi()
                        )
                    }
                    replySafe(result) {
                        it.success(
                            mapOf(
                                "ok" to true,
                                "sessionIds" to sessionIds,
                                "sessionId" to (sessionIds.firstOrNull() ?: "")
                            )
                        )
                    }
                }
            }
            "safety.resetStop" -> {
                runBg(result) {
                    SafetyGate.resetEmergencyStop()
                    replySafe(result) { it.success(true) }
                }
            }
            "safety.previewOverlay" -> {
                val mode = call.argument<String>("mode") ?: "interactive"
                runBg(result) {
                    PhoneOverlayController.getInstance(activity.applicationContext).showPreviewDemo(mode = mode)
                    replySafe(result) { it.success(true) }
                }
            }
            "safety.ackSupplementInstruction" -> {
                val feedback = call.argument<String>("feedback")?.trim().orEmpty()
                if (feedback.isNotEmpty()) {
                    PhoneOverlayController.peekInstance()?.showSupplementFeedback(feedback)
                }
                replySafe(result) { it.success(true) }
            }
            "app.moveTaskToBack", "app.navigateHome" -> {
                val moved = (activity as? MainActivity)?.navigateToHomeSafely()
                    ?: runCatching {
                        if (activity.isFinishing || activity.isDestroyed) {
                            false
                        } else {
                            activity.startActivity(LaunchLifecyclePolicy.buildNavigateHomeIntent())
                            true
                        }
                    }.getOrElse {
                        runCatching {
                            !activity.isFinishing && !activity.isDestroyed && activity.moveTaskToBack(true)
                        }.getOrDefault(false)
                    }
                replySafe(result) { it.success(moved) }
            }
            "app.syncThemeMode" -> {
                val isDark = call.argument<Boolean>("isDark") ?: false
                val followSystemTheme = call.argument<Boolean>("followSystemTheme") ?: false
                // Dart Color.toARGB32() values (0xFF...... > 0x7FFFFFFF) arrive as java.lang.Long via StandardMessageCodec.
                val accentPrimary = call.argument<Number>("accentPrimary")?.toLong()?.toInt()
                val accentHi = call.argument<Number>("accentHi")?.toLong()?.toInt()
                val bgSolid = call.argument<Number>("bgSolid")?.toLong()?.toInt()
                val activeHostId = call.argument<String>("activeHostId")?.trim()
                val resolvedBg = bgSolid ?: if (isDark) 0xFF192130.toInt() else 0xFFEDF4FB.toInt()
                mainHandler.post {
                    runCatching {
                        val win = activity.window
                        if (win != null) {
                            win.setBackgroundDrawable(resolvedBg.toDrawable())
                            val insetsCtrl = androidx.core.view.WindowInsetsControllerCompat(win, win.decorView)
                            insetsCtrl.isAppearanceLightStatusBars = !isDark
                            insetsCtrl.isAppearanceLightNavigationBars = !isDark
                        }
                    }
                }
                // Persist prefs & refresh active overlay off the Android UI thread; skip disk write when unchanged
                // and avoid cold-loading 4,600-line PhoneOverlayController when no overlay is active!
                runBg {
                    val sp = activity.applicationContext.getSharedPreferences("gb_native_ui_v1", Context.MODE_PRIVATE)
                    val changed =
                        !sp.contains("isDark") ||
                            sp.getBoolean("isDark", !isDark) != isDark ||
                            sp.getBoolean("followSystemTheme", !followSystemTheme) != followSystemTheme ||
                            (accentPrimary != null && (!sp.contains("accentPrimary") || sp.getInt("accentPrimary", 0) != accentPrimary)) ||
                            (accentHi != null && (!sp.contains("accentHi") || sp.getInt("accentHi", 0) != accentHi)) ||
                            (bgSolid != null && (!sp.contains("bgSolid") || sp.getInt("bgSolid", 0) != bgSolid)) ||
                            (!activeHostId.isNullOrEmpty() && sp.getString("activeHostId", null) != activeHostId)
                    if (changed) {
                        sp.edit {
                            putBoolean("isDark", isDark)
                            putBoolean("followSystemTheme", followSystemTheme)
                            if (accentPrimary != null) putInt("accentPrimary", accentPrimary)
                            if (accentHi != null) putInt("accentHi", accentHi)
                            if (bgSolid != null) putInt("bgSolid", bgSolid)
                            if (!activeHostId.isNullOrEmpty()) putString("activeHostId", activeHostId)
                        }
                    }
                    PhoneOverlayController.peekInstance()?.refreshVisualPreferences()
                    VirtualDisplayMonitorOverlay.peekInstance()?.refreshTheme()
                }
                replySafe(result) { it.success(true) }
            }
            "app.syncActiveHost" -> {
                val activeHostId = call.argument<String>("activeHostId")?.trim().orEmpty()
                if (activeHostId.isNotEmpty()) {
                    runBg {
                        activity.applicationContext
                            .getSharedPreferences("gb_native_ui_v1", Context.MODE_PRIVATE)
                            .edit { putString("activeHostId", activeHostId) }
                    }
                }
                replySafe(result) { it.success(true) }
            }

            // Background foreground service & alert notifications (off UI thread to avoid Binder stalls)
            "service.start" -> {
                val title = call.argument<String>("title") ?: "GrassBag 本机环境运行中"
                val text = call.argument<String>("text") ?: "对话与终端后台保活通道已就绪"
                val wakeLockMs = call.argument<Number>("wakeLockMs")?.toLong() ?: 0L
                val holdWifiLock = call.argument<Boolean>("holdWifiLock") ?: (wakeLockMs > 0L)
                val releaseWakeLock = call.argument<Boolean>("releaseWakeLock") ?: false
                val forceReleaseWakeLock = call.argument<Boolean>("forceReleaseWakeLock") ?: false
                // Start FGS synchronously on the main thread inside the foreground lifecycle window
                // before `onPause()` finishes so Android 12-15 never throws ForegroundServiceStartNotAllowedException.
                GrassBagEngineService.startOrUpdate(
                    ctx = activity.applicationContext,
                    heading = title,
                    detail = text,
                    wakeLockMs = wakeLockMs,
                    releaseWakeLock = releaseWakeLock,
                    holdWifiLock = holdWifiLock,
                    forceReleaseWakeLock = forceReleaseWakeLock,
                    callerIsForeground = MainActivity.isMainActivityResumed || MainActivity.isMainActivityStarted
                )
                replySafe(result) { it.success(true) }
            }
            "service.stop" -> {
                runBg(result) {
                    // Never allow Flutter's idle-state teardown to kill a foreground service actively
                    // owned by native container bootstrap, engine startup/auto-recovery, or a live engine.
                    if (runtime?.ownsForegroundService() == true) {
                        Log.i("GrassBagBridgePlugin", "Ignoring service.stop while native runtime owns FGS")
                        replySafe(result) { it.success(false) }
                        return@runBg
                    }
                    GrassBagEngineService.stop(activity.applicationContext)
                    replySafe(result) { it.success(true) }
                }
            }
            "service.notify" -> {
                val title = call.argument<String>("title") ?: "GrassBag"
                val text = call.argument<String>("text") ?: ""
                val tag = call.argument<String>("tag")
                val kind = call.argument<String>("kind")
                val hostId = call.argument<String>("hostId")
                val sessionId = call.argument<String>("sessionId")
                val interactionId = call.argument<String>("interactionId")
                val jobId = call.argument<String>("jobId")
                runBg(result) {
                    GrassBagEngineService.postAlertNotification(
                        ctx = activity.applicationContext,
                        heading = title,
                        detail = text,
                        tag = tag,
                        kind = kind,
                        hostId = hostId,
                        sessionId = sessionId,
                        interactionId = interactionId,
                        jobId = jobId
                    )
                    replySafe(result) { it.success(true) }
                }
            }
            "service.cancelNotify" -> {
                val tag = call.argument<String>("tag") ?: ""
                runBg(result) {
                    GrassBagEngineService.cancelAlertNotification(activity.applicationContext, tag)
                    replySafe(result) { it.success(true) }
                }
            }
            "service.takePendingNotification" -> {
                val payload = synchronized(lifecycleLock) {
                    val current = pendingNotificationPayload
                    pendingNotificationPayload = null
                    current
                }
                replySafe(result) { it.success(payload) }
            }
            "pairing.takePendingLink" -> {
                val uri = synchronized(lifecycleLock) {
                    val current = pendingPairLinkUri
                    pendingPairLinkUri = null
                    current
                }
                replySafe(result) { it.success(uri) }
            }

            // Permissions status & OS settings deep links (off UI thread: avoids 6+ Binder IPCs on UI Looper!)
            "permissions.status" -> {
                runBg(result) {
                    val status = readPermissionsStatus()
                    replySafe(result) { it.success(status) }
                }
            }
            "permissions.openSettings" -> {
                val target = call.argument<String>("target") ?: "app"
                openPermissionScreen(target)
                replySafe(result) { it.success(true) }
            }
            "permissions.requestRuntime" -> {
                val target = call.argument<String>("target") ?: ""
                requestRuntimePermission(target, result)
            }
            "permissions.grantAllViaAdb" -> {
                runBg(result) {
                    val res = AdbPrivilegeController.grantAllPermissionsSync().toMutableMap()
                    emitAccessibilityStateIfChanged(force = true)
                    res["permissions"] = readPermissionsStatus()
                    replySafe(result) { it.success(res) }
                }
            }

            // Shizuku & Direct Wireless ADB Pairing / Privileged Execution
            "adb.status" -> {
                val forceProbe = call.argument<Boolean>("forceProbe") == true
                runBg(result) {
                    val st = AdbPrivilegeController.getStatusSync(forceProbeAdb = forceProbe)
                    replySafe(result) { it.success(st) }
                }
            }
            "adb.requestShizuku" -> {
                val guarded = wrapOnce(result)
                AdbPrivilegeController.requestShizukuPermission { res ->
                    replySafe(guarded) { it.success(res) }
                }
            }
            "adb.startWirelessPairing" -> {
                runBg(result) {
                    val res = AdbPrivilegeController.startWirelessPairingModeSync()
                    replySafe(result) { it.success(res) }
                }
            }
            "adb.stopWirelessPairing" -> {
                runBg(result) {
                    val res = AdbPrivilegeController.stopWirelessPairingModeSync(clearMessage = true)
                    replySafe(result) { it.success(res) }
                }
            }
            "adb.pairWireless" -> {
                val code = call.argument<String>("code") ?: ""
                val host = call.argument<String>("host")
                val port = call.argument<Int>("port")
                runBg(result) {
                    val res = AdbPrivilegeController.pairWirelessAdbSync(
                        rawCodeInput = code,
                        explicitHost = host,
                        explicitPort = port
                    )
                    replySafe(result) { it.success(res) }
                }
            }
            "adb.connectWireless" -> {
                val host = call.argument<String>("host")
                val port = call.argument<Int>("port")
                runBg(result) {
                    val res = AdbPrivilegeController.connectWirelessAdbSync(
                        explicitHost = host,
                        explicitPort = port
                    )
                    replySafe(result) { it.success(res) }
                }
            }
            "adb.disconnectWireless" -> {
                runBg(result) {
                    val res = AdbPrivilegeController.disconnectWirelessAdbSync()
                    replySafe(result) { it.success(res) }
                }
            }
            "adb.execShell" -> {
                val command = call.argument<String>("command") ?: ""
                val timeoutMs = (call.argument<Number>("timeoutMs")?.toLong() ?: 22_000L).coerceIn(1_500L, 120_000L)
                runBg(result) {
                    val a11y = GrassBagAccessibilityService.current()
                    val fgPkg = a11y?.currentForegroundPackage()
                    val blockedWin = a11y?.findBlockedVisibleWindowPackage(ignoreSelf = true)
                    val response = executeGatedAdbShell(
                        command = command,
                        timeoutMs = timeoutMs,
                        foregroundPackage = fgPkg,
                        blockedVisibleWindow = blockedWin,
                    )
                    replySafe(result) { it.success(response) }
                }
            }

            // Native attachment pickers (gallery / camera / file)
            "picker.pickFile" -> {
                val mime = call.argument<String>("mime") ?: "*/*"
                launchDocumentPicker(mime, result)
            }
            "picker.captureTemporaryPhoto" -> {
                privateCamera.open(call.argument<String>("ticket")) { data ->
                    replySafe(result) { it.success(data) }
                }
            }
            "picker.cancelTemporaryPhoto" -> {
                privateCamera.cancel(call.argument<String>("ticket"))
                replySafe(result) { it.success(true) }
            }
            "picker.takePhoto" -> {
                if (call.argument<Boolean>("temporary") == true) {
                    // An older Flutter build must not open the disk-backed
                    // system picker when this is a temporary conversation.
                    replySafe(result) { it.success(mapOf("error" to
                        "临时相机需要专用内存拍摄入口，请重新打开临时聊天。")) }
                } else {
                    launchCameraPicker(result)
                }
            }

            // Native share sheet, external browser & LAN DSH host discovery
            "device.openUrl" -> {
                val safeUrl = validateExternalOpenUrl(call.argument<String>("url"))
                val uri = safeUrl?.let { runCatching { it.toUri() }.getOrNull() }
                if (uri != null) {
                    val intent = Intent(Intent.ACTION_VIEW, uri).apply {
                        addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    }
                    val ok = runCatching {
                        activity.startActivity(intent)
                        true
                    }.getOrDefault(false)
                    replySafe(result) { it.success(ok) }
                } else {
                    replySafe(result) { it.success(false) }
                }
            }
            "auth.openWebBrowser" -> {
                val safeUrl = validateAuthBrowserUrl(call.argument<String>("url"))
                val uri = safeUrl?.let { runCatching { it.toUri() }.getOrNull() }
                if (uri != null) {
                    // Launch Custom Tabs inside GrassBag's foreground task first so OEM Android
                    // does not background-freeze our loopback callback server (127.0.0.1:<port>).
                    val ok = runCatching {
                        activity.startActivity(buildAuthBrowserIntent(uri, launchInNewTask = false))
                        true
                    }.recoverCatching {
                        activity.startActivity(buildAuthBrowserIntent(uri, launchInNewTask = true))
                        true
                    }.getOrDefault(false)
                    replySafe(result) { it.success(ok) }
                } else {
                    replySafe(result) { it.success(false) }
                }
            }
            "device.shareText" -> {
                val text = call.argument<String>("text") ?: ""
                val temporary = call.argument<Boolean>("temporary") == true
                runBg(result) {
                    val ok = runCatching {
                        val utf8 = text.toByteArray(Charsets.UTF_8)
                        val intent = if (utf8.size > 96 * 1024) {
                            // Large session exports exceed Android Binder's 1MB IPC buffer: share as a FileProvider attachment.
                            val writeRes = prepareSafeShareFile(
                                cacheDir = activity.cacheDir,
                                rawName = "grassbag-export-${System.currentTimeMillis()}.md",
                                payload = utf8,
                                temporary = temporary,
                            )
                            val file = writeRes.file ?: run {
                                replySafe(result) { it.success(false) }
                                return@runBg
                            }
                            val uri = FileProvider.getUriForFile(activity, "${activity.packageName}.fileprovider", file)
                            Intent(Intent.ACTION_SEND).apply {
                                type = "text/markdown"
                                putExtra(Intent.EXTRA_STREAM, uri)
                                clipData = ClipData.newRawUri(file.name, uri)
                                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                            }
                        } else {
                            Intent(Intent.ACTION_SEND).apply {
                                type = "text/plain"
                                putExtra(Intent.EXTRA_TEXT, text)
                            }
                        }
                        mainHandler.post {
                            val launched = !detached && runCatching {
                                val chooser = Intent.createChooser(intent, "分享内容").apply {
                                    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                                }
                                activity.startActivity(chooser)
                                true
                            }.getOrDefault(false)
                            replySafe(result) { it.success(launched) }
                        }
                        return@runBg
                    }.onFailure {
                        replySafe(result) { it.success(false) }
                    }
                }
            }
            "ephemeral.clearTempFiles" -> {
                val rawSessionIds = (call.argument<List<*>>("sessionIds") ?: emptyList<Any?>())
                    .mapNotNull { it?.toString()?.trim()?.takeIf(String::isNotEmpty) }
                runBg(result) {
                    val cleaned = TemporaryCacheCleanup.clear(
                        activity.cacheDir, rawSessionIds, SafetyGate::scrubSessionTraces,
                    )
                    replySafe(result) { it.success(cleaned) }
                }
            }
            "pdf.open" -> {
                val rawBytes = call.argument<ByteArray>("bytes")
                runBg(result) {
                    val res = runCatching {
                        if (rawBytes == null || rawBytes.isEmpty()) {
                            return@runCatching mapOf("ok" to false, "error" to "PDF 数据为空")
                        }
                        if (rawBytes.size > MAX_BRIDGE_FILE_BYTES) {
                            return@runCatching mapOf(
                                "ok" to false,
                                "error" to "PDF 文件过大（上限 ${MAX_BRIDGE_FILE_BYTES / (1024 * 1024)} MiB）"
                            )
                        }
                        val preEvicted = ArrayList<OpenPdfDoc>()
                        val docId = synchronized(pdfLock) {
                            while (openPdfDocs.size >= MAX_OPEN_PDF_DOCS) {
                                val oldest = openPdfDocs.keys.firstOrNull() ?: break
                                closePdfDocLocked(oldest)?.let(preEvicted::add)
                            }
                            "pdf-${++pdfSeq}-${System.currentTimeMillis()}"
                        }
                        for (doc in preEvicted) {
                            closePdfDocResources(doc)
                        }
                        val writeRes = prepareSafePdfPreviewFile(activity.cacheDir, docId, rawBytes)
                        val tmpFile = writeRes.file ?: return@runCatching mapOf(
                            "ok" to false,
                            "error" to (writeRes.error ?: "无法安全写入 PDF 预览缓存")
                        )
                        var pfd: ParcelFileDescriptor? = null
                        var renderer: PdfRenderer? = null
                        var committed = false
                        try {
                            pfd = openRegularFileReadOnlyNoFollowPfd(tmpFile)
                            renderer = PdfRenderer(pfd)
                            val pageCount = renderer.pageCount
                            val pages = ArrayList<Map<String, Int>>(minOf(pageCount, 200).coerceAtLeast(0))
                            for (i in 0 until minOf(pageCount, 200)) {
                                renderer.openPage(i).use { page ->
                                    val (safeW, safeH) = sanitizePdfPageSize(page.width, page.height)
                                    pages.add(mapOf("width" to safeW, "height" to safeH))
                                }
                            }
                            val postEvicted = ArrayList<OpenPdfDoc>()
                            val stored = synchronized(pdfLock) {
                                if (detached) {
                                    false
                                } else {
                                    while (openPdfDocs.size >= MAX_OPEN_PDF_DOCS) {
                                        val oldest = openPdfDocs.keys.firstOrNull() ?: break
                                        closePdfDocLocked(oldest)?.let(postEvicted::add)
                                    }
                                    openPdfDocs[docId] = OpenPdfDoc(tmpFile, pfd, renderer)
                                    true
                                }
                            }
                            for (doc in postEvicted) {
                                closePdfDocResources(doc)
                            }
                            if (!stored) {
                                return@runCatching mapOf("ok" to false, "error" to "插件已销毁")
                            }
                            committed = true
                            mapOf(
                                "ok" to true,
                                "docId" to docId,
                                "pageCount" to pageCount,
                                "pages" to pages,
                            )
                        } finally {
                            if (!committed) {
                                runCatching { renderer?.close() }
                                runCatching { pfd?.close() }
                                deleteRegularFileNoFollow(tmpFile)
                            }
                        }
                    }.getOrElse { err ->
                        mapOf("ok" to false, "error" to (err.message ?: "无法解析 PDF 文件"))
                    }
                    replySafe(result) { it.success(res) }
                }
            }
            "pdf.renderPage" -> {
                val docId = call.argument<String>("docId")?.trim() ?: ""
                val pageIndex = call.argument<Int>("pageIndex") ?: 0
                val rawTargetWidth = call.argument<Int>("widthPx") ?: 1080
                runBg(result) {
                    val pngBytes = runCatching {
                        synchronized(pdfLock) {
                            val doc = openPdfDocs[docId] ?: return@synchronized null
                            if (pageIndex < 0 || pageIndex >= doc.renderer.pageCount) {
                                return@synchronized null
                            }
                            doc.renderer.openPage(pageIndex).use { page ->
                                val (outW, outH) = computeSafePdfRenderSize(
                                    pageWidth = page.width,
                                    pageHeight = page.height,
                                    targetWidth = rawTargetWidth,
                                )
                                val bmp = createBitmap(outW, outH)
                                try {
                                    val canvas = Canvas(bmp)
                                    canvas.drawColor(Color.WHITE)
                                    page.render(bmp, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)
                                    val out = ByteArrayOutputStream()
                                    bmp.compress(Bitmap.CompressFormat.PNG, 92, out)
                                    out.toByteArray()
                                } finally {
                                    bmp.recycle()
                                }
                            }
                        }
                    }.getOrNull()
                    replySafe(result) { it.success(pngBytes) }
                }
            }
            "pdf.close" -> {
                val docId = call.argument<String>("docId")?.trim() ?: ""
                runBg(result) {
                    val closedDoc = synchronized(pdfLock) {
                        if (docId.isNotEmpty()) closePdfDocLocked(docId) else null
                    }
                    if (closedDoc != null) {
                        closePdfDocResources(closedDoc)
                    }
                    replySafe(result) { it.success(true) }
                }
            }
            "device.shareFile" -> {
                val rawBytes = call.argument<ByteArray>("bytes")
                val rawText = call.argument<String>("text")
                val rawName = call.argument<String>("filename")?.trim() ?: "grassbag-file.txt"
                val temporary = call.argument<Boolean>("temporary") == true
                val mimeType = call.argument<String>("mimeType")?.trim()?.ifEmpty { "application/octet-stream" }
                    ?: "application/octet-stream"
                runBg(result) {
                    runCatching {
                        if (rawBytes == null && rawText != null && rawText.length > MAX_BRIDGE_FILE_BYTES) {
                            replySafe(result) {
                                it.error(
                                    "payload_too_large",
                                    "分享文件过大（上限 ${MAX_BRIDGE_FILE_BYTES / (1024 * 1024)} MiB）",
                                    null
                                )
                            }
                            return@runBg
                        }
                        val payload = rawBytes ?: rawText?.toByteArray(Charsets.UTF_8) ?: run {
                            replySafe(result) { it.success(false) }
                            return@runBg
                        }
                        val writeRes = prepareSafeShareFile(
                            cacheDir = activity.cacheDir,
                            rawName = rawName,
                            payload = payload,
                            temporary = temporary,
                        )
                        val file = writeRes.file ?: run {
                            if (writeRes.rejectedTooLarge) {
                                replySafe(result) {
                                    it.error(
                                        "payload_too_large",
                                        writeRes.error ?: "分享文件过大（上限 ${MAX_BRIDGE_FILE_BYTES / (1024 * 1024)} MiB）",
                                        null
                                    )
                                }
                            } else {
                                replySafe(result) { it.success(false) }
                            }
                            return@runBg
                        }
                        val safeName = file.name
                        val uri = FileProvider.getUriForFile(activity, "${activity.packageName}.fileprovider", file)
                        val intent = Intent(Intent.ACTION_SEND).apply {
                            type = mimeType
                            putExtra(Intent.EXTRA_STREAM, uri)
                            putExtra(Intent.EXTRA_TITLE, safeName)
                            clipData = ClipData.newRawUri(safeName, uri)
                            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                        }
                        mainHandler.post {
                            val launched = !detached && runCatching {
                                val chooser = Intent.createChooser(intent, "分享 $safeName").apply {
                                    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                                }
                                activity.startActivity(chooser)
                                true
                            }.getOrDefault(false)
                            replySafe(result) { it.success(launched) }
                        }
                        return@runBg
                    }.onFailure {
                        replySafe(result) { it.success(false) }
                    }
                }
            }
            "device.saveImage" -> {
                val rawBytes = call.argument<ByteArray>("bytes")
                val rawName = call.argument<String>("filename")?.trim() ?: "grassbag-${System.currentTimeMillis()}.png"
                val mimeType = call.argument<String>("mimeType")?.trim()?.ifEmpty { "image/png" } ?: "image/png"
                runBg(result) {
                    val res = runCatching {
                        if (rawBytes == null || rawBytes.isEmpty()) {
                            return@runCatching mapOf("ok" to false, "error" to "图片数据为空")
                        }
                        var safeName = sanitizeSafeFileName(rawName, "grassbag-${System.currentTimeMillis()}.png")
                        if (!safeName.contains('.')) {
                            val ext = when {
                                mimeType.contains("jpeg") || mimeType.contains("jpg") -> "jpg"
                                mimeType.contains("webp") -> "webp"
                                mimeType.contains("gif") -> "gif"
                                else -> "png"
                            }
                            safeName = "$safeName.$ext"
                        }
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                            val resolver = activity.contentResolver
                            val values = ContentValues().apply {
                                put(MediaStore.Images.Media.DISPLAY_NAME, safeName)
                                put(MediaStore.Images.Media.MIME_TYPE, mimeType)
                                put(MediaStore.Images.Media.RELATIVE_PATH, "${Environment.DIRECTORY_PICTURES}/GrassBag")
                                put(MediaStore.Images.Media.IS_PENDING, 1)
                            }
                            val uri = resolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, values)
                                ?: return@runCatching mapOf("ok" to false, "error" to "无法创建系统相册条目")
                            try {
                                val outStream = resolver.openOutputStream(uri)
                                if (outStream == null) {
                                    runCatching { resolver.delete(uri, null, null) }
                                    return@runCatching mapOf("ok" to false, "error" to "无法写入系统相册")
                                }
                                outStream.use { out ->
                                    out.write(rawBytes)
                                    out.flush()
                                }
                                values.clear()
                                values.put(MediaStore.Images.Media.IS_PENDING, 0)
                                resolver.update(uri, values, null, null)
                                mapOf("ok" to true, "location" to "Pictures/GrassBag/$safeName")
                            } catch (e: Throwable) {
                                runCatching { resolver.delete(uri, null, null) }
                                mapOf("ok" to false, "error" to (e.message ?: "保存失败"))
                            }
                        } else {
                            @Suppress("DEPRECATION")
                            val dir = File(
                                Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_PICTURES),
                                "GrassBag",
                            ).apply { mkdirs() }
                            val target = File(dir, safeName)
                            target.writeBytes(rawBytes)
                            mapOf("ok" to true, "location" to target.absolutePath)
                        }
                    }.getOrElse { e ->
                        mapOf("ok" to false, "error" to (e.message ?: "保存失败"))
                    }
                    replySafe(result) { it.success(res) }
                }
            }
            "lan.scan" -> {
                val port = call.argument<Int>("port") ?: 3080
                runBg(result) {
                    val found = scanLanHosts(port)
                    replySafe(result) { it.success(found) }
                }
            }
            "device.localIps" -> {
                runBg(result) {
                    val ips = collectAllLocalDeviceIps().toList()
                    replySafe(result) { it.success(ips) }
                }
            }
            "webview.getCookies" -> {
                val validatedUrl = validateWebViewCookieUrl(call.argument<String>("url"))
                if (validatedUrl == null) {
                    replySafe(result) { it.success(null) }
                    return
                }
                val guarded = wrapOnce(result)
                mainHandler.post {
                    val cm = runCatching { CookieManager.getInstance() }.getOrNull()
                    if (cm == null) {
                        replySafe(guarded) { it.success(null) }
                        return@post
                    }
                    runBg(guarded) {
                        val cookies = runCatching {
                            cm.flush()
                            cm.getCookie(validatedUrl.url)
                        }.getOrNull()
                        replySafe(guarded) { it.success(cookies) }
                    }
                }
            }
            "webview.setCookies" -> {
                val request = validateWebViewCookieSetRequest(
                    rawUrl = call.argument<String>("url"),
                    rawHeader = call.argument<String>("cookieHeader"),
                )
                if (request == null) {
                    replySafe(result) { it.success(false) }
                    return
                }
                val guarded = wrapOnce(result)
                val secureSuffix = if (request.isSecure) "; Secure" else ""
                val pairs = request.pairs
                mainHandler.post {
                    runCatching {
                        val cm = CookieManager.getInstance()
                        cm.setAcceptCookie(true)
                        val remaining = java.util.concurrent.atomic.AtomicInteger(pairs.size)
                        val settled = java.util.concurrent.atomic.AtomicBoolean(false)
                        val finishSet = {
                            if (settled.compareAndSet(false, true)) {
                                runBg(guarded) {
                                    runCatching { cm.flush() }
                                    replySafe(guarded) { it.success(true) }
                                }
                            }
                        }
                        for (pair in pairs) {
                            cm.setCookie(request.url, "${pair.asHeaderPair()}; Path=/$secureSuffix") {
                                if (remaining.decrementAndGet() <= 0) finishSet()
                            }
                        }
                        mainHandler.postDelayed({ finishSet() }, 2500L)
                    }.onFailure {
                        replySafe(guarded) { it.success(false) }
                    }
                }
            }
            "webview.clearCookies" -> {
                val guarded = wrapOnce(result)
                mainHandler.post {
                    runCatching {
                        val cm = CookieManager.getInstance()
                        val settled = java.util.concurrent.atomic.AtomicBoolean(false)
                        val finishClear = {
                            if (settled.compareAndSet(false, true)) {
                                runBg(guarded) {
                                    runCatching { cm.flush() }
                                    replySafe(guarded) { it.success(true) }
                                }
                            }
                        }
                        cm.removeAllCookies { finishClear() }
                        mainHandler.postDelayed({ finishClear() }, 2500L)
                    }.onFailure {
                        replySafe(guarded) { it.success(false) }
                    }
                }
            }
            "app.getVersion" -> {
                cachedVersionInfo?.let { cached ->
                    replySafe(result) { it.success(cached) }
                    return
                }
                runBg(result) {
                    val info = runCatching {
                        val pm = activity.packageManager
                        val pkgInfo = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                            pm.getPackageInfo(
                                activity.packageName,
                                android.content.pm.PackageManager.PackageInfoFlags.of(0),
                            )
                        } else {
                            @Suppress("DEPRECATION")
                            pm.getPackageInfo(activity.packageName, 0)
                        }
                        val versionCode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                            pkgInfo.longVersionCode
                        } else {
                            @Suppress("DEPRECATION")
                            pkgInfo.versionCode.toLong()
                        }
                        mapOf(
                            "versionName" to (pkgInfo.versionName ?: "0.1.0"),
                            "buildNumber" to versionCode.toInt(),
                            "packageName" to activity.packageName,
                        )
                    }.getOrElse {
                        mapOf(
                            "versionName" to "0.1.0",
                            "buildNumber" to 1,
                            "packageName" to activity.packageName,
                        )
                    }
                    cachedVersionInfo = info
                    replySafe(result) { it.success(info) }
                }
            }
            "app.getUpdatesDir" -> {
                val dir = File(activity.cacheDir, "updates").apply { mkdirs() }
                replySafe(result) { it.success(dir.absolutePath) }
            }
            "app.installApk" -> {
                val rawPath = call.argument<String>("path")?.trim() ?: ""
                val expectedSha256 = call.argument<String>("expectedSha256")?.trim()?.lowercase() ?: ""
                if (rawPath.isEmpty()) {
                    replySafe(result) { it.success("error:missing_path") }
                    return
                }
                runBg(result) {
                    val allowedDir = File(activity.cacheDir, "updates").canonicalFile
                    val apkFile = runCatching { File(rawPath).canonicalFile }.getOrNull()
                    val allowedPrefix = allowedDir.path.trimEnd(File.separatorChar) + File.separator
                    if (apkFile == null || !apkFile.path.startsWith(allowedPrefix)) {
                        replySafe(result) { it.success("error:invalid_apk_path") }
                        return@runBg
                    }
                    if (!apkFile.isFile || apkFile.length() <= 0L) {
                        replySafe(result) { it.success("error:file_not_found") }
                        return@runBg
                    }
                    if (expectedSha256.isNotEmpty()) {
                        val actualSha = computeFileSha256(apkFile)
                        if (actualSha == null || !actualSha.equals(expectedSha256, ignoreCase = true)) {
                            runCatching { apkFile.delete() }
                            replySafe(result) { it.success("error:sha256_mismatch") }
                            return@runBg
                        }
                    }
                    val verifyErr = verifyUpdateApkIdentity(apkFile)
                    if (verifyErr != null) {
                        runCatching { apkFile.delete() }
                        replySafe(result) { it.success("error:$verifyErr") }
                        return@runBg
                    }
                    mainHandler.post {
                        if (detached) return@post
                        if (!activity.packageManager.canRequestPackageInstalls()) {
                            runCatching {
                                val settingsIntent = Intent(
                                    Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                                    "package:${activity.packageName}".toUri(),
                                ).apply {
                                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                }
                                activity.startActivity(settingsIntent)
                            }
                            replySafe(result) { it.success("permission_required") }
                            return@post
                        }
                        val outcome = runCatching {
                            val apkUri = FileProvider.getUriForFile(
                                activity,
                                "${activity.packageName}.fileprovider",
                                apkFile,
                            )
                            val installIntent = Intent(Intent.ACTION_VIEW).apply {
                                setDataAndType(apkUri, "application/vnd.android.package-archive")
                                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_GRANT_READ_URI_PERMISSION)
                            }
                            activity.startActivity(installIntent)
                            "started"
                        }.getOrElse { err ->
                            "error:${err.message ?: err.javaClass.simpleName}"
                        }
                    replySafe(result) { it.success(outcome) }
                    }
                }
            }
            "share.takePending" -> {
                val list = synchronized(lifecycleLock) {
                    if (pendingSharedPayloads.isEmpty()) {
                        emptyList<Map<String, Any?>>()
                    } else {
                        val copy = ArrayList(pendingSharedPayloads)
                        pendingSharedPayloads.clear()
                        copy
                    }
                }
                replySafe(result) { it.success(list) }
            }
            "service.takePendingNotificationActions" -> {
                val list = drainQueuedNotificationActions(activity.applicationContext)
                replySafe(result) { it.success(list) }
            }
            "device.powerThermalStatus" -> {
                replySafe(result) { it.success(readPowerThermalSnapshot()) }
            }
            "speech.isAvailable" -> {
                mainHandler.post {
                    val ok = !detached && runCatching {
                        SpeechRecognizer.isRecognitionAvailable(activity.applicationContext)
                    }.getOrDefault(false)
                    replySafe(result) { it.success(ok) }
                }
            }
            "speech.startListening" -> {
                val localeTag = call.argument<String>("locale")?.trim().orEmpty()
                startNativeSpeechRecognition(localeTag, result)
            }
            "speech.stopListening" -> {
                mainHandler.post {
                    runCatching { speechRecognizer?.stopListening() }
                    replySafe(result) { it.success(true) }
                }
            }
            "speech.cancelListening" -> {
                mainHandler.post {
                    runCatching { speechRecognizer?.cancel() }
                    replySafe(result) { it.success(true) }
                }
            }
            "speech.startWavRecording" -> {
                startNativeWavRecording(result)
            }
            "speech.stopWavRecording" -> {
                stopNativeWavRecording(result)
            }
            "tts.speak" -> {
                val text = call.argument<String>("text")?.trim().orEmpty()
                val utteranceId = call.argument<String>("utteranceId")?.trim()?.ifEmpty { "gb-tts" } ?: "gb-tts"
                speakWithNativeTts(text, utteranceId, result)
            }
            "tts.stop" -> {
                mainHandler.post {
                    pendingTtsSpeech = null
                    val stoppedId = currentTtsUtteranceId
                    currentTtsUtteranceId = null
                    runCatching { ttsEngine?.stop() }
                    sendEvent(
                        "tts.state",
                        if (!stoppedId.isNullOrEmpty()) {
                            mapOf("state" to "stopped", "utteranceId" to stoppedId)
                        } else {
                            mapOf("state" to "stopped")
                        }
                    )
                    replySafe(result) { it.success(true) }
                }
            }
            "clipboard.readItem" -> {
                readClipboardBinaryItem(result)
            }
            "scripting.takePending" -> {
                val list = synchronized(lifecycleLock) {
                    if (pendingScriptingImports.isEmpty()) {
                        emptyList<Map<String, Any?>>()
                    } else {
                        val copy = ArrayList(pendingScriptingImports)
                        pendingScriptingImports.clear()
                        copy
                    }
                }
                replySafe(result) { it.success(list) }
            }
            "audio.play" -> {
                val src = (call.argument<String>("source") ?: call.argument<String>("url") ?: "").trim()
                val vol = (call.argument<Number>("volume")?.toFloat() ?: 1.0f).coerceIn(0f, 1f)
                playAudioAndroid(src, vol, result)
            }
            "audio.pause" -> {
                val ok = synchronized(audioLock) {
                    runCatching {
                        val mp = mediaPlayer
                        if (mp != null && mp.isPlaying) {
                            mp.pause()
                            true
                        } else false
                    }.getOrDefault(false)
                }
                replySafe(result) { it.success(ok) }
            }
            "audio.resume" -> {
                val ok = synchronized(audioLock) {
                    runCatching {
                        val mp = mediaPlayer
                        if (mp != null && !mp.isPlaying) {
                            mp.start()
                            true
                        } else false
                    }.getOrDefault(false)
                }
                replySafe(result) { it.success(ok) }
            }
            "audio.stop" -> {
                stopAudioPlayer()
                replySafe(result) { it.success(true) }
            }
            "audio.setVolume" -> {
                val vol = (call.argument<Number>("volume")?.toFloat() ?: 1.0f).coerceIn(0f, 1f)
                synchronized(audioLock) {
                    runCatching { mediaPlayer?.setVolume(vol, vol) }
                }
                replySafe(result) { it.success(true) }
            }
            "device.getLocation" -> {
                getCurrentLocationAndroid(result)
            }
            else -> {
                if (!miniAppSystemBridge.tryHandle(call, result)) {
                    replySafe(result) { it.notImplemented() }
                }
            }
        }
    }

    private fun computeFileSha256(file: File): String? = runCatching {
        val md = MessageDigest.getInstance("SHA-256")
        FileInputStream(file).use { input ->
            val buf = ByteArray(64 * 1024)
            while (true) {
                val n = input.read(buf)
                if (n <= 0) break
                md.update(buf, 0, n)
            }
        }
        md.digest().joinToString("") { "%02x".format(it) }
    }.getOrNull()

    private fun extractSigningCertDigests(pkgInfo: android.content.pm.PackageInfo): Set<String> {
        val out = LinkedHashSet<String>()
        val md = MessageDigest.getInstance("SHA-256")
        fun addCertBytes(raw: ByteArray?) {
            if (raw == null || raw.isEmpty()) return
            md.reset()
            out.add(md.digest(raw).joinToString("") { "%02x".format(it) })
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            val info = pkgInfo.signingInfo
            if (info != null) {
                val list = if (info.hasMultipleSigners()) info.apkContentsSigners else info.signingCertificateHistory
                list?.forEach { addCertBytes(it.toByteArray()) }
            }
        }
        if (out.isEmpty()) {
            @Suppress("DEPRECATION")
            pkgInfo.signatures?.forEach { addCertBytes(it.toByteArray()) }
        }
        return out
    }

    private fun verifyUpdateApkIdentity(apkFile: File): String? {
        val pm = activity.packageManager
        val archiveInfo = runCatching {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                pm.getPackageArchiveInfo(
                    apkFile.absolutePath,
                    PackageManager.PackageInfoFlags.of(PackageManager.GET_SIGNING_CERTIFICATES.toLong()),
                )
            } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                @Suppress("DEPRECATION")
                pm.getPackageArchiveInfo(apkFile.absolutePath, PackageManager.GET_SIGNING_CERTIFICATES)
            } else {
                @Suppress("DEPRECATION")
                pm.getPackageArchiveInfo(apkFile.absolutePath, PackageManager.GET_SIGNATURES)
            }
        }.getOrNull() ?: return "invalid_apk_archive"

        if (archiveInfo.packageName != activity.packageName) {
            return "package_name_mismatch"
        }

        val installedInfo = runCatching {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                pm.getPackageInfo(
                    activity.packageName,
                    PackageManager.PackageInfoFlags.of(PackageManager.GET_SIGNING_CERTIFICATES.toLong()),
                )
            } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                @Suppress("DEPRECATION")
                pm.getPackageInfo(activity.packageName, PackageManager.GET_SIGNING_CERTIFICATES)
            } else {
                @Suppress("DEPRECATION")
                pm.getPackageInfo(activity.packageName, PackageManager.GET_SIGNATURES)
            }
        }.getOrNull() ?: return "installed_signature_unavailable"

        val apkSigners = runCatching { extractSigningCertDigests(archiveInfo) }.getOrDefault(emptySet())
        val installedSigners = runCatching { extractSigningCertDigests(installedInfo) }.getOrDefault(emptySet())
        if (apkSigners.isEmpty() || installedSigners.isEmpty() || apkSigners.none { it in installedSigners }) {
            return "signature_mismatch"
        }
        return null
    }

    private fun readPermissionsStatus(): Map<String, Any> {
        val ctx = activity.applicationContext
        val pm = ctx.getSystemService(Activity.POWER_SERVICE) as PowerManager
        val am = ctx.getSystemService(Context.ACTIVITY_SERVICE) as? android.app.ActivityManager
        val batteryIgnored = pm.isIgnoringBatteryOptimizations(ctx.packageName)
        val backgroundRestricted = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            runCatching { am?.isBackgroundRestricted == true }.getOrDefault(false)
        } else false
        val overlayOk = Settings.canDrawOverlays(ctx)
        val storageOk = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            Environment.isExternalStorageManager()
        } else {
            ContextCompat.checkSelfPermission(ctx, Manifest.permission.READ_EXTERNAL_STORAGE) == PackageManager.PERMISSION_GRANTED &&
                ContextCompat.checkSelfPermission(ctx, Manifest.permission.WRITE_EXTERNAL_STORAGE) == PackageManager.PERMISSION_GRANTED
        }
        val notificationsEnabledAtSystem = runCatching {
            NotificationManagerCompat.from(ctx).areNotificationsEnabled()
        }.getOrDefault(true)
        val notificationsOk = notificationsEnabledAtSystem && if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            ContextCompat.checkSelfPermission(ctx, Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED
        } else true
        val microphoneOk = ContextCompat.checkSelfPermission(ctx, Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED
        val a11yRunning = GrassBagAccessibilityService.isRunning()
        val a11ySystemBound = GrassBagAccessibilityService.isSystemServiceActive(ctx)
        val a11ySettingOn = GrassBagAccessibilityService.isSettingEnabled(ctx, precheckedSystemBound = a11ySystemBound)
        val shizukuInstalled = cachedShizukuInstalled ?: AdbPrivilegeController.isShizukuInstalled(ctx)
            .also { cachedShizukuInstalled = it }
        val shizukuRunning = AdbPrivilegeController.isShizukuRunning()
        val shizukuAuthorized = AdbPrivilegeController.isShizukuAuthorized()
        val shizukuHealthy = shizukuAuthorized && AdbPrivilegeController.isShizukuHealthy(forceProbe = false)
        val shizukuUid = if (shizukuAuthorized) AdbPrivilegeController.getShizukuUid() else -1
        val writeSecureSettingsGranted = AdbPrivilegeController.hasWriteSecureSettingsPermission(ctx)
        val activePrivChannel = AdbPrivilegeController.activePrivilegeChannel()
        return mapOf(
            "accessibilityEnabled" to a11yRunning,
            "accessibilitySettingEnabled" to a11ySettingOn,
            "accessibilitySystemBound" to a11ySystemBound,
            "overlayGranted" to overlayOk,
            "allFilesGranted" to storageOk,
            "batteryOptIgnored" to batteryIgnored,
            "backgroundRestricted" to backgroundRestricted,
            "engineServiceActive" to GrassBagEngineService.isServiceActive(),
            "notificationsGranted" to notificationsOk,
            "microphoneGranted" to microphoneOk,
            "shizukuInstalled" to shizukuInstalled,
            "shizukuRunning" to shizukuRunning,
            "shizukuAuthorized" to shizukuAuthorized,
            "shizukuHealthy" to shizukuHealthy,
            "shizukuUid" to shizukuUid,
            "writeSecureSettingsGranted" to writeSecureSettingsGranted,
            "adbPrivilegeReady" to (activePrivChannel != "none"),
            "activePrivilegeChannel" to activePrivChannel,
            "sdkInt" to Build.VERSION.SDK_INT
        )
    }

    private fun requestRuntimePermission(target: String, result: MethodChannel.Result) {
        val perms = when (target) {
            "notifications" -> if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                arrayOf(Manifest.permission.POST_NOTIFICATIONS)
            } else emptyArray()
            "microphone" -> arrayOf(Manifest.permission.RECORD_AUDIO)
            "camera" -> arrayOf(Manifest.permission.CAMERA)
            "location" -> arrayOf(
                Manifest.permission.ACCESS_COARSE_LOCATION,
                Manifest.permission.ACCESS_FINE_LOCATION,
            )
            "storage" -> if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
                arrayOf(Manifest.permission.READ_EXTERNAL_STORAGE, Manifest.permission.WRITE_EXTERNAL_STORAGE)
            } else emptyArray()
            else -> emptyArray()
        }
        if (perms.isEmpty()) {
            val alreadyGranted = when (target) {
                "notifications" -> runCatching {
                    NotificationManagerCompat.from(activity).areNotificationsEnabled()
                }.getOrDefault(true)
                "storage" -> Build.VERSION.SDK_INT < Build.VERSION_CODES.R || Environment.isExternalStorageManager()
                else -> false
            }
            if (!alreadyGranted) {
                openPermissionScreen(target)
            }
            replySafe(result) { it.success(mapOf("granted" to alreadyGranted, "permanentlyDenied" to false)) }
            return
        }
        val allGranted = perms.all {
            ContextCompat.checkSelfPermission(activity, it) == PackageManager.PERMISSION_GRANTED
        }
        if (allGranted) {
            replySafe(result) { it.success(mapOf("granted" to true, "permanentlyDenied" to false)) }
            return
        }
        pendingPermResult?.let { prev ->
            replySafe(prev) { it.success(mapOf("granted" to false, "permanentlyDenied" to false)) }
        }
        pendingPermResult = result
        runCatching {
            ActivityCompat.requestPermissions(activity, perms, REQ_RUNTIME_PERM)
        }.onFailure {
            pendingPermResult = null
            replySafe(result) { it.success(mapOf("granted" to false, "permanentlyDenied" to false)) }
        }
    }

    fun handleRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ): Boolean {
        if (privateCamera.permission(requestCode, permissions, grantResults)) return true
        if (requestCode == REQ_CAMERA_PERM) {
            val res = pendingCameraPermResult ?: return false
            pendingCameraPermResult = null
            val granted = grantResults.isNotEmpty() && grantResults.all { it == PackageManager.PERMISSION_GRANTED }
            if (granted) {
                launchCameraCaptureIntent(res)
            } else {
                replySafe(res) { it.success(null) }
            }
            return true
        }
        if (requestCode != REQ_RUNTIME_PERM) return false
        val res = pendingPermResult ?: return false
        pendingPermResult = null
        val granted = grantResults.isNotEmpty() && grantResults.all { it == PackageManager.PERMISSION_GRANTED }
        val permanentlyDenied = !granted && permissions.isNotEmpty() && permissions.any { perm ->
            !ActivityCompat.shouldShowRequestPermissionRationale(activity, perm)
        }
        replySafe(res) { it.success(mapOf("granted" to granted, "permanentlyDenied" to permanentlyDenied)) }
        return true
    }

    private fun openPermissionScreen(target: String) {
        val pkgUri = "package:${activity.packageName}".toUri()
        val appDetails = Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, pkgUri)
        val candidates: List<Intent> = when (target) {
            "accessibility" -> {
                AdbPrivilegeController.noteManualAccessibilitySettingsOpened()
                val componentName = ComponentName(
                    activity.packageName,
                    GrassBagAccessibilityService::class.java.name
                ).flattenToString()
                val highlightArgs = Bundle().apply {
                    putString(":settings:fragment_args_key", componentName)
                }
                val highlighted = Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS).apply {
                    putExtra(":settings:fragment_args_key", componentName)
                    putExtra(":settings:show_fragment_args", highlightArgs)
                }
                listOf(highlighted, Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS), appDetails)
            }
            "overlay" -> listOf(
                Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION, pkgUri),
                Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION),
                appDetails
            )
            "storage" -> if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                listOf(
                    Intent(Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION, pkgUri),
                    Intent(Settings.ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION),
                    appDetails
                )
            } else {
                listOf(appDetails)
            }
            "battery" -> listOf(
                Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS, pkgUri),
                Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS),
                appDetails
            )
            "oem_keepalive" -> buildList {
                val brand = "${Build.MANUFACTURER} ${Build.BRAND}".lowercase()
                fun comp(pkg: String, cls: String) = Intent().setComponent(ComponentName(pkg, cls))
                when {
                    brand.contains("vivo") || brand.contains("iqoo") -> {
                        add(comp("com.iqoo.powersaving", "com.iqoo.powersaving.PowerSavingManagerActivity"))
                        add(comp("com.vivo.abe", "com.vivo.applicationbehaviorengine.ui.ExcessivePowerManagerActivity"))
                        add(comp("com.vivo.permissionmanager", "com.vivo.permissionmanager.activity.BgStartUpManagerActivity"))
                        add(comp("com.iqoo.secure", "com.iqoo.secure.ui.phoneoptimize.BgStartUpManager"))
                    }
                    brand.contains("xiaomi") || brand.contains("redmi") || brand.contains("poco") -> {
                        add(comp("com.miui.powerkeeper", "com.miui.powerkeeper.ui.HiddenAppsConfigActivity")
                            .putExtra("package_name", activity.packageName)
                            .putExtra("package_label", "GrassBag"))
                        add(comp("com.miui.securitycenter", "com.miui.permcenter.autostart.AutoStartManagementActivity"))
                    }
                    brand.contains("oppo") || brand.contains("realme") || brand.contains("oneplus") -> {
                        add(comp("com.oplus.battery", "com.oplus.powermanager.fuelgaue.PowerConsumptionActivity"))
                        add(comp("com.coloros.safecenter", "com.coloros.safecenter.startupapp.StartupAppListActivity"))
                        add(comp("com.oplus.safecenter", "com.oplus.safecenter.startupapp.StartupAppListActivity"))
                    }
                    brand.contains("huawei") || brand.contains("honor") -> {
                        add(comp("com.huawei.systemmanager", "com.huawei.systemmanager.startupmgr.ui.StartupNormalAppListActivity"))
                        add(comp("com.hihonor.systemmanager", "com.hihonor.systemmanager.startupmgr.ui.StartupNormalAppListActivity"))
                    }
                    brand.contains("samsung") -> {
                        add(comp("com.samsung.android.lool", "com.samsung.android.sm.battery.ui.BatteryActivity"))
                    }
                }
                val pm = activity.getSystemService(Context.POWER_SERVICE) as? PowerManager
                val alreadyIgnoringBatteryOpt =
                    runCatching { pm?.isIgnoringBatteryOptimizations(activity.packageName) == true }.getOrDefault(false)
                if (!alreadyIgnoringBatteryOpt) {
                    add(Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS, pkgUri))
                }
                add(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))
                add(appDetails)
            }
            "notifications" -> listOf(
                Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).putExtra(Settings.EXTRA_APP_PACKAGE, activity.packageName),
                appDetails
            )
            "shizuku" -> {
                val launch = activity.packageManager.getLaunchIntentForPackage("moe.shizuku.privileged.api")
                val web = Intent(Intent.ACTION_VIEW, "https://shizuku.rikka.app/zh-hans/".toUri())
                if (launch != null) listOf(launch, web, appDetails) else listOf(web, appDetails)
            }
            "wireless_debugging", "developer_options" -> {
                val devEnabled = runCatching {
                    Settings.Global.getInt(
                        activity.contentResolver,
                        Settings.Global.DEVELOPMENT_SETTINGS_ENABLED,
                        0
                    ) == 1
                }.getOrDefault(false)
                if (!devEnabled && target == "developer_options") {
                    listOf(
                        Intent(Settings.ACTION_DEVICE_INFO_SETTINGS),
                        Intent(Settings.ACTION_APPLICATION_DEVELOPMENT_SETTINGS),
                        Intent(Settings.ACTION_SETTINGS)
                    )
                } else {
                    val highlightKey = if (target == "wireless_debugging") "toggle_adb_wireless" else "enable_adb"
                    val highlightArgs = Bundle().apply {
                        putString(":settings:fragment_args_key", highlightKey)
                    }
                    val highlightedDev = Intent(Settings.ACTION_APPLICATION_DEVELOPMENT_SETTINGS).apply {
                        putExtra(":settings:fragment_args_key", highlightKey)
                        putExtra(":settings:show_fragment_args", highlightArgs)
                    }
                    buildList {
                        if (target == "wireless_debugging") {
                            // Direct AOSP / OEM SubSettings launch into WirelessDebuggingFragment where available
                            add(
                                Intent(Intent.ACTION_MAIN).apply {
                                    setClassName("com.android.settings", "com.android.settings.SubSettings")
                                    putExtra(":settings:show_fragment", "com.android.settings.development.WirelessDebuggingFragment")
                                    putExtra(":settings:show_fragment_title", "无线调试")
                                }
                            )
                        }
                        add(highlightedDev)
                        add(Intent(Settings.ACTION_APPLICATION_DEVELOPMENT_SETTINGS))
                        add(Intent(Settings.ACTION_DEVICE_INFO_SETTINGS))
                        add(Intent(Settings.ACTION_SETTINGS))
                    }
                }
            }
            "device_info" -> listOf(
                Intent(Settings.ACTION_DEVICE_INFO_SETTINGS),
                Intent(Settings.ACTION_SETTINGS)
            )
            else -> listOf(appDetails)
        }
        for (intent in candidates) {
            val ok = runCatching {
                activity.startActivity(intent)
                true
            }.getOrDefault(false)
            if (ok) return
        }
    }

    private fun launchDocumentPicker(mime: String, result: MethodChannel.Result) {
        if (!attachmentPickerCallbacks.begin(REQ_PICK_FILE, result)) {
            replySafe(result) { it.success(null) }
            return
        }
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = mime
        }
        runCatching {
            activity.startActivityForResult(intent, REQ_PICK_FILE)
        }.onFailure {
            attachmentPickerCallbacks.take(REQ_PICK_FILE)
            replySafe(result) { it.success(null) }
        }
    }

    private fun launchCameraPicker(result: MethodChannel.Result) {
        if (ContextCompat.checkSelfPermission(activity, Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED) {
            pendingCameraPermResult?.let { replySafe(it) { r -> r.success(null) } }
            pendingCameraPermResult = result
            runCatching {
                ActivityCompat.requestPermissions(activity, arrayOf(Manifest.permission.CAMERA), REQ_CAMERA_PERM)
            }.onFailure {
                pendingCameraPermResult = null
                replySafe(result) { it.success(null) }
            }
            return
        }
        launchCameraCaptureIntent(result)
    }

    private fun launchCameraCaptureIntent(result: MethodChannel.Result) {
        if (!attachmentPickerCallbacks.begin(REQ_CAMERA, result)) {
            replySafe(result) { it.success(null) }
            return
        }
        runCatching {
            val camDir = File(activity.cacheDir, "camera").apply { mkdirs() }
            val photo = File(camDir, "gb_photo_${System.currentTimeMillis()}.jpg")
            pendingCameraFile = photo
            val uri = FileProvider.getUriForFile(activity, "${activity.packageName}.fileprovider", photo)
            pendingCameraUri = uri
            val intent = Intent(MediaStore.ACTION_IMAGE_CAPTURE).apply {
                putExtra(MediaStore.EXTRA_OUTPUT, uri)
                clipData = ClipData.newRawUri("", uri)
                addFlags(Intent.FLAG_GRANT_WRITE_URI_PERMISSION or Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            activity.startActivityForResult(intent, REQ_CAMERA)
        }.onFailure {
            attachmentPickerCallbacks.take(REQ_CAMERA)
            pendingCameraUri?.let { uri ->
                runCatching {
                    activity.revokeUriPermission(
                        uri,
                        Intent.FLAG_GRANT_WRITE_URI_PERMISSION or Intent.FLAG_GRANT_READ_URI_PERMISSION
                    )
                }
            }
            pendingCameraUri = null
            pendingCameraFile?.let { runCatching { it.delete() } }
            pendingCameraFile = null
            replySafe(result) { it.success(null) }
        }
    }

    fun handleActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != REQ_PICK_FILE && requestCode != REQ_CAMERA) return false
        // The original Flutter callback and request kind are the ownership fence.
        // Never read or promote an abandoned camera result to generic incoming share.
        val res = attachmentPickerCallbacks.take(requestCode)
        val cameraPhoto = if (requestCode == REQ_CAMERA) pendingCameraFile else null
        val cameraUri = if (requestCode == REQ_CAMERA) pendingCameraUri else null
        if (requestCode == REQ_CAMERA) {
            pendingCameraFile = null
            pendingCameraUri = null
            cameraUri?.let { uri ->
                runCatching {
                    activity.revokeUriPermission(
                        uri,
                        Intent.FLAG_GRANT_WRITE_URI_PERMISSION or Intent.FLAG_GRANT_READ_URI_PERMISSION
                    )
                }
            }
        }
        if (res == null) {
            cameraPhoto?.let { runCatching { it.delete() } }
            return true
        }

        if (resultCode != Activity.RESULT_OK) {
            cameraPhoto?.let { runCatching { it.delete() } }
            replySafe(res) { it.success(null) }
            return true
        }

        if (requestCode == REQ_CAMERA) {
            if (cameraPhoto == null || !cameraPhoto.exists()) {
                replySafe(res) { it.success(null) }
                return true
            }
            runBg(res) {
                val payload = readAndCompressCameraPhoto(cameraPhoto)
                replySafe(res) { it.success(payload) }
            }
            return true
        }

        val uri = data?.data
        if (uri == null) {
            replySafe(res) { it.success(null) }
            return true
        }
        runBg(res) {
            val meta = readPickedUri(uri, allowOwnDocumentsProvider = true)
            replySafe(res) { it.success(meta) }
        }
        return true
    }

    private fun compressAndRotateImageBytes(
        rawBytes: ByteArray,
        origMime: String,
        maxBytes: Int = 2 * 1024 * 1024
    ): Pair<ByteArray, String> {
        val lowerMime = origMime.lowercase()
        val isHeic = lowerMime.contains("heic") || lowerMime.contains("heif")
        val orientation = runCatching {
            ExifInterface(ByteArrayInputStream(rawBytes)).getAttributeInt(
                ExifInterface.TAG_ORIENTATION,
                ExifInterface.ORIENTATION_NORMAL
            )
        }.getOrDefault(ExifInterface.ORIENTATION_NORMAL)
        val needsRotation = orientation != ExifInterface.ORIENTATION_NORMAL &&
            orientation != ExifInterface.ORIENTATION_UNDEFINED
        if (!isHeic && !needsRotation && rawBytes.size <= maxBytes) {
            return rawBytes to origMime
        }

        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(rawBytes, 0, rawBytes.size, bounds)
        var sample = 1
        val maxDim = maxOf(bounds.outWidth, bounds.outHeight)
        while (maxDim > 0 && maxDim / sample > 2048) sample *= 2
        val opts = BitmapFactory.Options().apply { inSampleSize = sample }
        var bmp = BitmapFactory.decodeByteArray(rawBytes, 0, rawBytes.size, opts) ?: return rawBytes to origMime
        try {
            if (needsRotation) {
                val matrix = Matrix()
                when (orientation) {
                    ExifInterface.ORIENTATION_ROTATE_90 -> matrix.postRotate(90f)
                    ExifInterface.ORIENTATION_ROTATE_180 -> matrix.postRotate(180f)
                    ExifInterface.ORIENTATION_ROTATE_270 -> matrix.postRotate(270f)
                    ExifInterface.ORIENTATION_FLIP_HORIZONTAL -> matrix.preScale(-1f, 1f)
                    ExifInterface.ORIENTATION_FLIP_VERTICAL -> matrix.preScale(1f, -1f)
                    ExifInterface.ORIENTATION_TRANSPOSE -> {
                        matrix.postRotate(90f); matrix.postScale(-1f, 1f)
                    }
                    ExifInterface.ORIENTATION_TRANSVERSE -> {
                        matrix.postRotate(270f); matrix.postScale(-1f, 1f)
                    }
                }
                if (!matrix.isIdentity) {
                    val rotated = Bitmap.createBitmap(bmp, 0, 0, bmp.width, bmp.height, matrix, true)
                    if (rotated !== bmp) {
                        bmp.recycle()
                        bmp = rotated
                    }
                }
            }
            val preserveAlpha = (lowerMime.contains("png") || lowerMime.contains("webp")) && bmp.hasAlpha()
            if (preserveAlpha) {
                if (lowerMime.contains("png")) {
                    val pngOut = ByteArrayOutputStream()
                    bmp.compress(Bitmap.CompressFormat.PNG, 100, pngOut)
                    val pngBytes = pngOut.toByteArray()
                    if (pngBytes.size <= maxBytes) {
                        return pngBytes to "image/png"
                    }
                }
                var quality = 86
                var compressed: ByteArray
                do {
                    val baos = ByteArrayOutputStream()
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                        bmp.compress(Bitmap.CompressFormat.WEBP_LOSSY, quality, baos)
                    } else {
                        @Suppress("DEPRECATION")
                        bmp.compress(Bitmap.CompressFormat.WEBP, quality, baos)
                    }
                    compressed = baos.toByteArray()
                    quality -= 12
                } while (compressed.size > maxBytes && quality >= 35)
                return compressed to "image/webp"
            }
            var quality = 86
            var compressed: ByteArray
            do {
                val baos = ByteArrayOutputStream()
                bmp.compress(Bitmap.CompressFormat.JPEG, quality, baos)
                compressed = baos.toByteArray()
                quality -= 12
            } while (compressed.size > maxBytes && quality >= 35)
            return compressed to "image/jpeg"
        } finally {
            bmp.recycle()
        }
    }

    private fun readAndCompressCameraPhoto(photo: File): Map<String, Any>? {
        return try {
            val path = photo.absolutePath
            val orientation = runCatching {
                ExifInterface(path).getAttributeInt(
                    ExifInterface.TAG_ORIENTATION,
                    ExifInterface.ORIENTATION_NORMAL
                )
            }.getOrDefault(ExifInterface.ORIENTATION_NORMAL)
            val needsRotation = orientation != ExifInterface.ORIENTATION_NORMAL &&
                orientation != ExifInterface.ORIENTATION_UNDEFINED
            val maxBytes = 2 * 1024 * 1024
            if (!needsRotation && photo.length() in 1L..maxBytes.toLong()) {
                val directBytes = photo.readBytes()
                return mapOf(
                    "name" to photo.name,
                    "mimeType" to "image/jpeg",
                    "size" to directBytes.size,
                    "bytes" to directBytes
                )
            }
            // Decode directly from disk with inSampleSize so 50MP+ camera photos never OOM JVM heap!
            val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            BitmapFactory.decodeFile(path, bounds)
            var sample = 1
            val maxDim = maxOf(bounds.outWidth, bounds.outHeight)
            while (maxDim > 0 && maxDim / sample > 2048) sample *= 2
            val opts = BitmapFactory.Options().apply { inSampleSize = sample }
            var bmp = BitmapFactory.decodeFile(path, opts)
                ?: return mapOf("name" to photo.name, "mimeType" to "image/jpeg", "error" to "无法解码拍摄照片")
            val finalBytes = try {
                if (needsRotation) {
                    val matrix = Matrix()
                    when (orientation) {
                        ExifInterface.ORIENTATION_ROTATE_90 -> matrix.postRotate(90f)
                        ExifInterface.ORIENTATION_ROTATE_180 -> matrix.postRotate(180f)
                        ExifInterface.ORIENTATION_ROTATE_270 -> matrix.postRotate(270f)
                        ExifInterface.ORIENTATION_FLIP_HORIZONTAL -> matrix.preScale(-1f, 1f)
                        ExifInterface.ORIENTATION_FLIP_VERTICAL -> matrix.preScale(1f, -1f)
                        ExifInterface.ORIENTATION_TRANSPOSE -> {
                            matrix.postRotate(90f); matrix.postScale(-1f, 1f)
                        }
                        ExifInterface.ORIENTATION_TRANSVERSE -> {
                            matrix.postRotate(270f); matrix.postScale(-1f, 1f)
                        }
                    }
                    if (!matrix.isIdentity) {
                        val rotated = Bitmap.createBitmap(bmp, 0, 0, bmp.width, bmp.height, matrix, true)
                        if (rotated !== bmp) {
                            bmp.recycle()
                            bmp = rotated
                        }
                    }
                }
                var quality = 86
                var compressed: ByteArray
                do {
                    val baos = ByteArrayOutputStream()
                    bmp.compress(Bitmap.CompressFormat.JPEG, quality, baos)
                    compressed = baos.toByteArray()
                    quality -= 12
                } while (compressed.size > maxBytes && quality >= 35)
                compressed
            } finally {
                bmp.recycle()
            }
            if (finalBytes.size > 4 * 1024 * 1024) {
                mapOf("name" to photo.name, "mimeType" to "image/jpeg", "error" to "拍摄照片超过 4 MB 大小上限")
            } else {
                mapOf(
                    "name" to photo.name,
                    "mimeType" to "image/jpeg",
                    "size" to finalBytes.size,
                    "bytes" to finalBytes
                )
            }
        } catch (e: Throwable) {
            mapOf("name" to photo.name, "mimeType" to "image/jpeg", "error" to (e.message ?: "读取照片失败"))
        } finally {
            runCatching { photo.delete() }
        }
    }

    private fun collectOwnProviderAuthorities(): Set<String> {
        val pkg = activity.packageName
        val out = LinkedHashSet<String>()
        out.add(pkg)
        out.add("$pkg.fileprovider")
        out.add("$pkg.documents")
        out.add("$pkg.shizuku")
        out.add("$pkg.vdisp.bridge")
        runCatching {
            val pm = activity.packageManager
            val pkgInfo = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                pm.getPackageInfo(
                    pkg,
                    PackageManager.PackageInfoFlags.of(PackageManager.GET_PROVIDERS.toLong())
                )
            } else {
                @Suppress("DEPRECATION")
                pm.getPackageInfo(pkg, PackageManager.GET_PROVIDERS)
            }
            pkgInfo.providers?.forEach { provider ->
                provider.authority?.split(';')?.forEach { auth ->
                    val clean = auth.trim()
                    if (clean.isNotEmpty()) out.add(clean)
                }
            }
        }
        return out
    }

    private fun collectAppPrivateDirs(): List<File> {
        val ctx = activity.applicationContext
        val dirs = LinkedHashSet<File>()
        runCatching { ctx.dataDir }.getOrNull()?.let { dirs.add(it) }
        runCatching { ctx.filesDir }.getOrNull()?.let { f ->
            dirs.add(f)
            f.parentFile?.let { dirs.add(it) }
        }
        runCatching { ctx.cacheDir }.getOrNull()?.let { dirs.add(it) }
        runCatching { ctx.noBackupFilesDir }.getOrNull()?.let { dirs.add(it) }
        runCatching { ctx.codeCacheDir }.getOrNull()?.let { dirs.add(it) }
        runCatching { ctx.getExternalFilesDir(null) }.getOrNull()?.let { dirs.add(it) }
        runCatching { ctx.externalCacheDir }.getOrNull()?.let { dirs.add(it) }
        runCatching { ctx.obbDir }.getOrNull()?.let { dirs.add(it) }
        runCatching { ctx.getExternalFilesDirs(null) }.getOrNull()?.forEach { it?.let(dirs::add) }
        runCatching { ctx.externalCacheDirs }.getOrNull()?.forEach { it?.let(dirs::add) }
        runCatching { ctx.obbDirs }.getOrNull()?.forEach { it?.let(dirs::add) }
        return dirs.toList()
    }

    private fun collectAllowedPublicFileRoots(): List<File> {
        val roots = LinkedHashSet<File>()
        runCatching { Environment.getExternalStorageDirectory() }.getOrNull()?.let { roots.add(it) }
        roots.add(File("/storage"))
        roots.add(File("/sdcard"))
        return roots.toList()
    }

    private fun validateUriForRead(
        uri: Uri,
        allowOwnDocumentsProvider: Boolean = false,
    ): IncomingUriValidationResult {
        val ownAuthorities = collectOwnProviderAuthorities()
        val privateDirs = collectAppPrivateDirs()
        val publicRoots = collectAllowedPublicFileRoots()
        val rawStr = uri.toString()
        val componentCheck = validateIncomingUriComponents(
            scheme = uri.scheme,
            authority = uri.authority,
            encodedAuthority = uri.encodedAuthority,
            path = uri.path,
            encodedPath = uri.encodedPath,
            hasQuery = !uri.encodedQuery.isNullOrEmpty() || rawStr.substringBefore('#').contains('?'),
            hasFragment = !uri.encodedFragment.isNullOrEmpty() || rawStr.contains('#'),
            packageName = activity.packageName,
            ownAuthorities = ownAuthorities,
            appPrivateDirs = privateDirs,
            allowedPublicFileRoots = publicRoots,
            allowOwnDocumentsProvider = allowOwnDocumentsProvider,
        )
        if (!componentCheck.allowed) return componentCheck

        return validateIncomingContentUri(
            rawUri = rawStr,
            packageName = activity.packageName,
            ownAuthorities = ownAuthorities,
            appPrivateDirs = privateDirs,
            allowedPublicFileRoots = publicRoots,
            allowOwnDocumentsProvider = allowOwnDocumentsProvider,
        )
    }

    private fun readPickedUri(
        uri: Uri,
        allowOwnDocumentsProvider: Boolean = false,
    ): Map<String, Any>? = runCatching {
        val validation = validateUriForRead(uri, allowOwnDocumentsProvider = allowOwnDocumentsProvider)
        if (!validation.allowed) {
            runCatching {
                Log.w(
                    "GrassBagBridgePlugin",
                    "Blocked unsafe URI in readPickedUri (scheme=${uri.scheme}, reason=${validation.reason})"
                )
            }
            return@runCatching mapOf(
                "name" to "附件",
                "mimeType" to "application/octet-stream",
                "error" to "已拦截不安全的文件来源（${validation.reason ?: "blocked_uri"}）"
            )
        }
        val cr = activity.contentResolver
        var displayName = "attachment"
        cr.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { c ->
            if (c.moveToFirst()) displayName = c.getString(0) ?: displayName
        }
        val mime = cr.getType(uri) ?: "application/octet-stream"
        val isImage = mime.startsWith("image/", ignoreCase = true) ||
            displayName.lowercase().let { n ->
                n.endsWith(".jpg") || n.endsWith(".jpeg") || n.endsWith(".png") ||
                    n.endsWith(".webp") || n.endsWith(".heic") || n.endsWith(".heif")
            }
        // Allow up to 24 MB raw input for gallery photos (compressed & EXIF-rotated to <= 2 MB JPEG).
        val maxReadBytes = if (isImage) 24 * 1024 * 1024 else 4 * 1024 * 1024
        val baos = ByteArrayOutputStream()
        var exceeded = false
        val ins = cr.openInputStream(uri)
        if (ins == null) {
            return@runCatching mapOf(
                "name" to displayName,
                "mimeType" to mime,
                "error" to "无法读取所选文件（可能是云端虚拟文件或权限已失效）"
            )
        }
        ins.use { stream ->
            val buf = ByteArray(16384)
            while (true) {
                val n = stream.read(buf)
                if (n <= 0) break
                if (baos.size() + n > maxReadBytes) {
                    exceeded = true
                    break
                }
                baos.write(buf, 0, n)
            }
        }
        if (exceeded) {
            return@runCatching mapOf(
                "name" to displayName,
                "mimeType" to mime,
                "error" to (if (isImage) "图片原始体积超过 24 MB 上限" else "文件超过 4 MB 大小上限")
            )
        }
        var bytes = baos.toByteArray()
        var finalMime = mime
        var finalName = displayName
        if (isImage && !mime.equals("image/gif", ignoreCase = true)) {
            val (compBytes, compMime) = compressAndRotateImageBytes(bytes, mime)
            bytes = compBytes
            finalMime = compMime
            if (finalMime == "image/jpeg" && displayName.matches(Regex(""".*\.(heic|heif|png|webp)$""", RegexOption.IGNORE_CASE))) {
                finalName = displayName.replace(Regex("""\.(heic|heif|png|webp)$""", RegexOption.IGNORE_CASE), ".jpg")
            } else if (finalMime == "image/webp" && displayName.matches(Regex(""".*\.(heic|heif|png)$""", RegexOption.IGNORE_CASE))) {
                finalName = displayName.replace(Regex("""\.(heic|heif|png)$""", RegexOption.IGNORE_CASE), ".webp")
            }
        }
        if (bytes.size > 4 * 1024 * 1024) {
            return@runCatching mapOf(
                "name" to finalName,
                "mimeType" to finalMime,
                "error" to "文件超过 4 MB 大小上限"
            )
        }
        mapOf(
            "name" to finalName,
            "mimeType" to finalMime,
            "size" to bytes.size,
            "bytes" to bytes
        )
    }.getOrElse { e ->
        mapOf(
            "name" to "附件",
            "mimeType" to "application/octet-stream",
            "error" to "读取文件失败：${e.message ?: e.javaClass.simpleName}"
        )
    }

    /**
     * Collect ALL local IP addresses across EVERY active network interface on this Android device
     * (Wi-Fi, dual-Wi-Fi, hotspot/ap0/swlan0, Ethernet, cellular, VPN, loopback) so LAN discovery
     * and remote host creation NEVER treat the phone itself as a remote host.
     */
    private fun collectAllLocalDeviceIps(): Set<String> {
        val ips = LinkedHashSet<String>()
        ips.add("127.0.0.1")
        ips.add("::1")
        ips.add("0.0.0.0")
        runCatching {
            val ifaces = NetworkInterface.getNetworkInterfaces()
            while (ifaces.hasMoreElements()) {
                val iface = ifaces.nextElement()
                val addrs = iface.inetAddresses
                while (addrs.hasMoreElements()) {
                    val raw = addrs.nextElement().hostAddress ?: continue
                    val clean = raw.substringBefore('%').lowercase()
                    if (clean.isNotEmpty()) ips.add(clean)
                }
            }
        }
        return ips
    }

    /**
     * Wi-Fi / Ethernet /24 parallel LAN probe skipping cellular (`rmnet*`), VPN (`tun*`), and ALL
     * local device IPs across every interface. Probes both standard `dsh web` (:3080) and
     * DSH Desktop LAN Bridge (:3081) simultaneously.
     */
    private fun scanLanHosts(port: Int): List<Map<String, Any>> {
        // Coalesce concurrent scans on the same port so rapid UI taps never stack 128+ scan threads.
        val existing: java.util.concurrent.CompletableFuture<List<Map<String, Any>>>?
        val mine: java.util.concurrent.CompletableFuture<List<Map<String, Any>>>
        synchronized(lanScanLock) {
            val cur = inFlightLanScan
            if (cur != null && !cur.isDone && inFlightLanScanPort == port) {
                existing = cur
                mine = cur
            } else {
                existing = null
                mine = java.util.concurrent.CompletableFuture()
                inFlightLanScan = mine
                inFlightLanScanPort = port
            }
        }
        if (existing != null) {
            return runCatching { existing.get(10, java.util.concurrent.TimeUnit.SECONDS) }.getOrDefault(emptyList())
        }
        return try {
            val res = runLanScanInternal(port)
            mine.complete(res)
            res
        } catch (t: Throwable) {
            mine.completeExceptionally(t)
            emptyList()
        } finally {
            synchronized(lanScanLock) {
                if (inFlightLanScan === mine) {
                    inFlightLanScan = null
                }
            }
        }
    }

    private fun registerNetworkChangeCallback() {
        runCatching {
            val cm = activity.applicationContext.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
                ?: return
            val registeredCb: ConnectivityManager.NetworkCallback
            synchronized(lifecycleLock) {
                if (detached) return
                wifiNetworkCallback?.let { old ->
                    wifiNetworkCallback = null
                    runCatching { cm.unregisterNetworkCallback(old) }
                }
                val initialHandle = cm.activeNetwork?.networkHandle
                lastObservedNetworkHandle = initialHandle
                val req = NetworkRequest.Builder()
                    .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
                    .addTransportType(NetworkCapabilities.TRANSPORT_ETHERNET)
                    .build()
                val cb = object : ConnectivityManager.NetworkCallback() {
                    override fun onAvailable(network: Network) {
                        if (detached) return
                        val h = network.networkHandle
                        val prev = lastObservedNetworkHandle
                        lastObservedNetworkHandle = h
                        if (prev != null && prev != h) {
                            sendEvent("network.changed", mapOf("reason" to "switched"))
                        }
                    }

                    override fun onLost(network: Network) {
                        if (detached) return
                        if (lastObservedNetworkHandle == network.networkHandle) {
                            lastObservedNetworkHandle = null
                        }
                        sendEvent("network.changed", mapOf("reason" to "lost"))
                    }
                }
                cm.registerNetworkCallback(req, cb)
                registeredCb = cb
                wifiNetworkCallback = cb
            }
            if (detached) {
                synchronized(lifecycleLock) {
                    if (wifiNetworkCallback === registeredCb) {
                        wifiNetworkCallback = null
                        runCatching { cm.unregisterNetworkCallback(registeredCb) }
                    }
                }
            }
        }
    }

    private fun unregisterNetworkChangeCallback() {
        val cb = synchronized(lifecycleLock) {
            val cur = wifiNetworkCallback
            wifiNetworkCallback = null
            cur
        } ?: return
        runCatching {
            val cm = activity.applicationContext.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
            cm?.unregisterNetworkCallback(cb)
        }
    }

    /**
     * Discovers GrassBag desktop/web bridges advertising `_grassbag._tcp.` over mDNS / DNS-SD,
     * finding their ACTUAL dynamically allocated port (even when :3081 was occupied and fell back
     * to :3082..:3099 or an ephemeral port).
     */
    private fun discoverMdnsHosts(selfIps: Set<String>): List<Map<String, Any>> {
        val out = java.util.Collections.synchronizedList(ArrayList<Map<String, Any>>())
        val nsd = activity.applicationContext.getSystemService(Context.NSD_SERVICE) as? NsdManager
            ?: return emptyList()
        val wifiMgr = activity.applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
        val multicastLock = runCatching {
            wifiMgr?.createMulticastLock("grassbag_mdns_scan")?.apply {
                setReferenceCounted(false)
                acquire()
            }
        }.getOrNull()

        val resolveQueue = java.util.concurrent.LinkedBlockingQueue<NsdServiceInfo>()
        val seenNames = java.util.Collections.synchronizedSet(HashSet<String>())
        val stopFlag = java.util.concurrent.atomic.AtomicBoolean(false)
        val startedLatch = CountDownLatch(1)

        val discoveryListener = object : NsdManager.DiscoveryListener {
            override fun onStartDiscoveryFailed(serviceType: String?, errorCode: Int) {
                startedLatch.countDown()
            }
            override fun onStopDiscoveryFailed(serviceType: String?, errorCode: Int) {}
            override fun onDiscoveryStarted(serviceType: String?) {
                startedLatch.countDown()
            }
            override fun onDiscoveryStopped(serviceType: String?) {}
            override fun onServiceFound(serviceInfo: NsdServiceInfo?) {
                if (serviceInfo == null || stopFlag.get()) return
                val svcType = serviceInfo.serviceType ?: ""
                if (!svcType.contains("_grassbag._tcp", ignoreCase = true)) return
                val key = serviceInfo.serviceName ?: return
                if (seenNames.add(key)) {
                    resolveQueue.offer(serviceInfo)
                }
            }
            override fun onServiceLost(serviceInfo: NsdServiceInfo?) {}
        }

        // Single-threaded serial resolver avoids Android NsdManager.FAILURE_ALREADY_ACTIVE on API < 34.
        val resolverThread = Thread({
            val deadline = System.currentTimeMillis() + 1850L
            while (!stopFlag.get() && System.currentTimeMillis() < deadline) {
                val remMs = (deadline - System.currentTimeMillis()).coerceAtLeast(1L)
                val next = runCatching {
                    resolveQueue.poll(minOf(remMs, 250L), java.util.concurrent.TimeUnit.MILLISECONDS)
                }.getOrNull() ?: continue
                val resolveLatch = CountDownLatch(1)
                var resolvedInfo: NsdServiceInfo? = null
                @Suppress("DEPRECATION")
                runCatching {
                    nsd.resolveService(next, object : NsdManager.ResolveListener {
                        override fun onResolveFailed(serviceInfo: NsdServiceInfo?, errorCode: Int) {
                            resolveLatch.countDown()
                        }
                        override fun onServiceResolved(serviceInfo: NsdServiceInfo?) {
                            resolvedInfo = serviceInfo
                            resolveLatch.countDown()
                        }
                    })
                }.onFailure { resolveLatch.countDown() }
                runCatching { resolveLatch.await(700L, java.util.concurrent.TimeUnit.MILLISECONDS) }
                val info = resolvedInfo ?: continue
                val port = info.port
                @Suppress("DEPRECATION")
                val hostAddr = info.host?.hostAddress?.substringBefore('%')?.trim() ?: ""
                if (port <= 0 || hostAddr.isEmpty() || hostAddr in selfIps ||
                    hostAddr.startsWith("127.") || hostAddr == "0.0.0.0" || hostAddr.contains(':')
                ) {
                    continue
                }
                val attrs = info.attributes
                fun attr(k: String): String? =
                    attrs?.get(k)?.let { String(it, Charsets.UTF_8).trim() }?.takeIf { it.isNotEmpty() }
                val baseUrl = "http://$hostAddr:$port"
                val t0 = System.currentTimeMillis()
                val meta = probeLanDshHost(baseUrl)
                val ms = (System.currentTimeMillis() - t0).coerceAtLeast(1L)
                val advertisedHost = attr("host") ?: info.serviceName?.replace(Regex("\\s*\\(\\d+\\)$"), "")?.trim()
                val surface = meta.surface ?: attr("surface") ?: "desktop"
                val dshVer = meta.dshVersion ?: attr("dsh")?.takeIf { it != "unknown" }
                val displayName = when {
                    !advertisedHost.isNullOrEmpty() -> advertisedHost
                    surface == "desktop" -> "DSH 桌面端 ($hostAddr)"
                    else -> "局域网主机 $hostAddr:$port"
                }
                val row = LinkedHashMap<String, Any>()
                row["name"] = displayName
                row["address"] = baseUrl
                row["latencyMs"] = ms
                row["isDsh"] = true
                row["hasGbridge"] = true
                row["requiresAuth"] = meta.requiresAuth || (attr("auth") != "0")
                row["surface"] = surface
                if (dshVer != null) row["dshVersion"] = dshVer
                out.add(row)
            }
        }, "grassbag-mdns-resolver").apply { isDaemon = true }

        try {
            nsd.discoverServices("_grassbag._tcp.", NsdManager.PROTOCOL_DNS_SD, discoveryListener)
            runCatching { startedLatch.await(500L, java.util.concurrent.TimeUnit.MILLISECONDS) }
            resolverThread.start()
            runCatching { Thread.sleep(1550L) }
        } catch (_: Throwable) {
        } finally {
            stopFlag.set(true)
            runCatching { nsd.stopServiceDiscovery(discoveryListener) }
            runCatching { resolverThread.join(450L) }
            runCatching { if (multicastLock?.isHeld == true) multicastLock.release() }
        }
        return synchronized(out) { ArrayList(out) }
    }

    private fun runLanScanInternal(port: Int): List<Map<String, Any>> {
        val selfIps = collectAllLocalDeviceIps()
        val mdnsFuture = java.util.concurrent.CompletableFuture.supplyAsync(
            { discoverMdnsHosts(selfIps) },
            bgPool
        )
        val portsToScan = if (port == 3080) listOf(3080, 3081) else listOf(port)
        val candidates = LinkedHashSet<String>()
        val isEmulator = Build.FINGERPRINT.contains("generic", true) ||
            Build.MODEL.contains("Emulator", true) ||
            Build.MODEL.contains("sdk_gphone", true) ||
            Build.HARDWARE.contains("ranchu", true) ||
            Build.HARDWARE.contains("goldfish", true)
        if (isEmulator) {
            candidates.add("10.0.2.2")
        }
        // 1) Prioritize active ARP neighbors first so Macs/PCs on high DHCP IPs (.200-.254) are found in <300ms!
        runCatching {
            val arpFile = File("/proc/net/arp")
            if (arpFile.isFile && arpFile.canRead()) {
                arpFile.readLines().drop(1).forEach { line ->
                    val cols = line.trim().split(Regex("\\s+"))
                    if (cols.size >= 4) {
                        val ip = cols[0]
                        val flags = cols[2]
                        if (flags != "0x0" &&
                            ip.matches(Regex("^\\d+\\.\\d+\\.\\d+\\.\\d+$")) &&
                            ip !in selfIps &&
                            !ip.startsWith("127.") &&
                            ip != "0.0.0.0"
                        ) {
                            candidates.add(ip)
                        }
                    }
                }
            }
        }
        // 2) Full LAN interface /24 subnet sweep (including wlan/wifi/eth/ap/swlan/softap/usb)
        runCatching {
            val ifaces = NetworkInterface.getNetworkInterfaces()
            while (ifaces.hasMoreElements()) {
                val iface = ifaces.nextElement()
                if (!iface.isUp || iface.isLoopback) continue
                val n = iface.name.lowercase()
                val isLanIface = n.startsWith("wlan") || n.startsWith("wifi") || n.startsWith("eth") ||
                    n.startsWith("ap") || n.startsWith("swlan") || n.startsWith("softap") ||
                    n.startsWith("rndis") || n.startsWith("usb") || n.startsWith("br")
                if (!isLanIface) continue
                val addrs = iface.inetAddresses
                while (addrs.hasMoreElements()) {
                    val addr = addrs.nextElement()
                    if (addr is Inet4Address && !addr.isLoopbackAddress) {
                        val ip = addr.hostAddress ?: continue
                        val prefix = ip.substringBeforeLast('.')
                        for (last in 1..254) {
                            val probe = "$prefix.$last"
                            if (probe !in selfIps && !probe.startsWith("127.") && probe != "0.0.0.0") {
                                candidates.add(probe)
                            }
                        }
                    }
                }
            }
        }

        val endpoints = ArrayList<Pair<String, Int>>(candidates.size * portsToScan.size)
        for (ip in candidates) {
            if (ip in selfIps || ip.startsWith("127.") || ip == "0.0.0.0") continue
            for (p in portsToScan) {
                endpoints.add(ip to p)
            }
        }

        val discovered = java.util.Collections.synchronizedList(ArrayList<Map<String, Any>>())
        val latches = java.util.concurrent.CountDownLatch(endpoints.size)
        // 64-thread sweep with 180ms connect timeout covers full /24 (including .200-.254) reliably.
        val scanPool = Executors.newFixedThreadPool(64)
        try {
            for ((ip, p) in endpoints) {
                scanPool.execute {
                    val t0 = System.currentTimeMillis()
                    runCatching {
                        Socket().use { s ->
                            s.connect(InetSocketAddress(ip, p), 180)
                            val ms = (System.currentTimeMillis() - t0).coerceAtLeast(1L)
                            val baseUrl = "http://$ip:$p"
                            val meta = probeLanDshHost(baseUrl)
                            // Skip non-DSH web servers / routers listening on :3080/:3081 unless emulator host alias.
                            if (!meta.isDsh && !meta.hasGbridge && ip != "10.0.2.2") {
                                return@use
                            }
                            val isDesktopSurface = meta.surface == "desktop" || (p == 3081 && meta.hasGbridge)
                            val displayName = when {
                                ip == "10.0.2.2" && isDesktopSurface -> "宿主机 DSH 桌面端"
                                ip == "10.0.2.2" && meta.dshVersion != null -> "宿主机 DSH ${meta.dshVersion}"
                                ip == "10.0.2.2" -> "宿主机 (LAN)"
                                isDesktopSurface -> "DSH 桌面端 ($ip)"
                                meta.dshVersion != null -> "DSH ${meta.dshVersion} ($ip)"
                                else -> "局域网主机 $ip:$p"
                            }
                            val row = LinkedHashMap<String, Any>()
                            row["name"] = displayName
                            row["address"] = baseUrl
                            row["latencyMs"] = ms
                            row["isDsh"] = meta.isDsh
                            row["hasGbridge"] = meta.hasGbridge
                            row["requiresAuth"] = meta.requiresAuth
                            if (meta.surface != null) row["surface"] = meta.surface
                            if (meta.dshVersion != null) row["dshVersion"] = meta.dshVersion
                            discovered.add(row)
                        }
                    }
                    latches.countDown()
                }
            }
            runCatching { latches.await(8500, java.util.concurrent.TimeUnit.MILLISECONDS) }
        } finally {
            runCatching { scanPool.shutdownNow() }
        }
        val mdnsHosts = runCatching {
            mdnsFuture.get(2400L, java.util.concurrent.TimeUnit.MILLISECONDS)
        }.getOrDefault(emptyList())
        val mergedByAddr = LinkedHashMap<String, Map<String, Any>>()
        // Prefer mDNS records first because they carry the true advertised hostname and dynamic port.
        for (row in mdnsHosts) {
            val addr = row["address"]?.toString()?.trim()?.lowercase() ?: continue
            if (addr.isNotEmpty()) mergedByAddr[addr] = row
        }
        synchronized(discovered) {
            for (row in discovered) {
                val addr = row["address"]?.toString()?.trim()?.lowercase() ?: continue
                if (addr.isNotEmpty() && !mergedByAddr.containsKey(addr)) {
                    mergedByAddr[addr] = row
                }
            }
        }
        val snapshot = mergedByAddr.values.filter { row ->
            val addr = row["address"]?.toString() ?: ""
            val host = runCatching { addr.toUri().host?.lowercase() }.getOrNull() ?: ""
            host.isNotEmpty() && host !in selfIps && !host.startsWith("127.") && host != "0.0.0.0"
        }
        return snapshot.sortedWith(
            compareByDescending<Map<String, Any>> { it["isDsh"] == true }
                .thenByDescending { it["hasGbridge"] == true }
                .thenBy { (it["latencyMs"] as? Long) ?: 999L }
        )
    }

    private fun probeLanDshHost(baseUrl: String): LanDshProbeMeta =
        Companion.probeLanDshHost(baseUrl)

    fun notifyMemoryPressure(level: Int, severe: Boolean) {
        if (detached || eventSink == null) return
        sendEvent(
            "device.memory_pressure",
            mapOf(
                "level" to level,
                "severe" to severe
            )
        )
    }

    private fun readPowerThermalSnapshot(): Map<String, Any> {
        val pm = activity.applicationContext.getSystemService(Context.POWER_SERVICE) as? PowerManager
        val powerSave = runCatching { pm?.isPowerSaveMode == true }.getOrDefault(false)
        val thermal = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            runCatching { pm?.currentThermalStatus ?: PowerManager.THERMAL_STATUS_NONE }
                .getOrDefault(PowerManager.THERMAL_STATUS_NONE)
        } else {
            0
        }
        // Four-tier adaptive thermal relief calibrated for Android running local Ubuntu/DSH:
        // Level 0 (NONE / LIGHT): full Kyant0 single-pass Liquid Glass + full display refresh rate.
        // Level 1 (MODERATE or Power Save): KEEP Liquid Glass optics intact (single-pass Kyant0
        //         shader stays cool!), step display to 60Hz, fast 3-channel prism, 32ms stream pacing.
        // Level 2 (SEVERE): step liquid -> frosted, pause decorative idle pulse tickers, 48ms pacing.
        // Level 3 (CRITICAL+): emergency solid survival mode (0 GPU blur).
        val reliefLevel = when {
            thermal >= PowerManager.THERMAL_STATUS_CRITICAL -> 3
            thermal >= PowerManager.THERMAL_STATUS_SEVERE -> 2
            powerSave || thermal >= PowerManager.THERMAL_STATUS_MODERATE -> 1
            else -> 0
        }
        return mapOf(
            "powerSaveMode" to powerSave,
            "thermalStatus" to thermal,
            "thermalReliefLevel" to reliefLevel,
            "shouldThrottleGlass" to (reliefLevel >= 2),
            "severeThermalRelief" to (reliefLevel >= 2)
        )
    }

    private fun emitPowerThermalState() {
        if (detached || eventSink == null) return
        sendEvent("device.power_thermal", readPowerThermalSnapshot())
    }

    private fun registerPowerThermalMonitors() {
        unregisterPowerThermalMonitors()
        val ctx = activity.applicationContext
        runCatching {
            val receiver = object : BroadcastReceiver() {
                override fun onReceive(context: Context?, intent: Intent?) {
                    if (detached) return
                    mainHandler.post {
                        if (!detached) {
                            (activity as? MainActivity)?.refreshDisplayRefreshRateForThermal()
                        }
                    }
                    emitPowerThermalState()
                }
            }
            ContextCompat.registerReceiver(
                ctx,
                receiver,
                IntentFilter(PowerManager.ACTION_POWER_SAVE_MODE_CHANGED),
                ContextCompat.RECEIVER_NOT_EXPORTED
            )
            powerSaveReceiver = receiver
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            runCatching {
                val pm = ctx.getSystemService(Context.POWER_SERVICE) as? PowerManager ?: return@runCatching
                val listener = PowerManager.OnThermalStatusChangedListener { _ ->
                    if (detached) return@OnThermalStatusChangedListener
                    mainHandler.post {
                        if (!detached) {
                            (activity as? MainActivity)?.refreshDisplayRefreshRateForThermal()
                        }
                    }
                    emitPowerThermalState()
                }
                pm.addThermalStatusListener(listener)
                thermalListenerObj = listener
            }
        }
    }

    private fun unregisterPowerThermalMonitors() {
        val ctx = activity.applicationContext
        powerSaveReceiver?.let { r ->
            powerSaveReceiver = null
            runCatching { ctx.unregisterReceiver(r) }
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val listener = thermalListenerObj as? PowerManager.OnThermalStatusChangedListener
            thermalListenerObj = null
            if (listener != null) {
                val pm = ctx.getSystemService(Context.POWER_SERVICE) as? PowerManager
                runCatching { pm?.removeThermalStatusListener(listener) }
            }
        }
    }

    private fun flushPendingNotificationActions() {
        if (detached || eventSink == null) return
        val actions = drainQueuedNotificationActions(activity.applicationContext)
        for (item in actions) {
            sendEvent("notification.action", item)
        }
    }

    private fun flushPendingSharedPayloads() {
        if (detached || eventSink == null) return
        val items = synchronized(lifecycleLock) {
            if (pendingSharedPayloads.isEmpty()) return
            val copy = ArrayList(pendingSharedPayloads)
            pendingSharedPayloads.clear()
            copy
        }
        for (item in items) {
            sendEvent("share.incoming", item)
        }
    }

    private fun flushPendingMiniAppHomeWake() {
        if (detached || eventSink == null) return
        val shouldWake = synchronized(lifecycleLock) {
            val cur = pendingMiniAppHomeWake
            pendingMiniAppHomeWake = false
            cur
        }
        if (shouldWake) {
            sendEvent("miniapp.home", emptyMap())
        }
    }

    private fun enqueueScriptingImport(payload: Map<String, Any?>) {
        if (eventSink != null && !detached) {
            sendEvent("scripting.incoming", payload)
        } else {
            synchronized(lifecycleLock) {
                while (pendingScriptingImports.size >= 8) {
                    pendingScriptingImports.removeAt(0)
                }
                pendingScriptingImports.add(payload)
            }
        }
    }

    private fun releaseMediaPlayerQuietly(mp: MediaPlayer?) {
        if (mp == null) return
        runCatching { if (mp.isPlaying) mp.stop() }
        runCatching { mp.reset() }
        runCatching { mp.release() }
    }

    private fun disconnectAudioConnQuietly(conn: HttpURLConnection?) {
        if (conn == null) return
        val action = Runnable { runCatching { conn.disconnect() } }
        if (Looper.myLooper() == Looper.getMainLooper()) {
            val submitted = !bgPool.isShutdown && runCatching {
                bgPool.execute(action)
                true
            }.getOrDefault(false)
            if (!submitted) {
                runCatching {
                    Thread(action, "grassbag-audio-disconnect").apply { isDaemon = true }.start()
                }
            }
        } else {
            action.run()
        }
    }

    private fun deleteAudioTempFileQuietly(file: File?) {
        if (file == null) return
        runCatching { Files.deleteIfExists(file.toPath()) }
    }

    private fun stopAudioPlayer(expected: MediaPlayer? = null): Boolean {
        var toRelease: MediaPlayer? = null
        var toDisconnect: HttpURLConnection? = null
        var toDeleteFile: File? = null
        var hadActive = false
        synchronized(audioLock) {
            val cur = mediaPlayer
            if (expected != null && cur !== expected) return false
            if (expected == null) {
                audioPlayerGen++
                toDisconnect = activeAudioDownloadConn
                activeAudioDownloadConn = null
            }
            toRelease = cur
            mediaPlayer = null
            toDeleteFile = activeAudioTempFile
            activeAudioTempFile = null
            hadActive = toRelease != null || toDisconnect != null || toDeleteFile != null
        }
        disconnectAudioConnQuietly(toDisconnect)
        releaseMediaPlayerQuietly(toRelease)
        deleteAudioTempFileQuietly(toDeleteFile)
        return hadActive
    }

    private fun allowedAudioLocalRoots(): List<File> = buildList {
        add(activity.cacheDir)
        activity.externalCacheDir?.let { add(it) }
        add(File(activity.filesDir, "audio"))
        activity.getExternalFilesDir(Environment.DIRECTORY_MUSIC)?.let { add(it) }
    }

    private fun playAudioAndroid(source: String, volume: Float, result: MethodChannel.Result) {
        if (source.isBlank()) {
            replySafe(result) { it.success(mapOf("ok" to false, "error" to "音频路径或 URL 为空")) }
            return
        }
        runBg {
            var localMp: MediaPlayer? = null
            var prefetchedFile: File? = null
            try {
                if (detached) {
                    replySafe(result) { it.success(mapOf("ok" to false, "error" to "detached")) }
                    return@runBg
                }
                val validated = validateAndroidAudioSource(source, allowedAudioLocalRoots())
                if (validated == null) {
                    replySafe(result) { it.success(mapOf("ok" to false, "error" to "不允许的音频源")) }
                    return@runBg
                }
                var myGen = -1L
                var prevPlayer: MediaPlayer? = null
                var prevConn: HttpURLConnection? = null
                var prevTempFile: File? = null
                synchronized(audioLock) {
                    if (!detached) {
                        myGen = ++audioPlayerGen
                        prevPlayer = mediaPlayer
                        mediaPlayer = null
                        prevConn = activeAudioDownloadConn
                        activeAudioDownloadConn = null
                        prevTempFile = activeAudioTempFile
                        activeAudioTempFile = null
                    }
                }
                disconnectAudioConnQuietly(prevConn)
                releaseMediaPlayerQuietly(prevPlayer)
                deleteAudioTempFileQuietly(prevTempFile)
                if (myGen < 0L) {
                    replySafe(result) { it.success(mapOf("ok" to false, "error" to "detached")) }
                    return@runBg
                }

                if (validated.isRemote) {
                    val prefetched = downloadSafeRemoteAndroidAudio(
                        rawUrl = validated.dataSource,
                        cacheDir = activity.cacheDir,
                        isCancelled = {
                            synchronized(audioLock) { detached || audioPlayerGen != myGen }
                        },
                        onConnectionChanged = { conn ->
                            var staleConn: HttpURLConnection? = null
                            synchronized(audioLock) {
                                if (detached || audioPlayerGen != myGen) {
                                    staleConn = conn
                                } else {
                                    activeAudioDownloadConn = conn
                                }
                            }
                            disconnectAudioConnQuietly(staleConn)
                        },
                    )
                    if (prefetched.file == null) {
                        val reason = if (prefetched.cancelled) {
                            synchronized(audioLock) { if (detached) "detached" else "superseded" }
                        } else {
                            prefetched.error ?: "不允许的音频源"
                        }
                        replySafe(result) { it.success(mapOf("ok" to false, "error" to reason)) }
                        return@runBg
                    }
                    prefetchedFile = prefetched.file
                    val stillCurrent = synchronized(audioLock) { !detached && audioPlayerGen == myGen }
                    if (!stillCurrent) {
                        deleteAudioTempFileQuietly(prefetchedFile)
                        prefetchedFile = null
                        val reason = if (detached) "detached" else "superseded"
                        replySafe(result) { it.success(mapOf("ok" to false, "error" to reason)) }
                        return@runBg
                    }
                }

                val mp = MediaPlayer()
                localMp = mp
                mp.setAudioAttributes(
                    AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_MEDIA)
                        .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
                        .build()
                )
                if (validated.isRemote) {
                    val file = prefetchedFile ?: throw IllegalStateException("音频预拉取文件不可用")
                    FileInputStream(file).use { fis ->
                        mp.setDataSource(fis.fd)
                    }
                } else {
                    mp.setDataSource(validated.dataSource)
                }
                mp.setVolume(volume, volume)
                mp.setOnPreparedListener { player ->
                    val shouldStart = synchronized(audioLock) {
                        !detached && audioPlayerGen == myGen && mediaPlayer === player
                    }
                    if (shouldStart) {
                        runCatching { player.start() }.onFailure { stopAudioPlayer(player) }
                    } else {
                        releaseMediaPlayerQuietly(player)
                    }
                }
                mp.setOnCompletionListener { player ->
                    stopAudioPlayer(player)
                }
                mp.setOnErrorListener { player, _, _ ->
                    stopAudioPlayer(player)
                    true
                }
                val accepted = synchronized(audioLock) {
                    if (detached || audioPlayerGen != myGen) {
                        false
                    } else {
                        mediaPlayer = mp
                        activeAudioTempFile = prefetchedFile
                        mp.prepareAsync()
                        true
                    }
                }
                if (!accepted) {
                    releaseMediaPlayerQuietly(mp)
                    deleteAudioTempFileQuietly(prefetchedFile)
                    localMp = null
                    prefetchedFile = null
                    val reason = if (detached) "detached" else "superseded"
                    replySafe(result) { it.success(mapOf("ok" to false, "error" to reason)) }
                    return@runBg
                }
                localMp = null
                prefetchedFile = null
                replySafe(result) { it.success(mapOf("ok" to true, "source" to validated.dataSource)) }
            } catch (e: Throwable) {
                val failed = localMp
                if (failed != null && !stopAudioPlayer(failed)) {
                    releaseMediaPlayerQuietly(failed)
                }
                deleteAudioTempFileQuietly(prefetchedFile)
                replySafe(result) {
                    it.success(mapOf("ok" to false, "error" to (e.message ?: "音频播放失败")))
                }
            }
        }
    }

    @SuppressLint("MissingPermission")
    private fun getCurrentLocationAndroid(result: MethodChannel.Result) {
        val ctx = activity.applicationContext
        val hasFine = ContextCompat.checkSelfPermission(ctx, Manifest.permission.ACCESS_FINE_LOCATION) ==
            PackageManager.PERMISSION_GRANTED
        val hasCoarse = ContextCompat.checkSelfPermission(ctx, Manifest.permission.ACCESS_COARSE_LOCATION) ==
            PackageManager.PERMISSION_GRANTED
        if (!hasFine && !hasCoarse) {
            replySafe(result) {
                it.success(
                    mapOf(
                        "available" to false,
                        "permissionDenied" to true,
                        "latitude" to 0.0,
                        "longitude" to 0.0,
                        "accuracy" to 0.0,
                        "message" to "Android 定位权限未授予，请先授权位置信息权限",
                    )
                )
            }
            return
        }
        val lm = ctx.getSystemService(Context.LOCATION_SERVICE) as? LocationManager
        if (lm == null) {
            replySafe(result) {
                it.success(
                    mapOf(
                        "available" to false,
                        "latitude" to 0.0,
                        "longitude" to 0.0,
                        "accuracy" to 0.0,
                        "message" to "系统定位服务不可用",
                    )
                )
            }
            return
        }

        fun formatLoc(loc: Location): Map<String, Any> = mapOf(
            "available" to true,
            "latitude" to loc.latitude,
            "longitude" to loc.longitude,
            "altitude" to loc.altitude,
            "accuracy" to loc.accuracy.toDouble(),
            "speed" to loc.speed.toDouble(),
            "timestamp" to loc.time,
        )

        val providers = listOfNotNull(
            if (hasFine && runCatching { lm.isProviderEnabled(LocationManager.GPS_PROVIDER) }.getOrDefault(false))
                LocationManager.GPS_PROVIDER else null,
            if (runCatching { lm.isProviderEnabled(LocationManager.NETWORK_PROVIDER) }.getOrDefault(false))
                LocationManager.NETWORK_PROVIDER else null,
            LocationManager.PASSIVE_PROVIDER,
        )

        var bestLast: Location? = null
        for (p in providers) {
            val cand = runCatching { lm.getLastKnownLocation(p) }.getOrNull() ?: continue
            if (bestLast == null || cand.time > bestLast.time) {
                bestLast = cand
            }
        }
        if (bestLast != null && (System.currentTimeMillis() - bestLast.time) < 120_000L) {
            replySafe(result) { it.success(formatLoc(bestLast)) }
            return
        }

        val activeProvider = providers.firstOrNull { it != LocationManager.PASSIVE_PROVIDER }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R && activeProvider != null) {
            val guarded = wrapOnce(result)
            val fallbackLoc = bestLast
            val cancelSignal = CancellationSignal()
            activeLocationCancelSignal?.let { runCatching { it.cancel() } }
            activeLocationCancelSignal = cancelSignal
            val timeoutRunnable = Runnable {
                runCatching { cancelSignal.cancel() }
                if (activeLocationCancelSignal === cancelSignal) {
                    activeLocationCancelSignal = null
                }
                replySafe(guarded) {
                    if (fallbackLoc != null) {
                        it.success(formatLoc(fallbackLoc))
                    } else {
                        it.success(
                            mapOf(
                                "available" to false,
                                "latitude" to 0.0,
                                "longitude" to 0.0,
                                "accuracy" to 0.0,
                                "message" to "定位请求超时，请检查 GPS 或网络定位是否开启",
                            )
                        )
                    }
                }
            }
            mainHandler.postDelayed(timeoutRunnable, 6000L)
            runCatching {
                lm.getCurrentLocation(activeProvider, cancelSignal, activity.mainExecutor) { loc ->
                    mainHandler.removeCallbacks(timeoutRunnable)
                    if (activeLocationCancelSignal === cancelSignal) {
                        activeLocationCancelSignal = null
                    }
                    replySafe(guarded) {
                        if (loc != null) {
                            it.success(formatLoc(loc))
                        } else if (fallbackLoc != null) {
                            it.success(formatLoc(fallbackLoc))
                        } else {
                            it.success(
                                mapOf(
                                    "available" to false,
                                    "latitude" to 0.0,
                                    "longitude" to 0.0,
                                    "accuracy" to 0.0,
                                    "message" to "未能获取当前定位",
                                )
                            )
                        }
                    }
                }
            }.onFailure { err ->
                mainHandler.removeCallbacks(timeoutRunnable)
                runCatching { cancelSignal.cancel() }
                if (activeLocationCancelSignal === cancelSignal) {
                    activeLocationCancelSignal = null
                }
                replySafe(guarded) {
                    if (fallbackLoc != null) {
                        it.success(formatLoc(fallbackLoc))
                    } else {
                        it.success(
                            mapOf(
                                "available" to false,
                                "latitude" to 0.0,
                                "longitude" to 0.0,
                                "accuracy" to 0.0,
                                "message" to (err.message ?: "获取定位失败"),
                            )
                        )
                    }
                }
            }
            return
        }

        if (bestLast != null) {
            replySafe(result) { it.success(formatLoc(bestLast)) }
        } else {
            replySafe(result) {
                it.success(
                    mapOf(
                        "available" to false,
                        "latitude" to 0.0,
                        "longitude" to 0.0,
                        "accuracy" to 0.0,
                        "message" to "暂无可用定位，请开启系统定位服务后重试",
                    )
                )
            }
        }
    }

    private fun handleIncomingShareOrProcessText(intent: Intent, action: String) {
        val textParts = ArrayList<String>()
        if (action == Intent.ACTION_PROCESS_TEXT) {
            val sel = intent.getCharSequenceExtra(Intent.EXTRA_PROCESS_TEXT)?.toString()?.trim().orEmpty()
            if (sel.isNotEmpty()) textParts.add(sel)
        } else {
            val subject = intent.getStringExtra(Intent.EXTRA_SUBJECT)?.trim().orEmpty()
            val body = intent.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString()?.trim().orEmpty()
            if (subject.isNotEmpty() && !body.contains(subject)) textParts.add(subject)
            if (body.isNotEmpty()) textParts.add(body)
        }

        val uris = LinkedHashSet<Uri>()
        if (action == Intent.ACTION_SEND) {
            val single = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
            } else {
                @Suppress("DEPRECATION")
                intent.getParcelableExtra(Intent.EXTRA_STREAM)
            }
            if (single != null) uris.add(single)
        } else if (action == Intent.ACTION_SEND_MULTIPLE) {
            val multi = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java)
            } else {
                @Suppress("DEPRECATION")
                intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM)
            }
            multi?.forEach { if (it != null) uris.add(it) }
        }
        val clip = intent.clipData
        if (clip != null && uris.isEmpty() && action != Intent.ACTION_PROCESS_TEXT) {
            for (i in 0 until minOf(clip.itemCount, 8)) {
                clip.getItemAt(i)?.uri?.let { uris.add(it) }
            }
        }

        // Scrub the consumed share intent so configuration changes or resume never replay it.
        intent.action = Intent.ACTION_MAIN
        intent.removeExtra(Intent.EXTRA_TEXT)
        intent.removeExtra(Intent.EXTRA_SUBJECT)
        intent.removeExtra(Intent.EXTRA_STREAM)
        intent.removeExtra(Intent.EXTRA_PROCESS_TEXT)
        intent.clipData = null

        val joinedText = textParts.joinToString("\n").trim()
        if (joinedText.isEmpty() && uris.isEmpty()) return

        runBg {
            val files = ArrayList<Map<String, Any?>>()
            var rejectedCount = 0
            for (uri in uris.take(8)) {
                val validation = validateUriForRead(uri, allowOwnDocumentsProvider = false)
                if (!validation.allowed) {
                    runCatching {
                        Log.w(
                            "GrassBagBridgePlugin",
                            "Blocked untrusted share URI (scheme=${uri.scheme}, reason=${validation.reason})"
                        )
                    }
                    rejectedCount++
                    continue
                }
                val picked = runCatching {
                    readPickedUri(uri, allowOwnDocumentsProvider = false)
                }.getOrNull()
                if (picked != null && picked["error"] == null) {
                    files.add(picked)
                } else {
                    rejectedCount++
                }
            }
            if (rejectedCount > 0) {
                mainHandler.post {
                    runCatching {
                        android.widget.Toast.makeText(
                            activity.applicationContext,
                            "有 $rejectedCount 个分享文件超出体积上限或无法读取，已跳过",
                            android.widget.Toast.LENGTH_SHORT
                        ).show()
                    }
                }
            }
            if (joinedText.isEmpty() && files.isEmpty()) return@runBg
            if (joinedText.isEmpty() && files.size == 1) {
                val onlyName = files[0]["name"]?.toString()?.lowercase(Locale.ROOT) ?: ""
                if (onlyName.endsWith(".scripting")) {
                    enqueueScriptingImport(
                        mapOf(
                            "kind" to "file",
                            "name" to files[0]["name"],
                            "bytes" to files[0]["bytes"],
                        )
                    )
                    return@runBg
                }
            }
            val payload = mapOf<String, Any?>(
                "kind" to if (action == Intent.ACTION_PROCESS_TEXT) "process_text" else "share",
                "text" to joinedText,
                "files" to files
            )
            if (eventSink != null && !detached) {
                sendEvent("share.incoming", payload)
            } else {
                synchronized(lifecycleLock) {
                    while (pendingSharedPayloads.size >= 8) {
                        pendingSharedPayloads.removeAt(0)
                    }
                    pendingSharedPayloads.add(payload)
                }
            }
        }
    }

    private fun registerWindowDragAndDropListener() {
        mainHandler.post {
            if (detached || windowDragListenerAttached) return@post
            val decor = activity.window?.decorView ?: return@post
            windowDragListenerAttached = true
            decor.setOnDragListener { _, event ->
                if (detached || event == null) return@setOnDragListener false
                when (event.action) {
                    DragEvent.ACTION_DRAG_STARTED -> {
                        val desc = event.clipDescription
                        val accepts = desc != null && desc.mimeTypeCount > 0
                        if (accepts) {
                            sendEvent("drag.state", mapOf("active" to true))
                        }
                        accepts
                    }
                    DragEvent.ACTION_DRAG_ENTERED -> {
                        sendEvent("drag.state", mapOf("active" to true))
                        true
                    }
                    DragEvent.ACTION_DRAG_LOCATION -> true
                    DragEvent.ACTION_DRAG_EXITED -> {
                        sendEvent("drag.state", mapOf("active" to false))
                        true
                    }
                    DragEvent.ACTION_DRAG_ENDED -> {
                        sendEvent("drag.state", mapOf("active" to false))
                        true
                    }
                    DragEvent.ACTION_DROP -> {
                        sendEvent("drag.state", mapOf("active" to false))
                        val clip = event.clipData ?: return@setOnDragListener false
                        val perm = runCatching { activity.requestDragAndDropPermissions(event) }.getOrNull()
                        val uris = LinkedHashSet<Uri>()
                        val texts = ArrayList<String>()
                        for (i in 0 until minOf(clip.itemCount, 8)) {
                            val item = clip.getItemAt(i) ?: continue
                            val u = item.uri
                            if (u != null) {
                                uris.add(u)
                            } else {
                                val txt = item.text?.toString()?.trim().orEmpty()
                                if (txt.isNotEmpty()) texts.add(txt)
                            }
                        }
                        if (uris.isEmpty() && texts.isEmpty()) {
                            runCatching { perm?.release() }
                            return@setOnDragListener false
                        }
                        val joinedText = texts.joinToString("\n").trim()
                        runBg {
                            try {
                                val files = ArrayList<Map<String, Any?>>()
                                for (uri in uris.take(8)) {
                                    val validation = validateUriForRead(uri, allowOwnDocumentsProvider = false)
                                    if (!validation.allowed) {
                                        runCatching {
                                            Log.w(
                                                "GrassBagBridgePlugin",
                                                "Blocked untrusted drop URI (scheme=${uri.scheme}, reason=${validation.reason})"
                                            )
                                        }
                                        continue
                                    }
                                    val picked = runCatching {
                                        readPickedUri(uri, allowOwnDocumentsProvider = false)
                                    }.getOrNull()
                                    if (picked != null && picked["error"] == null) {
                                        files.add(picked)
                                    }
                                }
                                if (joinedText.isEmpty() && files.isEmpty()) return@runBg
                                val payload = mapOf<String, Any?>(
                                    "kind" to "drop",
                                    "text" to joinedText,
                                    "files" to files
                                )
                                if (eventSink != null && !detached) {
                                    sendEvent("share.incoming", payload)
                                } else {
                                    synchronized(lifecycleLock) {
                                        while (pendingSharedPayloads.size >= 8) {
                                            pendingSharedPayloads.removeAt(0)
                                        }
                                        pendingSharedPayloads.add(payload)
                                    }
                                }
                            } finally {
                                runCatching { perm?.release() }
                            }
                        }
                        true
                    }
                    else -> false
                }
            }
        }
    }

    private fun unregisterWindowDragAndDropListener() {
        windowDragListenerAttached = false
        runOnMainNowOrPost {
            activity.window?.decorView?.setOnDragListener(null)
        }
    }

    private fun readClipboardBinaryItem(result: MethodChannel.Result) {
        mainHandler.post {
            if (detached) {
                replySafe(result) { it.success(null) }
                return@post
            }
            val cm = activity.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
            val clip = runCatching { cm?.primaryClip }.getOrNull()
            if (clip == null || clip.itemCount <= 0) {
                replySafe(result) { it.success(null) }
                return@post
            }
            var targetUri: Uri? = null
            for (i in 0 until clip.itemCount) {
                val u = clip.getItemAt(i)?.uri ?: continue
                val validation = validateUriForRead(u, allowOwnDocumentsProvider = false)
                if (!validation.allowed) {
                    runCatching {
                        Log.w(
                            "GrassBagBridgePlugin",
                            "Blocked untrusted clipboard URI (scheme=${u.scheme}, reason=${validation.reason})"
                        )
                    }
                    continue
                }
                val mime = runCatching { activity.contentResolver.getType(u) }.getOrNull()?.lowercase().orEmpty()
                if (mime.isEmpty() || !mime.startsWith("text/plain")) {
                    targetUri = u
                    break
                }
            }
            if (targetUri == null) {
                replySafe(result) { it.success(null) }
                return@post
            }
            val uriToRead = targetUri
            runBg(result) {
                val picked = runCatching {
                    readPickedUri(uriToRead, allowOwnDocumentsProvider = false)
                }.getOrNull()
                if (picked != null && picked["error"] == null && picked["bytes"] != null) {
                    replySafe(result) { it.success(picked) }
                } else {
                    replySafe(result) { it.success(null) }
                }
            }
        }
    }

    private fun startNativeSpeechRecognition(localeTag: String, result: MethodChannel.Result) {
        if (ContextCompat.checkSelfPermission(activity, Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            replySafe(result) {
                it.success(mapOf("ok" to false, "error" to "permission_denied"))
            }
            return
        }
        mainHandler.post {
            if (detached) {
                replySafe(result) { it.success(mapOf("ok" to false, "error" to "detached")) }
                return@post
            }
            val ok = runCatching {
                if (!SpeechRecognizer.isRecognitionAvailable(activity.applicationContext)) {
                    replySafe(result) { it.success(mapOf("ok" to false, "error" to "unavailable")) }
                    return@post
                }
                runCatching { speechRecognizer?.destroy() }
                val recognizer = SpeechRecognizer.createSpeechRecognizer(activity.applicationContext)
                speechRecognizer = recognizer
                recognizer.setRecognitionListener(object : RecognitionListener {
                    override fun onReadyForSpeech(params: Bundle?) {
                        sendEvent("speech.state", mapOf("state" to "listening"))
                    }
                    override fun onBeginningOfSpeech() {
                        sendEvent("speech.state", mapOf("state" to "speaking"))
                    }
                    override fun onRmsChanged(rmsdB: Float) {
                        val v = rmsdB.toDouble()
                        sendEvent("speech.rms", mapOf("rms" to v, "rmsDb" to v))
                    }
                    override fun onBufferReceived(buffer: ByteArray?) {}
                    override fun onEndOfSpeech() {
                        sendEvent("speech.state", mapOf("state" to "processing"))
                    }
                    override fun onError(error: Int) {
                        val msg = when (error) {
                            SpeechRecognizer.ERROR_NO_MATCH -> "未识别到清晰语音"
                            SpeechRecognizer.ERROR_SPEECH_TIMEOUT -> "未检测到说话声音"
                            SpeechRecognizer.ERROR_AUDIO -> "麦克风采集异常"
                            SpeechRecognizer.ERROR_NETWORK, SpeechRecognizer.ERROR_NETWORK_TIMEOUT -> "语音识别网络超时"
                            SpeechRecognizer.ERROR_INSUFFICIENT_PERMISSIONS -> "缺少麦克风权限"
                            SpeechRecognizer.ERROR_RECOGNIZER_BUSY -> "语音识别服务正忙"
                            else -> "语音识别已结束 ($error)"
                        }
                        sendEvent("speech.error", mapOf("code" to error, "message" to msg))
                    }
                    override fun onResults(results: Bundle?) {
                        val list = results?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)
                        val text = list?.firstOrNull()?.trim().orEmpty()
                        sendEvent("speech.final", mapOf("text" to text))
                    }
                    override fun onPartialResults(partialResults: Bundle?) {
                        val list = partialResults?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)
                        val text = list?.firstOrNull()?.trim().orEmpty()
                        if (text.isNotEmpty()) {
                            sendEvent("speech.partial", mapOf("text" to text))
                        }
                    }
                    override fun onEvent(eventType: Int, params: Bundle?) {}
                })
                val recIntent = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
                    putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
                    putExtra(RecognizerIntent.EXTRA_PARTIAL_RESULTS, true)
                    putExtra(RecognizerIntent.EXTRA_MAX_RESULTS, 3)
                    val lang = if (localeTag.isEmpty() || localeTag.equals("auto", ignoreCase = true)) {
                        Locale.getDefault().toLanguageTag()
                    } else {
                        localeTag
                    }
                    putExtra(RecognizerIntent.EXTRA_LANGUAGE, lang)
                }
                recognizer.startListening(recIntent)
                true
            }.getOrDefault(false)
            replySafe(result) {
                it.success(mapOf("ok" to ok, if (!ok) "error" to "start_failed" else "started" to true))
            }
        }
    }

    @SuppressLint("MissingPermission")
    private fun startNativeWavRecording(result: MethodChannel.Result) {
        if (ContextCompat.checkSelfPermission(activity, Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            replySafe(result) { it.success(mapOf("ok" to false, "error" to "permission_denied")) }
            return
        }
        val myGen = synchronized(wavRecordLock) {
            if (activeWavRecording) {
                replySafe(result) { it.success(mapOf("ok" to true, "alreadyRecording" to true)) }
                return
            }
            wavRequestedActive = true
            ++wavSessionGen
        }
        runBg(result) {
            synchronized(wavRecordLock) {
                if (!wavRequestedActive || wavSessionGen != myGen || detached) {
                    replySafe(result) { it.success(mapOf("ok" to false, "cancelled" to true)) }
                    return@runBg
                }
                if (activeWavRecording) {
                    replySafe(result) { it.success(mapOf("ok" to true, "alreadyRecording" to true)) }
                    return@runBg
                }
                wavRecordThread?.let { prev ->
                    runCatching { prev.join(1000L) }
                    wavRecordThread = null
                }
                val sampleRate = 16000
                val minBuf = AudioRecord.getMinBufferSize(
                    sampleRate,
                    AudioFormat.CHANNEL_IN_MONO,
                    AudioFormat.ENCODING_PCM_16BIT
                )
                if (minBuf <= 0) {
                    wavRequestedActive = false
                    replySafe(result) { it.success(mapOf("ok" to false, "error" to "audio_init_failed")) }
                    return@runBg
                }
                val recorder = runCatching {
                    AudioRecord(
                        MediaRecorder.AudioSource.VOICE_RECOGNITION,
                        sampleRate,
                        AudioFormat.CHANNEL_IN_MONO,
                        AudioFormat.ENCODING_PCM_16BIT,
                        maxOf(minBuf * 2, 8192)
                    )
                }.getOrNull()
                if (recorder == null || recorder.state != AudioRecord.STATE_INITIALIZED) {
                    wavRequestedActive = false
                    runCatching { recorder?.release() }
                    replySafe(result) { it.success(mapOf("ok" to false, "error" to "recorder_uninitialized")) }
                    return@runBg
                }
                if (!wavRequestedActive || wavSessionGen != myGen || detached) {
                    runCatching { recorder.release() }
                    replySafe(result) { it.success(mapOf("ok" to false, "cancelled" to true)) }
                    return@runBg
                }
                val pcmOut = ByteArrayOutputStream(sampleRate * 2 * 15)
                wavBufferStream = pcmOut
                activeWavRecording = true
                val worker = Thread({
                    val buf = ByteArray(2048)
                    var lastRmsEmit = 0L
                    try {
                        recorder.startRecording()
                        sendEvent("speech.state", mapOf("state" to "listening"))
                        // Cap single recording at 90s (~2.8 MB PCM) to bound memory safely.
                        val maxBytes = sampleRate * 2 * 90
                        while (activeWavRecording && !detached && pcmOut.size() < maxBytes) {
                            val stillMine = synchronized(wavRecordLock) { wavSessionGen == myGen && activeWavRecording }
                            if (!stillMine) break
                            val read = recorder.read(buf, 0, buf.size)
                            if (read < 0) {
                                activeWavRecording = false
                                sendEvent(
                                    "speech.error",
                                    mapOf(
                                        "code" to read,
                                        "error" to "audio_read_error_$read",
                                        "message" to "麦克风采集异常 ($read)"
                                    )
                                )
                                break
                            }
                            if (read > 0) {
                                synchronized(pcmOut) {
                                    pcmOut.write(buf, 0, read)
                                }
                                val now = SystemClock.elapsedRealtime()
                                if (now - lastRmsEmit >= 60L) {
                                    lastRmsEmit = now
                                    var sumSq = 0.0
                                    var samples = 0
                                    var i = 0
                                    while (i + 1 < read) {
                                        val sample = ((buf[i + 1].toInt() shl 8) or (buf[i].toInt() and 0xFF)).toShort().toDouble()
                                        sumSq += sample * sample
                                        samples++
                                        i += 2
                                    }
                                    if (samples > 0) {
                                        val rms = kotlin.math.sqrt(sumSq / samples) / 32768.0
                                        val db = (20.0 * kotlin.math.log10(maxOf(rms, 1e-4)) + 45.0).coerceIn(-2.0, 12.0)
                                        sendEvent("speech.rms", mapOf("rms" to db, "rmsDb" to db))
                                    }
                                }
                            }
                        }
                        if (activeWavRecording && !detached && pcmOut.size() >= maxBytes) {
                            activeWavRecording = false
                            sendEvent("speech.state", mapOf("state" to "max_duration_reached"))
                        }
                    } catch (_: Throwable) {
                    } finally {
                        runCatching { recorder.stop() }
                        runCatching { recorder.release() }
                    }
                }, "grassbag-wav-rec").apply { isDaemon = true }
                wavRecordThread = worker
                worker.start()
                replySafe(result) { it.success(mapOf("ok" to true)) }
            }
        }
    }

    private fun stopNativeWavRecording(result: MethodChannel.Result) {
        val (worker, pcmStream) = synchronized(wavRecordLock) {
            wavRequestedActive = false
            activeWavRecording = false
            ++wavSessionGen
            val w = wavRecordThread
            wavRecordThread = null
            val s = wavBufferStream
            wavBufferStream = null
            w to s
        }
        runBg(result) {
            runCatching { worker?.join(800L) }
            val pcm = if (pcmStream != null) {
                synchronized(pcmStream) { pcmStream.toByteArray() }
            } else ByteArray(0)
            if (pcm.isEmpty()) {
                replySafe(result) { it.success(null) }
                return@runBg
            }
            val wav = wrapPcm16MonoAsWav(pcm, 16000)
            replySafe(result) { it.success(wav) }
        }
    }

    private fun wrapPcm16MonoAsWav(pcm: ByteArray, sampleRate: Int): ByteArray {
        val header = ByteBuffer.allocate(44).order(ByteOrder.LITTLE_ENDIAN)
        val byteRate = sampleRate * 2
        header.put("RIFF".toByteArray(Charsets.US_ASCII))
        header.putInt(36 + pcm.size)
        header.put("WAVE".toByteArray(Charsets.US_ASCII))
        header.put("fmt ".toByteArray(Charsets.US_ASCII))
        header.putInt(16)
        header.putShort(1) // PCM
        header.putShort(1) // Mono
        header.putInt(sampleRate)
        header.putInt(byteRate)
        header.putShort(2) // Block align
        header.putShort(16) // Bits per sample
        header.put("data".toByteArray(Charsets.US_ASCII))
        header.putInt(pcm.size)
        val out = ByteArray(44 + pcm.size)
        System.arraycopy(header.array(), 0, out, 0, 44)
        System.arraycopy(pcm, 0, out, 44, pcm.size)
        return out
    }

    private fun splitTextIntoTtsChunks(raw: String, maxChunkLen: Int = 1800): List<String> {
        val clean = raw.trim()
        if (clean.isEmpty()) return emptyList()
        if (clean.length <= maxChunkLen) return listOf(clean)
        val out = ArrayList<String>()
        var cursor = 0
        val n = clean.length
        while (cursor < n) {
            val endLimit = minOf(n, cursor + maxChunkLen)
            if (endLimit >= n) {
                val tail = clean.substring(cursor).trim()
                if (tail.isNotEmpty()) out.add(tail)
                break
            }
            var splitAt = -1
            for (i in endLimit - 1 downTo cursor + (maxChunkLen / 3)) {
                val ch = clean[i]
                if (ch == '。' || ch == '！' || ch == '？' || ch == '\n' ||
                    ch == '.' || ch == '!' || ch == '?' || ch == '；' || ch == ';'
                ) {
                    splitAt = i + 1
                    break
                }
            }
            if (splitAt <= cursor) {
                for (i in endLimit - 1 downTo cursor + (maxChunkLen / 2)) {
                    val ch = clean[i]
                    if (ch == '，' || ch == ',' || ch == ' ' || ch == '、') {
                        splitAt = i + 1
                        break
                    }
                }
            }
            if (splitAt <= cursor) splitAt = endLimit
            val slice = clean.substring(cursor, splitAt).trim()
            if (slice.isNotEmpty()) out.add(slice)
            cursor = splitAt
        }
        return out
    }

    private fun enqueueChunkedTts(eng: TextToSpeech, text: String, baseUtteranceId: String): Boolean {
        val chunks = splitTextIntoTtsChunks(text, 1800)
        if (chunks.isEmpty()) return false
        currentTtsUtteranceId = baseUtteranceId
        val total = chunks.size
        for (idx in chunks.indices) {
            val mode = if (idx == 0) TextToSpeech.QUEUE_FLUSH else TextToSpeech.QUEUE_ADD
            val chunkId = "$baseUtteranceId#$idx/$total"
            val code = eng.speak(chunks[idx], mode, null, chunkId)
            if (code == TextToSpeech.ERROR) {
                if (idx == 0) {
                    currentTtsUtteranceId = null
                    sendEvent("tts.state", mapOf("state" to "error", "utteranceId" to baseUtteranceId))
                    return false
                }
                break
            }
        }
        return true
    }

    private fun parseTtsChunkId(rawId: String?): Triple<String, Int, Int> {
        val raw = rawId.orEmpty()
        val hash = raw.indexOf('#')
        if (hash < 0) return Triple(raw, 0, 1)
        val base = raw.substring(0, hash)
        val rest = raw.substring(hash + 1)
        val slash = rest.indexOf('/')
        if (slash < 0) return Triple(base, 0, 1)
        val idx = rest.substring(0, slash).toIntOrNull() ?: 0
        val total = rest.substring(slash + 1).toIntOrNull() ?: 1
        return Triple(base, idx, maxOf(1, total))
    }

    private fun speakWithNativeTts(text: String, utteranceId: String, result: MethodChannel.Result) {
        if (text.isEmpty()) {
            replySafe(result) { it.success(false) }
            return
        }
        mainHandler.post {
            if (detached) {
                replySafe(result) { it.success(false) }
                return@post
            }
            val existing = ttsEngine
            if (existing != null && ttsReady) {
                val ok = enqueueChunkedTts(existing, text, utteranceId)
                replySafe(result) { it.success(ok) }
                return@post
            }
            pendingTtsSpeech = Pair(text, utteranceId)
            currentTtsUtteranceId = utteranceId
            if (existing == null) {
                ttsReady = false
                var createdTts: TextToSpeech? = null
                createdTts = TextToSpeech(activity.applicationContext) { status ->
                    runOnMainNowOrPost {
                        val instance = createdTts
                        val targetId = pendingTtsSpeech?.second ?: utteranceId
                        if (detached || instance == null || ttsEngine !== instance || status != TextToSpeech.SUCCESS) {
                            runCatching { instance?.shutdown() }
                            if (ttsEngine === instance) {
                                ttsEngine = null
                                ttsReady = false
                                pendingTtsSpeech = null
                                currentTtsUtteranceId = null
                            }
                            if (!detached) {
                                sendEvent("tts.state", mapOf("state" to "error", "utteranceId" to targetId))
                            }
                            return@runOnMainNowOrPost
                        }
                        val eng = instance
                        ttsReady = true
                        runCatching { eng.language = Locale.getDefault() }
                        eng.setOnUtteranceProgressListener(object : UtteranceProgressListener() {
                            override fun onStart(id: String?) {
                                val (baseId, idx, _) = parseTtsChunkId(id)
                                if (idx == 0) {
                                    sendEvent("tts.state", mapOf("state" to "speaking", "utteranceId" to baseId))
                                }
                            }
                            override fun onDone(id: String?) {
                                val (baseId, idx, total) = parseTtsChunkId(id)
                                if (idx >= total - 1) {
                                    if (currentTtsUtteranceId == baseId) currentTtsUtteranceId = null
                                    sendEvent("tts.state", mapOf("state" to "done", "utteranceId" to baseId))
                                }
                            }
                            @Deprecated("Deprecated in Java")
                            @Suppress("OVERRIDE_DEPRECATION")
                            override fun onError(id: String?) {
                                val (baseId, _, _) = parseTtsChunkId(id)
                                if (currentTtsUtteranceId == baseId) currentTtsUtteranceId = null
                                sendEvent("tts.state", mapOf("state" to "error", "utteranceId" to baseId))
                            }
                            override fun onError(id: String?, errorCode: Int) {
                                val (baseId, _, _) = parseTtsChunkId(id)
                                if (currentTtsUtteranceId == baseId) currentTtsUtteranceId = null
                                sendEvent("tts.state", mapOf("state" to "error", "utteranceId" to baseId))
                            }
                            override fun onStop(id: String?, interrupted: Boolean) {
                                val (baseId, _, _) = parseTtsChunkId(id)
                                if (currentTtsUtteranceId == baseId) currentTtsUtteranceId = null
                                sendEvent("tts.state", mapOf("state" to "stopped", "utteranceId" to baseId))
                            }
                        })
                        val queued = pendingTtsSpeech
                        pendingTtsSpeech = null
                        if (queued != null) {
                            enqueueChunkedTts(eng, queued.first, queued.second)
                        }
                    }
                }
                ttsEngine = createdTts
            }
            replySafe(result) { it.success(true) }
        }
    }

    private fun teardownSpeechAndTts() {
        synchronized(wavRecordLock) {
            wavRequestedActive = false
            activeWavRecording = false
            ++wavSessionGen
            wavBufferStream = null
            wavRecordThread = null
        }
        pendingTtsSpeech = null
        currentTtsUtteranceId = null
        runOnMainNowOrPost {
            runCatching { speechRecognizer?.cancel() }
            runCatching { speechRecognizer?.destroy() }
            speechRecognizer = null
            runCatching { ttsEngine?.stop() }
            runCatching { ttsEngine?.shutdown() }
            ttsEngine = null
            ttsReady = false
        }
    }

    companion object {
        const val METHOD_CHANNEL = "dev.grassbag/native"
        const val EVENT_CHANNEL = "dev.grassbag/native_events"
        internal const val MAX_BRIDGE_FILE_BYTES = 64 * 1024 * 1024 // 64 MiB (aligned with iOS gbMaxShareFileBytes)
        internal const val MAX_JSON_CACHE_BYTES = 16 * 1024 * 1024 // 16 MiB
        internal const val MAX_ATOMIC_COPY_BYTES = 50 * 1024 * 1024 // 50 MiB
        internal const val MAX_OPEN_PDF_DOCS = 3
        internal const val MIN_PDF_PAGE_DIM = 1
        internal const val MAX_PDF_PAGE_DIM = 16_384
        internal const val MIN_PDF_RENDER_WIDTH = 240
        internal const val MAX_PDF_RENDER_WIDTH = 2400
        internal const val MAX_PDF_RENDER_HEIGHT = 3600
        private val FILE_TEMP_RNG = SecureRandom()
        private val OWNER_ONLY_POSIX_PERMS = PosixFilePermissions.fromString("rw-------")
        private val SAFE_CACHE_NAME_REGEX = Regex("""^[A-Za-z0-9._-]+\.json$""")
        private val UNSAFE_FILE_CHARS_REGEX = Regex("""[/\\:*?"<>|\r\n]+""")

        internal data class SafeFileWriteResult(
            val file: File?,
            val error: String? = null,
            val rejectedTooLarge: Boolean = false,
        )

        internal fun executeGatedAdbShell(
            command: String,
            timeoutMs: Long,
            foregroundPackage: String?,
            blockedVisibleWindow: String?,
            executor: (String, Long) -> AdbPrivilegeController.ShellExecResult = { cmd, timeout ->
                AdbPrivilegeController.execPrivilegedShellSync(cmd, timeoutMs = timeout)
            }
        ): Map<String, Any?> {
            val gate = DroidBridgeDaemon.evaluateAdbExecGate(command, foregroundPackage, blockedVisibleWindow)
            if (!gate.allowed) {
                runCatching { Log.w("GrassBagBridgePlugin", "adb.execShell blocked by SafetyGate: ${gate.reason}") }
                return mapOf(
                    "ok" to false,
                    "exitCode" to gate.exitCode,
                    "stdout" to "",
                    "stderr" to gate.reason,
                    "channel" to "none",
                    "error" to gate.reason,
                )
            }
            val execRes = executor(command, timeoutMs)
            return mapOf(
                "ok" to execRes.ok,
                "exitCode" to execRes.exitCode,
                "stdout" to execRes.stdout,
                "stderr" to execRes.stderr,
                "channel" to execRes.channel,
                "error" to execRes.error,
            )
        }

        internal fun isSymbolicLinkNoFollow(file: File): Boolean {
            val lstat = runCatching { Os.lstat(file.absolutePath) }.getOrNull()
            if (lstat != null) {
                return OsConstants.S_ISLNK(lstat.st_mode)
            }
            return runCatching {
                Files.isSymbolicLink(file.toPath())
            }.getOrDefault(true)
        }

        private fun isDirectoryNoFollow(file: File): Boolean {
            val lstat = runCatching { Os.lstat(file.absolutePath) }.getOrNull()
            if (lstat != null) {
                return OsConstants.S_ISDIR(lstat.st_mode)
            }
            return runCatching {
                Files.isDirectory(file.toPath(), LinkOption.NOFOLLOW_LINKS)
            }.getOrDefault(false)
        }

        private fun isRegularFileNoFollow(file: File): Boolean {
            val lstat = runCatching { Os.lstat(file.absolutePath) }.getOrNull()
            if (lstat != null) {
                return OsConstants.S_ISREG(lstat.st_mode)
            }
            return runCatching {
                Files.isRegularFile(file.toPath(), LinkOption.NOFOLLOW_LINKS)
            }.getOrDefault(false)
        }

        private fun existsNoFollow(file: File): Boolean {
            val lstat = runCatching { Os.lstat(file.absolutePath) }.getOrNull()
            if (lstat != null) return true
            return runCatching {
                Files.exists(file.toPath(), LinkOption.NOFOLLOW_LINKS)
            }.getOrDefault(true)
        }

        internal fun resolveSafeSubdirectory(
            rootDir: File,
            subDirPath: String,
            createIfMissing: Boolean,
        ): File? {
            if (subDirPath.isBlank() ||
                subDirPath.indexOf('\u0000') >= 0 ||
                subDirPath.indexOf('\\') >= 0 ||
                subDirPath.startsWith('/')
            ) {
                return null
            }
            val segments = subDirPath.split('/')
            if (segments.isEmpty() || segments.any { it.isEmpty() || it == "." || it == ".." }) {
                return null
            }
            if (isSymbolicLinkNoFollow(rootDir)) return null
            if (!existsNoFollow(rootDir)) {
                if (!createIfMissing) return null
                runCatching { Files.createDirectories(rootDir.toPath()) }.getOrNull() ?: return null
            }
            if (isSymbolicLinkNoFollow(rootDir) || !isDirectoryNoFollow(rootDir)) return null

            val canonicalRoot = runCatching { rootDir.canonicalFile }.getOrNull() ?: return null
            val canonicalRootPath = canonicalRoot.toPath().normalize()
            var current = canonicalRoot
            for (seg in segments) {
                current = File(current, seg)
                if (isSymbolicLinkNoFollow(current)) return null
                if (existsNoFollow(current)) {
                    if (!isDirectoryNoFollow(current)) return null
                } else {
                    if (!createIfMissing) return null
                    runCatching { Files.createDirectory(current.toPath()) }.getOrNull() ?: return null
                    if (isSymbolicLinkNoFollow(current) || !isDirectoryNoFollow(current)) return null
                }
                val currentCanonical = runCatching { current.canonicalFile }.getOrNull() ?: return null
                val currentCanonicalPath = currentCanonical.toPath().normalize()
                if (!currentCanonicalPath.startsWith(canonicalRootPath) || currentCanonicalPath == canonicalRootPath) {
                    return null
                }
            }
            return runCatching { current.canonicalFile }.getOrNull()
        }

        internal fun resolveSafeDirectChildFile(
            baseDir: File,
            childName: String,
            allowCreateBaseDir: Boolean = false,
        ): File? {
            if (childName.isEmpty() ||
                childName == "." ||
                childName == ".." ||
                childName.indexOf('\u0000') >= 0 ||
                childName.indexOf('/') >= 0 ||
                childName.indexOf('\\') >= 0
            ) {
                return null
            }
            if (isSymbolicLinkNoFollow(baseDir)) return null
            if (!existsNoFollow(baseDir)) {
                if (!allowCreateBaseDir) return null
                runCatching { Files.createDirectories(baseDir.toPath()) }.getOrNull() ?: return null
            }
            if (isSymbolicLinkNoFollow(baseDir) || !isDirectoryNoFollow(baseDir)) return null

            val canonicalBase = runCatching { baseDir.canonicalFile }.getOrNull() ?: return null
            val canonicalBasePath = canonicalBase.toPath().normalize()
            val rawCandidate = File(baseDir, childName)
            val candidate = File(canonicalBase, childName)
            // Reject both live symlinks and dangling symlinks before any canonicalization/open.
            if (isSymbolicLinkNoFollow(rawCandidate) || isSymbolicLinkNoFollow(candidate)) {
                return null
            }
            if (existsNoFollow(candidate) && isDirectoryNoFollow(candidate)) {
                return null
            }
            val canonicalTarget = runCatching { candidate.canonicalFile }.getOrNull() ?: return null
            val canonicalTargetPath = canonicalTarget.toPath().normalize()
            if (canonicalTarget.parentFile != canonicalBase ||
                canonicalTargetPath.parent != canonicalBasePath ||
                !canonicalTargetPath.startsWith(canonicalBasePath) ||
                canonicalTargetPath == canonicalBasePath ||
                canonicalTarget.name != childName
            ) {
                return null
            }
            return candidate
        }

        private fun isAndroidOsUnavailable(t: Throwable): Boolean {
            if (t is ErrnoException) return false
            if (t is LinkageError || t is UnsupportedOperationException) return true
            if (t is RuntimeException && t.message?.contains("not mocked", ignoreCase = true) == true) {
                return true
            }
            return false
        }

        private fun formatTooLargeMessage(prefix: String, maxBytes: Int): String {
            return if (maxBytes >= 1024 * 1024 && maxBytes % (1024 * 1024) == 0) {
                "$prefix（上限 ${maxBytes / (1024 * 1024)} MiB）"
            } else {
                "$prefix（上限 $maxBytes B）"
            }
        }

        private fun setOwnerOnlyFilePermissions(file: File) {
            val chmodOk = try {
                Os.chmod(file.absolutePath, 0x180) // 0600
                true
            } catch (t: Throwable) {
                !isAndroidOsUnavailable(t)
            }
            if (!chmodOk) {
                runCatching {
                    Files.setPosixFilePermissions(file.toPath(), OWNER_ONLY_POSIX_PERMS)
                }
            }
        }

        private fun deleteRegularFileNoFollow(file: File) {
            if (isSymbolicLinkNoFollow(file) || isDirectoryNoFollow(file)) return
            val unlinked = try {
                Os.remove(file.absolutePath)
                true
            } catch (t: Throwable) {
                !isAndroidOsUnavailable(t)
            }
            if (!unlinked) {
                runCatching { Files.deleteIfExists(file.toPath()) }
            }
        }

        private fun openRegularFileReadOnlyNoFollowPfd(file: File): ParcelFileDescriptor {
            val fd = Os.open(
                file.absolutePath,
                OsConstants.O_RDONLY or OsConstants.O_NOFOLLOW or OsConstants.O_NONBLOCK,
                0,
            )
            return try {
                val st = Os.fstat(fd)
                if (!OsConstants.S_ISREG(st.st_mode)) {
                    throw IOException("PDF 预览缓存文件不是常规文件")
                }
                ParcelFileDescriptor.dup(fd)
            } finally {
                runCatching { Os.close(fd) }
            }
        }

        internal fun sanitizePdfPageSize(width: Int, height: Int): Pair<Int, Int> {
            val safeW = width.coerceIn(MIN_PDF_PAGE_DIM, MAX_PDF_PAGE_DIM)
            val safeH = height.coerceIn(MIN_PDF_PAGE_DIM, MAX_PDF_PAGE_DIM)
            return safeW to safeH
        }

        internal fun computeSafePdfRenderSize(
            pageWidth: Int,
            pageHeight: Int,
            targetWidth: Int,
        ): Pair<Int, Int> {
            val (safeW, safeH) = sanitizePdfPageSize(pageWidth, pageHeight)
            val clampedTargetW = targetWidth.coerceIn(MIN_PDF_RENDER_WIDTH, MAX_PDF_RENDER_WIDTH)
            val scaleByWidth = clampedTargetW.toDouble() / safeW.toDouble()
            val maxScaleByHeight = MAX_PDF_RENDER_HEIGHT.toDouble() / safeH.toDouble()
            val scale = minOf(scaleByWidth, maxScaleByHeight)
            val outW = Math.round(safeW.toDouble() * scale)
                .toInt()
                .coerceIn(1, MAX_PDF_RENDER_WIDTH)
            val outH = Math.round(safeH.toDouble() * scale)
                .toInt()
                .coerceIn(1, MAX_PDF_RENDER_HEIGHT)
            return outW to outH
        }

        private sealed class BoundedCopyOutcome {
            data class Ok(val bytesCopied: Long) : BoundedCopyOutcome()
            data object TooLarge : BoundedCopyOutcome()
            data class Failed(val reason: String) : BoundedCopyOutcome()
        }

        private fun streamRegularFileBoundedNoFollowJvm(
            sourceFile: File,
            maxBytes: Long,
            onValidatedOpen: () -> ((ByteArray, Int) -> Unit),
        ): BoundedCopyOutcome {
            val path = sourceFile.toPath()
            if (Files.isSymbolicLink(path)) {
                return BoundedCopyOutcome.Failed("源文件不可用或为符号链接")
            }
            val attrs = runCatching {
                Files.readAttributes(path, BasicFileAttributes::class.java, LinkOption.NOFOLLOW_LINKS)
            }.getOrNull() ?: return BoundedCopyOutcome.Failed("源文件不可用或为符号链接")
            if (!attrs.isRegularFile || attrs.isSymbolicLink) {
                return BoundedCopyOutcome.Failed("源文件不是常规文件")
            }
            val reportedSize = attrs.size()
            if (reportedSize < 0L || reportedSize > maxBytes) {
                return BoundedCopyOutcome.TooLarge
            }
            return try {
                Files.newInputStream(path, LinkOption.NOFOLLOW_LINKS).use { input ->
                    val sink = onValidatedOpen()
                    val buf = ByteArray(16 * 1024)
                    var total = 0L
                    while (true) {
                        val remaining = maxBytes - total
                        val toRead = if (remaining >= buf.size.toLong()) {
                            buf.size
                        } else {
                            (remaining + 1L).toInt().coerceAtLeast(1)
                        }
                        val n = input.read(buf, 0, toRead)
                        if (n <= 0) break
                        total += n.toLong()
                        if (total > maxBytes) {
                            return BoundedCopyOutcome.TooLarge
                        }
                        sink(buf, n)
                    }
                    BoundedCopyOutcome.Ok(total)
                }
            } catch (t: Throwable) {
                BoundedCopyOutcome.Failed(t.message ?: "源文件读取失败")
            }
        }

        private fun streamRegularFileBoundedNoFollow(
            sourceFile: File,
            maxBytes: Long,
            onValidatedOpen: () -> ((ByteArray, Int) -> Unit),
        ): BoundedCopyOutcome {
            if (maxBytes < 0L) {
                return BoundedCopyOutcome.Failed("无效的读取大小上限")
            }
            val fd = try {
                Os.open(
                    sourceFile.absolutePath,
                    OsConstants.O_RDONLY or OsConstants.O_NOFOLLOW or OsConstants.O_NONBLOCK,
                    0,
                )
            } catch (t: Throwable) {
                if (isAndroidOsUnavailable(t)) {
                    return streamRegularFileBoundedNoFollowJvm(sourceFile, maxBytes, onValidatedOpen)
                }
                return BoundedCopyOutcome.Failed("源文件不可用或为符号链接")
            } ?: return streamRegularFileBoundedNoFollowJvm(sourceFile, maxBytes, onValidatedOpen)

            return try {
                val st = try {
                    Os.fstat(fd)
                } catch (t: Throwable) {
                    if (isAndroidOsUnavailable(t)) {
                        return streamRegularFileBoundedNoFollowJvm(sourceFile, maxBytes, onValidatedOpen)
                    }
                    return BoundedCopyOutcome.Failed("无法校验源文件状态")
                } ?: return streamRegularFileBoundedNoFollowJvm(sourceFile, maxBytes, onValidatedOpen)

                val isRegular = try {
                    OsConstants.S_ISREG(st.st_mode)
                } catch (t: Throwable) {
                    if (isAndroidOsUnavailable(t)) {
                        return streamRegularFileBoundedNoFollowJvm(sourceFile, maxBytes, onValidatedOpen)
                    }
                    return BoundedCopyOutcome.Failed("无法校验源文件类型")
                }
                if (!isRegular) {
                    return BoundedCopyOutcome.Failed("源文件不是常规文件")
                }
                if (st.st_size < 0L || st.st_size > maxBytes) {
                    return BoundedCopyOutcome.TooLarge
                }
                val sink = onValidatedOpen()
                val buf = ByteArray(16 * 1024)
                var total = 0L
                while (true) {
                    val remaining = maxBytes - total
                    val toRead = if (remaining >= buf.size.toLong()) {
                        buf.size
                    } else {
                        (remaining + 1L).toInt().coerceAtLeast(1)
                    }
                    val n = try {
                        Os.read(fd, buf, 0, toRead)
                    } catch (e: ErrnoException) {
                        if (e.errno == OsConstants.EINTR) continue
                        return BoundedCopyOutcome.Failed("读取源文件失败")
                    } catch (t: Throwable) {
                        if (isAndroidOsUnavailable(t)) {
                            return streamRegularFileBoundedNoFollowJvm(sourceFile, maxBytes, onValidatedOpen)
                        }
                        return BoundedCopyOutcome.Failed(t.message ?: "读取源文件失败")
                    }
                    if (n <= 0) break
                    total += n.toLong()
                    if (total > maxBytes) {
                        return BoundedCopyOutcome.TooLarge
                    }
                    sink(buf, n)
                }
                BoundedCopyOutcome.Ok(total)
            } catch (t: Throwable) {
                BoundedCopyOutcome.Failed(t.message ?: "读取源文件失败")
            } finally {
                runCatching { Os.close(fd) }
            }
        }

        internal fun readRegularFileBytesBoundedNoFollow(file: File, maxBytes: Int): ByteArray? {
            if (maxBytes < 0) return null
            var out: ByteArrayOutputStream? = null
            val outcome = streamRegularFileBoundedNoFollow(file, maxBytes.toLong()) {
                val stream = ByteArrayOutputStream()
                out = stream
                { buf, len -> stream.write(buf, 0, len) }
            }
            return when (outcome) {
                is BoundedCopyOutcome.Ok -> out?.toByteArray() ?: ByteArray(0)
                BoundedCopyOutcome.TooLarge, is BoundedCopyOutcome.Failed -> null
            }
        }

        private fun nextRandomTempFile(parentDir: File, prefix: String): File {
            val nonce = ByteArray(12).also(FILE_TEMP_RNG::nextBytes)
                .joinToString("") { "%02x".format(it) }
            return File(parentDir, "$prefix$nonce.tmp")
        }

        private fun openOwnerOnlyExclusiveTempWriter(
            tmpFile: File,
            syncFd: Boolean,
        ): Pair<(ByteArray, Int) -> Unit, () -> Unit> {
            val fd = try {
                Os.open(
                    tmpFile.absolutePath,
                    OsConstants.O_CREAT or OsConstants.O_EXCL or OsConstants.O_WRONLY or OsConstants.O_NOFOLLOW,
                    0x180, // 0600
                )
            } catch (t: Throwable) {
                if (!isAndroidOsUnavailable(t)) throw t
                null
            }
            if (fd != null) {
                var closed = false
                val writeChunk: (ByteArray, Int) -> Unit = { buf, len ->
                    var offset = 0
                    while (offset < len) {
                        val n = try {
                            Os.write(fd, buf, offset, len - offset)
                        } catch (e: ErrnoException) {
                            if (e.errno == OsConstants.EINTR) continue
                            throw e
                        }
                        if (n <= 0) throw IOException("写入临时文件失败")
                        offset += n
                    }
                }
                val finish: () -> Unit = {
                    if (!closed) {
                        closed = true
                        try {
                            runCatching { Os.fchmod(fd, 0x180) }
                            if (syncFd) {
                                Os.fsync(fd)
                            }
                        } finally {
                            runCatching { Os.close(fd) }
                        }
                    }
                }
                return writeChunk to finish
            }

            val options = setOf<java.nio.file.OpenOption>(
                StandardOpenOption.CREATE_NEW,
                StandardOpenOption.WRITE,
                LinkOption.NOFOLLOW_LINKS,
            )
            val channel = try {
                FileChannel.open(
                    tmpFile.toPath(),
                    options,
                    PosixFilePermissions.asFileAttribute(OWNER_ONLY_POSIX_PERMS),
                )
            } catch (_: UnsupportedOperationException) {
                FileChannel.open(tmpFile.toPath(), options)
            }
            var closed = false
            val writeChunk: (ByteArray, Int) -> Unit = { buf, len ->
                val bb = ByteBuffer.wrap(buf, 0, len)
                while (bb.hasRemaining()) {
                    val n = channel.write(bb)
                    if (n <= 0) throw IOException("写入临时文件失败")
                }
            }
            val finish: () -> Unit = {
                if (!closed) {
                    closed = true
                    try {
                        if (syncFd) {
                            runCatching { channel.force(true) }
                        }
                    } finally {
                        runCatching { channel.close() }
                    }
                    setOwnerOnlyFilePermissions(tmpFile)
                }
            }
            return writeChunk to finish
        }

        private fun moveTempFileAtomicallyNoFollow(
            tmpPath: java.nio.file.Path,
            parentDir: File,
            target: File,
        ): Boolean {
            val tmpFile = tmpPath.toFile()
            if (isSymbolicLinkNoFollow(parentDir) ||
                !isDirectoryNoFollow(parentDir) ||
                isSymbolicLinkNoFollow(tmpFile) ||
                !isRegularFileNoFollow(tmpFile) ||
                isSymbolicLinkNoFollow(target) ||
                isDirectoryNoFollow(target)
            ) {
                return false
            }
            val renamedViaOs = try {
                Os.rename(tmpFile.absolutePath, target.absolutePath)
                true
            } catch (t: Throwable) {
                if (!isAndroidOsUnavailable(t)) {
                    throw t
                }
                false
            }
            if (!renamedViaOs) {
                val targetPath = target.toPath()
                try {
                    Files.move(
                        tmpPath,
                        targetPath,
                        StandardCopyOption.ATOMIC_MOVE,
                        StandardCopyOption.REPLACE_EXISTING,
                    )
                } catch (_: AtomicMoveNotSupportedException) {
                    if (isSymbolicLinkNoFollow(parentDir) ||
                        isSymbolicLinkNoFollow(target) ||
                        isDirectoryNoFollow(target)
                    ) {
                        return false
                    }
                    Files.move(
                        tmpPath,
                        targetPath,
                        StandardCopyOption.REPLACE_EXISTING,
                    )
                }
            }
            if (isSymbolicLinkNoFollow(target) || !isRegularFileNoFollow(target)) {
                return false
            }
            setOwnerOnlyFilePermissions(target)
            return true
        }

        internal fun writeBytesAtomicallyToSafeChild(
            baseDir: File,
            childName: String,
            bytes: ByteArray,
            maxBytes: Int? = null,
            syncFd: Boolean = false,
            tooLargeMessage: String? = null,
        ): SafeFileWriteResult {
            if (maxBytes != null && bytes.size > maxBytes) {
                val msg = tooLargeMessage ?: formatTooLargeMessage("文件过大", maxBytes)
                return SafeFileWriteResult(file = null, error = msg, rejectedTooLarge = true)
            }
            val target = resolveSafeDirectChildFile(baseDir, childName, allowCreateBaseDir = true)
                ?: return SafeFileWriteResult(file = null, error = "目标文件路径不安全")
            val parentDir = target.parentFile
                ?: return SafeFileWriteResult(file = null, error = "目标目录无效")
            val tmpFile = nextRandomTempFile(parentDir, ".gb-")
            val tmpPath = tmpFile.toPath()
            var finishWriter: (() -> Unit)? = null
            var committed = false
            return try {
                val (writeChunk, finish) = openOwnerOnlyExclusiveTempWriter(tmpFile, syncFd = syncFd)
                finishWriter = finish
                if (bytes.isNotEmpty()) {
                    writeChunk(bytes, bytes.size)
                }
                finish()
                finishWriter = null
                if (!moveTempFileAtomicallyNoFollow(tmpPath, parentDir, target)) {
                    SafeFileWriteResult(file = null, error = "拒绝覆盖符号链接或目录目标")
                } else {
                    committed = true
                    SafeFileWriteResult(file = target)
                }
            } catch (t: Throwable) {
                SafeFileWriteResult(file = null, error = t.message ?: "安全写入失败")
            } finally {
                runCatching { finishWriter?.invoke() }
                if (!committed) {
                    deleteRegularFileNoFollow(tmpFile)
                }
            }
        }

        internal fun copyFileAtomicallyToSafeChild(
            baseDir: File,
            childName: String,
            sourceFile: File,
            maxBytes: Int = MAX_ATOMIC_COPY_BYTES,
        ): SafeFileWriteResult {
            if (maxBytes < 0) {
                return SafeFileWriteResult(file = null, error = "无效的拷贝大小上限")
            }
            val target = resolveSafeDirectChildFile(baseDir, childName, allowCreateBaseDir = true)
                ?: return SafeFileWriteResult(file = null, error = "目标文件路径不安全")
            val parentDir = target.parentFile
                ?: return SafeFileWriteResult(file = null, error = "目标目录无效")
            var tmpFile: File? = null
            var finishWriter: (() -> Unit)? = null
            var committed = false
            return try {
                val outcome = streamRegularFileBoundedNoFollow(sourceFile, maxBytes.toLong()) {
                    val createdTmp = nextRandomTempFile(parentDir, ".gb-copy-")
                    tmpFile = createdTmp
                    val (writeChunk, finish) = openOwnerOnlyExclusiveTempWriter(
                        createdTmp,
                        syncFd = true,
                    )
                    finishWriter = finish
                    writeChunk
                }
                when (outcome) {
                    BoundedCopyOutcome.TooLarge -> SafeFileWriteResult(
                        file = null,
                        error = formatTooLargeMessage("源文件过大", maxBytes),
                        rejectedTooLarge = true,
                    )
                    is BoundedCopyOutcome.Failed -> SafeFileWriteResult(
                        file = null,
                        error = outcome.reason,
                    )
                    is BoundedCopyOutcome.Ok -> {
                        finishWriter?.invoke()
                        finishWriter = null
                        val createdTmp = tmpFile
                            ?: return SafeFileWriteResult(file = null, error = "无法创建安全临时文件")
                        if (!moveTempFileAtomicallyNoFollow(createdTmp.toPath(), parentDir, target)) {
                            SafeFileWriteResult(file = null, error = "拒绝覆盖符号链接或目录目标")
                        } else {
                            committed = true
                            SafeFileWriteResult(file = target)
                        }
                    }
                }
            } catch (t: Throwable) {
                SafeFileWriteResult(file = null, error = t.message ?: "安全复制失败")
            } finally {
                runCatching { finishWriter?.invoke() }
                if (!committed) {
                    tmpFile?.let { deleteRegularFileNoFollow(it) }
                }
            }
        }

        internal fun readSafeJsonCache(
            filesDir: File,
            rawName: String?,
            maxBytes: Int = MAX_JSON_CACHE_BYTES,
        ): String? {
            if (maxBytes < 0) return null
            val name = sanitizeCacheFileName(rawName) ?: return null
            val dir = resolveSafeSubdirectory(filesDir, "gb_cache", createIfMissing = false) ?: return null
            val target = resolveSafeDirectChildFile(dir, name, allowCreateBaseDir = false) ?: return null
            val bytes = readRegularFileBytesBoundedNoFollow(target, maxBytes) ?: return null
            return bytes.toString(Charsets.UTF_8)
        }

        internal fun writeSafeJsonCache(
            filesDir: File,
            rawName: String?,
            data: String?,
            maxBytes: Int = MAX_JSON_CACHE_BYTES,
        ): Boolean {
            if (maxBytes < 0) return false
            val name = sanitizeCacheFileName(rawName) ?: return false
            if (data == null) return false
            if (data.length > maxBytes) return false
            val bytes = data.toByteArray(Charsets.UTF_8)
            if (bytes.size > maxBytes) return false
            val dir = resolveSafeSubdirectory(filesDir, "gb_cache", createIfMissing = true) ?: return false
            val res = writeBytesAtomicallyToSafeChild(
                baseDir = dir,
                childName = name,
                bytes = bytes,
                maxBytes = maxBytes,
                syncFd = true,
            )
            return res.file != null
        }

        internal fun deleteSafeJsonCache(filesDir: File, rawName: String?): Boolean {
            val name = sanitizeCacheFileName(rawName) ?: return false
            if (isSymbolicLinkNoFollow(filesDir)) return false
            val rawDir = File(filesDir, "gb_cache")
            if (isSymbolicLinkNoFollow(rawDir)) return false
            if (!existsNoFollow(rawDir)) return true
            val dir = resolveSafeSubdirectory(filesDir, "gb_cache", createIfMissing = false) ?: return false
            val target = resolveSafeDirectChildFile(dir, name, allowCreateBaseDir = false) ?: return false
            if (!existsNoFollow(target)) return true
            if (isSymbolicLinkNoFollow(target) || !isRegularFileNoFollow(target)) return false
            return runCatching { Files.deleteIfExists(target.toPath()) }.getOrDefault(false)
        }

        internal fun prepareSafeShareFile(
            cacheDir: File,
            rawName: String?,
            payload: ByteArray,
            temporary: Boolean,
            maxBytes: Int = MAX_BRIDGE_FILE_BYTES,
        ): SafeFileWriteResult {
            val limitMiB = maxOf(1, maxBytes / (1024 * 1024))
            val tooLargeMsg = "分享文件过大（上限 $limitMiB MiB）"
            if (payload.size > maxBytes) {
                return SafeFileWriteResult(file = null, error = tooLargeMsg, rejectedTooLarge = true)
            }
            val safeName = sanitizeSafeFileName(rawName, "grassbag-file.bin")
            val subDirName = if (temporary) "ephemeral_share" else "share"
            val shareDir = resolveSafeSubdirectory(cacheDir, subDirName, createIfMissing = true)
                ?: return SafeFileWriteResult(file = null, error = "分享缓存目录不安全")
            return writeBytesAtomicallyToSafeChild(
                baseDir = shareDir,
                childName = safeName,
                bytes = payload,
                maxBytes = maxBytes,
                tooLargeMessage = tooLargeMsg,
            )
        }

        internal fun prepareSafeBackupShareFile(
            cacheDir: File,
            sourceFile: File,
            rawFileName: String?,
        ): SafeFileWriteResult {
            val sanitizedName = sanitizeSafeFileName(rawFileName, "GrassBag-Backup.gbag.enc")
            val safeName = if (sanitizedName.endsWith(".gbag.enc")) {
                sanitizedName
            } else {
                "$sanitizedName.gbag.enc"
            }
            val shareDir = resolveSafeSubdirectory(cacheDir, "share", createIfMissing = true)
                ?: return SafeFileWriteResult(file = null, error = "分享缓存目录不安全")
            return copyFileAtomicallyToSafeChild(
                baseDir = shareDir,
                childName = safeName,
                sourceFile = sourceFile,
            )
        }

        internal fun prepareSafePdfPreviewFile(
            cacheDir: File,
            docId: String,
            rawBytes: ByteArray?,
            maxBytes: Int = MAX_BRIDGE_FILE_BYTES,
        ): SafeFileWriteResult {
            if (rawBytes == null || rawBytes.isEmpty()) {
                return SafeFileWriteResult(file = null, error = "PDF 数据为空")
            }
            val limitMiB = maxOf(1, maxBytes / (1024 * 1024))
            val tooLargeMsg = "PDF 文件过大（上限 $limitMiB MiB）"
            if (rawBytes.size > maxBytes) {
                return SafeFileWriteResult(file = null, error = tooLargeMsg, rejectedTooLarge = true)
            }
            val pdfDir = resolveSafeSubdirectory(cacheDir, "pdf_preview", createIfMissing = true)
                ?: return SafeFileWriteResult(file = null, error = "PDF 预览缓存目录不安全")
            return writeBytesAtomicallyToSafeChild(
                baseDir = pdfDir,
                childName = "$docId.pdf",
                bytes = rawBytes,
                maxBytes = maxBytes,
                tooLargeMessage = tooLargeMsg,
            )
        }

        internal const val ANDROID_AUDIO_MAX_REDIRECTS = 5
        internal const val ANDROID_AUDIO_MAX_DOWNLOAD_BYTES = 25L * 1024L * 1024L
        internal const val ANDROID_AUDIO_CONNECT_TIMEOUT_MS = 15_000
        internal const val ANDROID_AUDIO_READ_TIMEOUT_MS = 45_000
        internal const val ANDROID_AUDIO_PREFETCH_DIR_NAME = "audio_prefetch"

        internal data class ValidatedAudioSource(
            val dataSource: String,
            val isRemote: Boolean,
        )

        internal data class ValidatedRemoteAudioTarget(
            val url: String,
            val uri: URI,
            val scheme: String,
            val host: String,
            val normalizedHost: String,
            val port: Int,
            val resolvedAddresses: List<InetAddress>,
        )

        internal data class PrefetchedAudioResult(
            val file: File?,
            val finalUrl: String? = null,
            val bytes: Long = 0L,
            val error: String? = null,
            val cancelled: Boolean = false,
        )

        internal data class LanDshProbeMeta(
            val isDsh: Boolean,
            val dshVersion: String?,
            val hasGbridge: Boolean,
            val requiresAuth: Boolean,
            val surface: String?,
        )

        internal data class WebViewCookiePair(
            val name: String,
            val value: String,
        ) {
            fun asHeaderPair(): String = "$name=$value"
        }

        internal data class ValidatedWebViewCookieUrl(
            val url: String,
            val host: String,
            val isSecure: Boolean,
        )

        internal data class ValidatedWebViewCookieRequest(
            val url: String,
            val host: String,
            val isSecure: Boolean,
            val pairs: List<WebViewCookiePair>,
        )

        private val WEBVIEW_COOKIE_ATTRIBUTE_KEYS = setOf(
            "path",
            "domain",
            "expires",
            "max-age",
            "samesite",
            "priority",
            "httponly",
            "secure",
            "partitioned",
        )

        private fun containsCookieHeaderControlChar(s: String): Boolean {
            var i = 0
            while (i < s.length) {
                val cp = s.codePointAt(i)
                if (cp != 0x09 && (cp < 0x20 || cp == 0x7F || Character.getType(cp) == Character.CONTROL.toInt())) {
                    return true
                }
                i += Character.charCount(cp)
            }
            return false
        }

        internal fun validateWebViewCookieUrl(rawUrl: String?): ValidatedWebViewCookieUrl? {
            if (rawUrl == null || containsControlChar(rawUrl)) return null
            val trimmed = rawUrl.trim()
            if (trimmed.isEmpty()) return null
            if (trimmed.any { it.isWhitespace() || it == '\\' }) return null

            val uri = runCatching { URI(trimmed) }.getOrNull() ?: return null
            val scheme = uri.scheme?.lowercase(Locale.ROOT) ?: return null
            if (scheme != "http" && scheme != "https") return null

            val rawAuthority = uri.rawAuthority?.trim() ?: return null
            if (rawAuthority.isEmpty() || rawAuthority.contains('/') || rawAuthority.contains('\\')) return null

            val host = uri.host?.trim() ?: return null
            if (host.isEmpty() || host.contains('/') || host.contains('\\')) return null
            if (host.any { it.isWhitespace() } || containsControlChar(host)) return null

            return ValidatedWebViewCookieUrl(
                url = trimmed,
                host = host,
                isSecure = scheme == "https",
            )
        }

        internal fun parseWebViewCookieHeader(rawHeader: String?): List<WebViewCookiePair> {
            if (rawHeader == null || containsCookieHeaderControlChar(rawHeader)) return emptyList()
            if (rawHeader.isBlank()) return emptyList()

            val pairs = mutableListOf<WebViewCookiePair>()
            for (rawPart in rawHeader.split(";")) {
                val part = rawPart.trim()
                val eq = part.indexOf('=')
                if (eq <= 0) continue
                val name = part.substring(0, eq).trim()
                if (name.isEmpty()) continue
                if (name.lowercase(Locale.ROOT) in WEBVIEW_COOKIE_ATTRIBUTE_KEYS) continue
                val value = part.substring(eq + 1).trim()
                pairs.add(WebViewCookiePair(name = name, value = value))
            }
            return pairs
        }

        internal fun validateWebViewCookieSetRequest(
            rawUrl: String?,
            rawHeader: String?,
        ): ValidatedWebViewCookieRequest? {
            val validatedUrl = validateWebViewCookieUrl(rawUrl) ?: return null
            val pairs = parseWebViewCookieHeader(rawHeader)
            if (pairs.isEmpty()) return null
            return ValidatedWebViewCookieRequest(
                url = validatedUrl.url,
                host = validatedUrl.host,
                isSecure = validatedUrl.isSecure,
                pairs = pairs,
            )
        }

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

        private val BLOCKED_CLOUD_METADATA_HOSTS = setOf(
            "metadata.google.internal",
            "metadata.goog",
            "metadata.azure.internal",
            "instance-data",
            "instance-data.ec2.internal",
            "metadata.tencentyun.com",
        )

        private fun isMalformedNumericAudioHost(normalizedHost: String): Boolean {
            val labels = normalizedHost.split('.')
            if (labels.isEmpty() || labels.any { it.isEmpty() }) return true
            val last = labels.last()
            val lastIsDecimalOrOctal = last.all { it in '0'..'9' }
            val lastIsHex = last.startsWith("0x") &&
                last.substring(2).all { it in '0'..'9' || it in 'a'..'f' }
            if (!lastIsDecimalOrOctal && !lastIsHex) return false
            // Valid IPv4 literals (e.g. 93.184.216.34) are parsed by parseIpv4Literal;
            // malformed numeric/hex/octal endings (e.g. 1.2.3.0xdeadbeef, 1.2.3.08, foo.0xdeadbeef) fail closed.
            return parseIpv4Literal(normalizedHost) == null
        }

        private fun isBlockedAudioHostname(normalizedHost: String): Boolean {
            if (normalizedHost.isEmpty()) return true
            if (normalizedHost.startsWith('.') || normalizedHost.endsWith('.') || normalizedHost.contains("..")) {
                return true
            }
            if (normalizedHost == "localhost" || normalizedHost.endsWith(".localhost")) return true
            if (normalizedHost == "ip6-localhost" || normalizedHost == "ip6-loopback") return true
            if (normalizedHost == "local" || normalizedHost.endsWith(".local")) return true
            for (meta in BLOCKED_CLOUD_METADATA_HOSTS) {
                if (normalizedHost == meta || normalizedHost.endsWith(".$meta")) return true
            }
            if (!normalizedHost.contains(':') && isMalformedNumericAudioHost(normalizedHost)) {
                return true
            }
            return false
        }

        private fun isBlockedIpv4Bytes(v4: ByteArray): Boolean {
            if (v4.size != 4) return true
            val b0 = v4[0].toInt() and 0xFF
            val b1 = v4[1].toInt() and 0xFF
            val b2 = v4[2].toInt() and 0xFF
            val b3 = v4[3].toInt() and 0xFF
            // Unspecified 0.0.0.0/8, loopback 127.0.0.0/8, link-local / IMDS 169.254.0.0/16
            if (b0 == 0 || b0 == 127 || (b0 == 169 && b1 == 254)) return true
            // Private RFC 1918: 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16
            if (b0 == 10) return true
            if (b0 == 172 && b1 in 16..31) return true
            if (b0 == 192 && b1 == 168) return true
            // CGNAT 100.64.0.0/10 (RFC 6598; also covers Alibaba Cloud IMDS 100.100.100.200)
            if (b0 == 100 && b1 in 64..127) return true
            if (b0 == 100 && b1 == 100 && b2 == 100 && b3 == 200) return true
            // IETF Protocol Assignments 192.0.0.0/24 & TEST-NET-1 192.0.2.0/24
            if (b0 == 192 && b1 == 0 && (b2 == 0 || b2 == 2)) return true
            // 6to4 Relay Anycast 192.88.99.0/24
            if (b0 == 192 && b1 == 88 && b2 == 99) return true
            // Benchmarking 198.18.0.0/15
            if (b0 == 198 && (b1 == 18 || b1 == 19)) return true
            // TEST-NET-2 198.51.100.0/24
            if (b0 == 198 && b1 == 51 && b2 == 100) return true
            // TEST-NET-3 203.0.113.0/24
            if (b0 == 203 && b1 == 0 && b2 == 113) return true
            // Multicast 224.0.0.0/4 & Reserved / Broadcast 240.0.0.0/4
            if (b0 >= 224) return true
            return false
        }

        private fun isBlockedIpv6Bytes(v6: ByteArray): Boolean {
            if (v6.size != 16) return true
            // Unspecified ::
            if (v6.all { it == 0.toByte() }) return true
            // Loopback ::1
            if ((0 until 15).all { v6[it] == 0.toByte() } && v6[15] == 1.toByte()) return true
            val b0 = v6[0].toInt() and 0xFF
            val b1 = v6[1].toInt() and 0xFF
            val b2 = v6[2].toInt() and 0xFF
            val b3 = v6[3].toInt() and 0xFF
            val b4 = v6[4].toInt() and 0xFF
            val b5 = v6[5].toInt() and 0xFF
            // Link-local fe80::/10 and deprecated site-local fec0::/10 (RFC 3879)
            if (b0 == 0xFE && ((b1 and 0xC0) == 0x80 || (b1 and 0xC0) == 0xC0)) return true
            // Unique Local Address (ULA) fc00::/7 (includes AWS IPv6 IMDS fd00:ec2::254)
            if ((b0 and 0xFE) == 0xFC) return true
            // Multicast ff00::/8
            if (b0 == 0xFF) return true
            // Discard-Only 100::/64 (RFC 6666)
            if (b0 == 0x01 && b1 == 0x00 && (2 until 8).all { v6[it] == 0.toByte() }) return true
            // Documentation 2001:db8::/32 (RFC 3849)
            if (b0 == 0x20 && b1 == 0x01 && b2 == 0x0D && b3 == 0xB8) return true
            // Benchmarking 2001:2::/48 (RFC 5180)
            if (b0 == 0x20 && b1 == 0x01 && b2 == 0x00 && b3 == 0x02 && b4 == 0x00 && b5 == 0x00) return true
            // ORCHID / ORCHIDv2 2001:10::/28 and 2001:20::/28
            if (b0 == 0x20 && b1 == 0x01 && b2 == 0x00 &&
                ((b3 and 0xF0) == 0x10 || (b3 and 0xF0) == 0x20)
            ) {
                return true
            }
            // NAT64 Well-Known Prefix 64:ff9b::/96 (RFC 6052) - fail closed
            if (b0 == 0x00 && b1 == 0x64 && b2 == 0xFF && b3 == 0x9B &&
                (4 until 12).all { v6[it] == 0.toByte() }
            ) {
                return true
            }
            // NAT64 Local-Use Prefix 64:ff9b:1::/48 (RFC 8215) - fail closed
            if (b0 == 0x00 && b1 == 0x64 && b2 == 0xFF && b3 == 0x9B && b4 == 0x00 && b5 == 0x01) {
                return true
            }
            // 6to4 2002::/16 (RFC 3056) - fail closed
            if (b0 == 0x20 && b1 == 0x02) return true
            // Teredo 2001:0000::/32 (RFC 4380) - fail closed
            if (b0 == 0x20 && b1 == 0x01 && b2 == 0x00 && b3 == 0x00) return true
            // IPv4-mapped IPv6 ::ffff:0:0/96
            if ((0 until 10).all { v6[it] == 0.toByte() } && v6[10] == 0xFF.toByte() && v6[11] == 0xFF.toByte()) {
                return isBlockedIpv4Bytes(v6.copyOfRange(12, 16))
            }
            // IPv4-translated IPv6 ::ffff:0:0:0/96
            if ((0 until 8).all { v6[it] == 0.toByte() } &&
                v6[8] == 0xFF.toByte() && v6[9] == 0xFF.toByte() &&
                v6[10] == 0.toByte() && v6[11] == 0.toByte()
            ) {
                return isBlockedIpv4Bytes(v6.copyOfRange(12, 16))
            }
            // IPv4-compatible IPv6 ::/96
            if ((0 until 12).all { v6[it] == 0.toByte() }) {
                return isBlockedIpv4Bytes(v6.copyOfRange(12, 16))
            }
            return false
        }

        private fun isBlockedInetAddress(addr: InetAddress): Boolean {
            val bytes = addr.address ?: return true
            return when (bytes.size) {
                4 -> isBlockedIpv4Bytes(bytes)
                16 -> isBlockedIpv6Bytes(bytes)
                else -> true
            }
        }

        internal fun validateRemoteAudioTarget(
            rawUrl: String?,
            hostResolver: ((String) -> Array<InetAddress>)? = InetAddress::getAllByName,
        ): ValidatedRemoteAudioTarget? {
            if (rawUrl == null || containsControlChar(rawUrl)) return null
            val trimmed = rawUrl.trim()
            if (trimmed.isEmpty()) return null
            if (trimmed.any { it.isWhitespace() || it == '\\' }) return null

            val uri = runCatching { URI(trimmed) }.getOrNull() ?: return null
            val scheme = uri.scheme?.lowercase(Locale.ROOT) ?: return null
            if (scheme != "http" && scheme != "https") return null
            val rawAuthority = uri.rawAuthority?.trim() ?: return null
            if (rawAuthority.isEmpty() || rawAuthority.contains('/') || rawAuthority.contains('\\')) return null
            if (rawAuthority.endsWith(':')) return null
            if (uri.rawUserInfo != null || rawAuthority.contains('@')) return null
            val port = uri.port
            if (port != -1 && port !in 1..65535) return null
            val rawHost = uri.host?.trim()
            if (rawHost.isNullOrEmpty() || rawHost.contains('/') || rawHost.contains('\\')) return null
            if (rawHost.any { it.isWhitespace() } || containsControlChar(rawHost)) return null

            val isBracketed = rawHost.startsWith('[') && rawHost.endsWith(']')
            val unbracketed = if (isBracketed) rawHost.substring(1, rawHost.length - 1) else rawHost
            if (unbracketed.contains('[') || unbracketed.contains(']')) return null
            val normalizedHost = if (isBracketed || unbracketed.contains(':')) {
                unbracketed.lowercase(Locale.ROOT)
            } else {
                val lowerHost = unbracketed.lowercase(Locale.ROOT)
                if (lowerHost.endsWith('.')) lowerHost.dropLast(1) else lowerHost
            }
            if (normalizedHost.isEmpty()) return null

            if (isBlockedAudioHostname(normalizedHost)) {
                return null
            }

            val resolvedAddresses: List<InetAddress> = if (isBracketed || normalizedHost.contains(':')) {
                val v6 = parseIpv6Literal(normalizedHost) ?: return null
                if (isBlockedIpv6Bytes(v6)) return null
                val addr = runCatching { InetAddress.getByAddress(v6) }.getOrNull() ?: return null
                listOf(addr)
            } else {
                val v4 = parseIpv4Literal(normalizedHost)
                if (v4 != null) {
                    if (isBlockedIpv4Bytes(v4)) return null
                    val addr = runCatching { InetAddress.getByAddress(v4) }.getOrNull() ?: return null
                    listOf(addr)
                } else if (isMalformedNumericAudioHost(normalizedHost)) {
                    return null
                } else {
                    val resolver = hostResolver ?: return null
                    val resolved = runCatching { resolver(normalizedHost) }.getOrNull() ?: return null
                    if (resolved.isEmpty() || resolved.any { isBlockedInetAddress(it) }) {
                        return null
                    }
                    val unique = ArrayList<InetAddress>(resolved.size)
                    for (candidate in resolved) {
                        val cBytes = candidate.address ?: return null
                        if (unique.none { it.address.contentEquals(cBytes) }) {
                            unique.add(candidate)
                        }
                    }
                    if (unique.isEmpty()) return null
                    unique
                }
            }

            return ValidatedRemoteAudioTarget(
                url = trimmed,
                uri = uri,
                scheme = scheme,
                host = rawHost,
                normalizedHost = normalizedHost,
                port = port,
                resolvedAddresses = resolvedAddresses,
            )
        }

        internal class PinnedAudioSocketFactory(
            private val pinnedAddresses: List<InetAddress>,
            private val defaultConnectTimeoutMs: Int = ANDROID_AUDIO_CONNECT_TIMEOUT_MS,
            private val delegate: SocketFactory = SocketFactory.getDefault(),
        ) : SocketFactory() {
            init {
                require(pinnedAddresses.isNotEmpty()) { "pinnedAddresses must not be empty" }
            }

            internal fun connectPinned(port: Int, timeoutMs: Int = defaultConnectTimeoutMs): Socket {
                val effectiveTimeout = if (timeoutMs > 0) timeoutMs else defaultConnectTimeoutMs
                var lastError: IOException? = null
                for (addr in pinnedAddresses) {
                    val sock = delegate.createSocket()
                    try {
                        sock.connect(InetSocketAddress(addr, port), effectiveTimeout)
                        return sock
                    } catch (e: IOException) {
                        runCatching { sock.close() }
                        lastError = e
                    }
                }
                throw lastError ?: IOException("无法连接到已校验的固定 IP")
            }

            override fun createSocket(): Socket = object : Socket() {
                override fun connect(endpoint: SocketAddress) {
                    connect(endpoint, defaultConnectTimeoutMs)
                }

                override fun connect(endpoint: SocketAddress, timeout: Int) {
                    val port = (endpoint as? InetSocketAddress)?.port
                        ?: throw IOException("不支持的连接地址类型")
                    val effectiveTimeout = if (timeout > 0) timeout else defaultConnectTimeoutMs
                    super.connect(InetSocketAddress(pinnedAddresses.first(), port), effectiveTimeout)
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
                var lastError: IOException? = null
                for (addr in pinnedAddresses) {
                    val sock = delegate.createSocket()
                    try {
                        sock.bind(InetSocketAddress(localHost, localPort))
                        sock.connect(InetSocketAddress(addr, port), defaultConnectTimeoutMs)
                        return sock
                    } catch (e: IOException) {
                        runCatching { sock.close() }
                        lastError = e
                    }
                }
                throw lastError ?: IOException("无法连接到已校验的固定 IP")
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

        internal class PinnedAudioSSLSocketFactory(
            private val delegate: SSLSocketFactory,
            internal val expectedHost: String,
            internal val pinnedAddresses: List<InetAddress>,
            connectTimeoutMs: Int = ANDROID_AUDIO_CONNECT_TIMEOUT_MS,
            private val tcpFactory: PinnedAudioSocketFactory = PinnedAudioSocketFactory(
                pinnedAddresses = pinnedAddresses,
                defaultConnectTimeoutMs = connectTimeoutMs,
            ),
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
                val isIpLiteral = unbracketed.contains(':') ||
                    parseIpv4Literal(unbracketed) != null ||
                    parseIpv6Literal(unbracketed) != null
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

            override fun createSocket(): Socket = PinnedDeferredAudioSSLSocket(this, tcpFactory)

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

            private class PinnedDeferredAudioSSLSocket(
                private val owner: PinnedAudioSSLSocketFactory,
                private val tcpFactory: PinnedAudioSocketFactory,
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
                    active ?: throw IOException("Pinned Audio SSLSocket 尚未连接")

                override fun connect(endpoint: SocketAddress) {
                    connect(endpoint, 0)
                }

                override fun connect(endpoint: SocketAddress, timeout: Int) {
                    if (closedBeforeConnect) throw IOException("Socket 已关闭")
                    val port = (endpoint as? InetSocketAddress)?.port
                        ?: throw IOException("不支持的连接地址类型")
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
                override fun getOutputStream(): OutputStream = requireActive().outputStream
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

        private val SAFE_AUDIO_TEMP_EXTENSIONS = setOf(
            "mp3", "wav", "m4a", "aac", "ogg", "opus", "flac", "webm", "3gp", "amr", "mid", "midi",
        )

        private fun extractSafeAudioTempExtension(rawPath: String?): String {
            if (rawPath.isNullOrEmpty()) return ".audio"
            val lastSegment = rawPath.substringAfterLast('/')
            val dotIdx = lastSegment.lastIndexOf('.')
            if (dotIdx <= 0 || dotIdx >= lastSegment.lastIndex) return ".audio"
            val ext = lastSegment.substring(dotIdx + 1).lowercase(Locale.ROOT)
            return if (ext in SAFE_AUDIO_TEMP_EXTENSIONS) ".$ext" else ".audio"
        }

        internal fun buildPinnedAudioHttpHostHeader(target: ValidatedRemoteAudioTarget): String {
            val defaultPort = if (target.scheme == "https") 443 else 80
            return if (target.port != -1 && target.port != defaultPort) {
                "${target.host}:${target.port}"
            } else {
                target.host
            }
        }

        internal fun openPinnedAudioHttpConnection(
            target: ValidatedRemoteAudioTarget,
            pinnedAddr: InetAddress = target.resolvedAddresses.first(),
            connectTimeoutMs: Int = ANDROID_AUDIO_CONNECT_TIMEOUT_MS,
        ): HttpURLConnection {
            if (target.scheme == "https") {
                val conn = URL(target.url).openConnection(Proxy.NO_PROXY) as HttpsURLConnection
                conn.sslSocketFactory = PinnedAudioSSLSocketFactory(
                    delegate = conn.sslSocketFactory,
                    expectedHost = target.normalizedHost,
                    pinnedAddresses = target.resolvedAddresses,
                    connectTimeoutMs = connectTimeoutMs,
                )
                conn.hostnameVerifier = HttpsURLConnection.getDefaultHostnameVerifier()
                return conn
            }
            val rawIp = (pinnedAddr.hostAddress ?: "").substringBefore('%')
            val literalHost = if (pinnedAddr.address.size == 16) "[$rawIp]" else rawIp
            val requestPath = target.uri.rawPath?.takeIf { it.isNotEmpty() } ?: "/"
            val requestFile = if (target.uri.rawQuery != null) "$requestPath?${target.uri.rawQuery}" else requestPath
            val pinnedUrl = URL("http", literalHost, target.uri.port, requestFile)
            val hostHeader = buildPinnedAudioHttpHostHeader(target)
            return (pinnedUrl.openConnection(Proxy.NO_PROXY) as HttpURLConnection).apply {
                setRequestProperty("Host", hostHeader)
            }
        }

        internal fun downloadSafeRemoteAndroidAudio(
            rawUrl: String?,
            cacheDir: File,
            hostResolver: ((String) -> Array<InetAddress>)? = InetAddress::getAllByName,
            maxRedirects: Int = ANDROID_AUDIO_MAX_REDIRECTS,
            maxBytes: Long = ANDROID_AUDIO_MAX_DOWNLOAD_BYTES,
            connectTimeoutMs: Int = ANDROID_AUDIO_CONNECT_TIMEOUT_MS,
            readTimeoutMs: Int = ANDROID_AUDIO_READ_TIMEOUT_MS,
            isCancelled: () -> Boolean = { false },
            onConnectionChanged: (HttpURLConnection?) -> Unit = {},
            connectionOpener: ((ValidatedRemoteAudioTarget, InetAddress, Int) -> HttpURLConnection)? = null,
        ): PrefetchedAudioResult {
            if (maxBytes <= 0L) {
                return PrefetchedAudioResult(file = null, error = "无效的音频下载大小上限")
            }
            if (isCancelled()) {
                return PrefetchedAudioResult(file = null, error = "已取消", cancelled = true)
            }
            val prefetchDir = resolveSafeSubdirectory(
                cacheDir,
                ANDROID_AUDIO_PREFETCH_DIR_NAME,
                createIfMissing = true,
            ) ?: return PrefetchedAudioResult(file = null, error = "音频预拉取缓存目录不安全")

            val effectiveMaxRedirects = maxRedirects.coerceAtLeast(0)
            val limitMiB = maxOf(1L, maxBytes / (1024L * 1024L))
            val tooLargeMsg = "音频文件过大（上限 $limitMiB MiB）"
            var currentUrl = rawUrl

            for (hop in 0..effectiveMaxRedirects) {
                if (isCancelled()) {
                    return PrefetchedAudioResult(file = null, error = "已取消", cancelled = true)
                }
                val target = validateRemoteAudioTarget(currentUrl, hostResolver)
                    ?: return PrefetchedAudioResult(file = null, error = "不允许的音频源")

                val candidateAddrs = if (connectionOpener != null || target.scheme == "https") {
                    listOf(target.resolvedAddresses.first())
                } else {
                    target.resolvedAddresses
                }

                var activeConn: HttpURLConnection? = null
                var statusCode = -1
                var lastConnectError: Throwable? = null
                for (addr in candidateAddrs) {
                    if (isCancelled()) {
                        return PrefetchedAudioResult(file = null, error = "已取消", cancelled = true)
                    }
                    val conn = try {
                        val opened = if (connectionOpener != null) {
                            connectionOpener(target, addr, connectTimeoutMs)
                        } else {
                            openPinnedAudioHttpConnection(target, addr, connectTimeoutMs)
                        }
                        opened.apply {
                            instanceFollowRedirects = false
                            useCaches = false
                            connectTimeout = connectTimeoutMs
                            readTimeout = readTimeoutMs
                            requestMethod = "GET"
                            setRequestProperty("Accept-Encoding", "identity")
                            setRequestProperty("User-Agent", "GrassBag-Android/1.0")
                        }
                    } catch (t: Throwable) {
                        lastConnectError = t
                        continue
                    }
                    onConnectionChanged(conn)
                    if (isCancelled()) {
                        runCatching { conn.disconnect() }
                        onConnectionChanged(null)
                        return PrefetchedAudioResult(file = null, error = "已取消", cancelled = true)
                    }
                    try {
                        statusCode = conn.responseCode
                        activeConn = conn
                        break
                    } catch (t: Throwable) {
                        runCatching { conn.disconnect() }
                        onConnectionChanged(null)
                        if (isCancelled()) {
                            return PrefetchedAudioResult(file = null, error = "已取消", cancelled = true)
                        }
                        lastConnectError = t
                    }
                }

                val conn = activeConn ?: return PrefetchedAudioResult(
                    file = null,
                    error = lastConnectError?.message ?: "音频下载连接失败",
                )

                if (statusCode in listOf(301, 302, 303, 307, 308)) {
                    val rawLocation = conn.getHeaderField("Location")
                    runCatching { conn.disconnect() }
                    onConnectionChanged(null)
                    if (hop >= effectiveMaxRedirects) {
                        return PrefetchedAudioResult(file = null, error = "音频重定向次数超过上限")
                    }
                    if (rawLocation == null || containsControlChar(rawLocation)) {
                        return PrefetchedAudioResult(file = null, error = "音频重定向缺少合法 Location")
                    }
                    val locTrimmed = rawLocation.trim()
                    if (locTrimmed.isEmpty() || locTrimmed.any { it.isWhitespace() || it == '\\' }) {
                        return PrefetchedAudioResult(file = null, error = "音频重定向地址非法")
                    }
                    val nextUri = runCatching { target.uri.resolve(URI(locTrimmed)) }.getOrNull()
                        ?: return PrefetchedAudioResult(file = null, error = "音频重定向地址非法")
                    currentUrl = nextUri.toASCIIString()
                    continue
                }

                if (statusCode !in 200..299) {
                    runCatching { conn.disconnect() }
                    onConnectionChanged(null)
                    return PrefetchedAudioResult(file = null, error = "音频下载失败（HTTP $statusCode）")
                }

                val contentLength = conn.contentLengthLong
                if (contentLength > maxBytes) {
                    runCatching { conn.disconnect() }
                    onConnectionChanged(null)
                    return PrefetchedAudioResult(file = null, error = tooLargeMsg)
                }

                val ext = extractSafeAudioTempExtension(target.uri.rawPath)
                val tmpPath = runCatching {
                    Files.createTempFile(prefetchDir.toPath(), "gb-audio-", ext)
                }.getOrNull() ?: run {
                    runCatching { conn.disconnect() }
                    onConnectionChanged(null)
                    return PrefetchedAudioResult(file = null, error = "无法创建音频临时文件")
                }
                val tmpFile = tmpPath.toFile()

                var totalBytes = 0L
                var keepFile = false
                try {
                    if (isCancelled()) {
                        runCatching { conn.disconnect() }
                        return PrefetchedAudioResult(file = null, error = "已取消", cancelled = true)
                    }
                    conn.inputStream.use { input ->
                        FileOutputStream(tmpFile).use { out ->
                            val buf = ByteArray(16 * 1024)
                            while (true) {
                                if (isCancelled()) {
                                    runCatching { conn.disconnect() }
                                    return PrefetchedAudioResult(file = null, error = "已取消", cancelled = true)
                                }
                                val n = input.read(buf)
                                if (n < 0) break
                                if (n == 0) continue
                                totalBytes += n
                                if (totalBytes > maxBytes) {
                                    runCatching { conn.disconnect() }
                                    return PrefetchedAudioResult(file = null, error = tooLargeMsg)
                                }
                                out.write(buf, 0, n)
                            }
                            out.flush()
                        }
                    }
                    if (isCancelled()) {
                        return PrefetchedAudioResult(file = null, error = "已取消", cancelled = true)
                    }
                    if (totalBytes <= 0L) {
                        return PrefetchedAudioResult(file = null, error = "音频内容为空")
                    }
                    keepFile = true
                    return PrefetchedAudioResult(
                        file = tmpFile,
                        finalUrl = target.url,
                        bytes = totalBytes,
                    )
                } catch (t: Throwable) {
                    if (isCancelled()) {
                        return PrefetchedAudioResult(file = null, error = "已取消", cancelled = true)
                    }
                    return PrefetchedAudioResult(file = null, error = t.message ?: "音频下载失败")
                } finally {
                    runCatching { conn.disconnect() }
                    onConnectionChanged(null)
                    if (!keepFile) {
                        runCatching { Files.deleteIfExists(tmpPath) }
                    }
                }
            }

            return PrefetchedAudioResult(file = null, error = "音频重定向次数超过上限")
        }

        internal fun validateAndroidAudioSource(
            rawSource: String?,
            allowedLocalRoots: List<File>,
            hostResolver: ((String) -> Array<InetAddress>)? = InetAddress::getAllByName,
        ): ValidatedAudioSource? {
            if (rawSource == null || containsControlChar(rawSource)) return null
            val trimmed = rawSource.trim()
            if (trimmed.isEmpty()) return null

            val lower = trimmed.lowercase(Locale.ROOT)
            if (lower.startsWith("http://") || lower.startsWith("https://")) {
                val target = validateRemoteAudioTarget(trimmed, hostResolver) ?: return null
                return ValidatedAudioSource(dataSource = target.url, isRemote = true)
            }

            val localPath: String = when {
                trimmed.startsWith("/") -> trimmed
                lower.startsWith("file:") -> {
                    val uri = runCatching { URI(trimmed) }.getOrNull() ?: return null
                    if (uri.scheme?.lowercase(Locale.ROOT) != "file") return null
                    if (!uri.rawAuthority.isNullOrEmpty()) return null
                    if (uri.rawQuery != null || uri.rawFragment != null) return null
                    val decodedPath = uri.path ?: return null
                    if (decodedPath.isEmpty() || !decodedPath.startsWith("/")) return null
                    if (containsControlChar(decodedPath)) return null
                    decodedPath
                }
                else -> return null
            }

            if (allowedLocalRoots.isEmpty()) return null
            if (localPath.split('/', '\\').any { it == ".." }) return null

            val canonicalTarget = runCatching { File(localPath).canonicalFile }.getOrNull() ?: return null
            if (canonicalTarget.isDirectory) return null

            for (root in allowedLocalRoots) {
                val canonicalRoot = runCatching { root.canonicalFile }.getOrNull() ?: continue
                val rootPath = canonicalRoot.path
                val prefix = if (rootPath.endsWith(File.separator)) rootPath else rootPath + File.separator
                if (canonicalTarget.path.startsWith(prefix)) {
                    return ValidatedAudioSource(dataSource = canonicalTarget.path, isRemote = false)
                }
            }
            return null
        }

        internal fun readBoundedText(stream: InputStream?, maxBytes: Int = 65536): String {
            if (stream == null || maxBytes <= 0) return ""
            return runCatching {
                stream.use { ins ->
                    val out = ByteArrayOutputStream()
                    val buf = ByteArray(4096)
                    var total = 0
                    while (total < maxBytes) {
                        val want = minOf(buf.size, maxBytes - total)
                        val n = ins.read(buf, 0, want)
                        if (n <= 0) break
                        out.write(buf, 0, n)
                        total += n
                    }
                    out.toString(Charsets.UTF_8.name())
                }
            }.getOrDefault("")
        }

        internal fun readBoundedSseEventText(
            input: InputStream,
            maxBytes: Int = 24 * 1024,
            chunkSize: Int = 4096,
        ): String {
            if (maxBytes <= 0) return ""
            val safeChunk = chunkSize.coerceIn(1, maxBytes)
            val out = ByteArrayOutputStream()
            val buf = ByteArray(safeChunk)
            var totalRead = 0
            var b0: Byte = 0
            var b1: Byte = 0
            var b2: Byte = 0
            var count = 0
            var sawEventBoundary = false
            while (totalRead < maxBytes && !sawEventBoundary) {
                val want = minOf(buf.size, maxBytes - totalRead)
                val n = runCatching { input.read(buf, 0, want) }.getOrDefault(-1)
                if (n <= 0) break
                var writeLen = n
                for (i in 0 until n) {
                    val cur = buf[i]
                    if (count >= 1 && b2 == '\n'.code.toByte() && cur == '\n'.code.toByte()) {
                        sawEventBoundary = true
                        writeLen = i + 1
                        break
                    }
                    if (count >= 3 &&
                        b0 == '\r'.code.toByte() &&
                        b1 == '\n'.code.toByte() &&
                        b2 == '\r'.code.toByte() &&
                        cur == '\n'.code.toByte()
                    ) {
                        sawEventBoundary = true
                        writeLen = i + 1
                        break
                    }
                    b0 = b1
                    b1 = b2
                    b2 = cur
                    if (count < 3) count++
                }
                out.write(buf, 0, writeLen)
                totalRead += writeLen
            }
            return out.toString(Charsets.UTF_8.name())
        }

        internal fun probeLanDshHost(baseUrl: String): LanDshProbeMeta {
            var isDsh = false
            var dshVersion: String? = null
            var hasGbridge = false
            var requiresAuth = false
            var surface: String? = null

            // 1) Public unauthenticated stock DSH & Desktop LAN Bridge SSE endpoint `/plugins/events`
            runCatching {
                val conn = (URL("$baseUrl/plugins/events").openConnection(Proxy.NO_PROXY) as HttpURLConnection).apply {
                    instanceFollowRedirects = false
                    requestMethod = "GET"
                    connectTimeout = 350
                    readTimeout = 450
                    setRequestProperty("Accept", "text/event-stream")
                }
                try {
                    val code = conn.responseCode
                    val ct = conn.contentType?.lowercase() ?: ""
                    if (code == 200 && ct.contains("event-stream")) {
                        isDsh = true
                        val text = conn.inputStream.use { ins -> readBoundedSseEventText(ins, 24 * 1024) }
                        if (text.isNotEmpty()) {
                            val relMatch = Regex("\"release\"\\s*:\\s*\\{[^}]*\"version\"\\s*:\\s*\"([^\"]+)\"").find(text)
                                ?: Regex("\"dshVersion\"\\s*:\\s*\"([^\"]+)\"").find(text)
                                ?: Regex("\"version\"\\s*:\\s*\"([^\"]+)\"").find(text)
                            if (relMatch != null) dshVersion = relMatch.groupValues[1]
                            val surfMatch = Regex("\"surface\"\\s*:\\s*\"([^\"]+)\"").find(text)
                            if (surfMatch != null) surface = surfMatch.groupValues[1]
                            if (text.contains("\"hasGbridge\":true")) hasGbridge = true
                        }
                    }
                } finally {
                    conn.disconnect()
                }
            }

            // 2) Check `/gbridge/v1/capabilities` status
            runCatching {
                val conn = (URL("$baseUrl/gbridge/v1/capabilities").openConnection(Proxy.NO_PROXY) as HttpURLConnection).apply {
                    instanceFollowRedirects = false
                    requestMethod = "GET"
                    connectTimeout = 300
                    readTimeout = 350
                    setRequestProperty("Accept", "application/json")
                }
                try {
                    val code = conn.responseCode
                    val ct = conn.contentType?.lowercase() ?: ""
                    if (code == 200 && ct.contains("application/json")) {
                        isDsh = true
                        hasGbridge = true
                        val body = readBoundedText(conn.inputStream, 65536)
                        if (dshVersion == null) {
                            val m = Regex("\"dshVersion\"\\s*:\\s*\"([^\"]+)\"").find(body)
                            if (m != null) dshVersion = m.groupValues[1]
                        }
                    } else if (code == 401 || code == 403) {
                        requiresAuth = true
                        val body = readBoundedText(conn.errorStream, 65536)
                        if (body.contains("gbridge/")) {
                            isDsh = true
                            hasGbridge = true
                        }
                    }
                } finally {
                    conn.disconnect()
                }
            }

            if (isDsh && !hasGbridge && !requiresAuth) {
                // Probe stock DSH `/api/session/list` (not `HEAD /` which returns 200 SPA shell!)
                // so `requiresAuth` accurately tells the UI whether a one-time token/cookie is needed.
                runCatching {
                    val conn = (URL("$baseUrl/api/session/list").openConnection(Proxy.NO_PROXY) as HttpURLConnection).apply {
                        instanceFollowRedirects = false
                        requestMethod = "POST"
                        doOutput = true
                        connectTimeout = 300
                        readTimeout = 350
                        setRequestProperty("Content-Type", "application/json")
                        setRequestProperty("Accept", "application/json")
                    }
                    try {
                        conn.outputStream.use { os ->
                            os.write("{\"type\":\"client-request\",\"rpcId\":\"scan\",\"method\":\"session/list\",\"payload\":{\"args\":{}}}".toByteArray(Charsets.UTF_8))
                        }
                        if (conn.responseCode == 401) {
                            requiresAuth = true
                        }
                    } finally {
                        conn.disconnect()
                    }
                }
            }

            return LanDshProbeMeta(
                isDsh = isDsh,
                dshVersion = dshVersion,
                hasGbridge = hasGbridge,
                requiresAuth = requiresAuth,
                surface = surface,
            )
        }

        internal fun normalizeUpgradeAbVersion(raw: String?): String? =
            raw?.trim()?.takeIf { it.isNotEmpty() }

        /**
         * Validates an auth browser URL for `auth.openWebBrowser`, strictly allowing
         * only `http://` and `https://` URLs with non-empty hosts (rejecting `javascript:`,
         * `file:`, `data:`, `content:`, `intent:`, control chars, and whitespace).
         */
        internal fun validateAuthBrowserUrl(raw: String?): String? =
            validateExternalOpenUrl(raw)

        internal const val EXTRA_CUSTOM_TABS_SESSION = "android.support.customtabs.extra.SESSION"
        internal const val EXTRA_CUSTOM_TABS_TITLE_VISIBILITY =
            "android.support.customtabs.extra.TITLE_VISIBILITY"

        /**
         * Builds a Custom Tabs-capable `ACTION_VIEW` intent (zero third-party Gradle
         * dependency) so supporting Android browsers open as an in-app Custom Tab
         * while falling back cleanly to the system default browser.
         *
         * Keeps [launchInNewTask] `false` by default when launched from an Activity so
         * the Custom Tab shares GrassBag's foreground task and OEM background-process
         * restrictions do not freeze the local RFC 8252 loopback callback server.
         */
        internal fun buildAuthBrowserIntent(
            uri: android.net.Uri,
            launchInNewTask: Boolean = false,
        ): Intent {
            val extras = Bundle().apply {
                putBinder(EXTRA_CUSTOM_TABS_SESSION, null)
                putInt(EXTRA_CUSTOM_TABS_TITLE_VISIBILITY, 1)
            }
            return Intent(Intent.ACTION_VIEW, uri).apply {
                putExtras(extras)
                if (launchInNewTask) {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
            }
        }

        /**
         * Validates an external URL for `device.openUrl`, aligned with Apple's
         * `gbValidateExternalOpenUrl` but strictly restricted to `http`/`https`.
         * Rejects null/blank inputs, control characters (including CR/LF/NUL/DEL/C1),
         * backslashes, internal whitespace, non-http(s) schemes, and empty/malformed hosts.
         */
        internal fun validateExternalOpenUrl(raw: String?): String? {
            if (raw == null) return null
            var i = 0
            while (i < raw.length) {
                val cp = raw.codePointAt(i)
                if (cp < 0x20 || cp == 0x7F || Character.getType(cp) == Character.CONTROL.toInt() || cp == '\\'.code) {
                    return null
                }
                i += Character.charCount(cp)
            }
            val trimmed = raw.trim { it == ' ' }
            if (trimmed.isEmpty()) return null
            if (trimmed.any { it.isWhitespace() || it == '\\' }) return null
            val uri = runCatching { URI(trimmed) }.getOrNull() ?: return null
            val scheme = uri.scheme?.lowercase(Locale.ROOT) ?: return null
            if (scheme != "http" && scheme != "https") return null
            val rawAuthority = uri.rawAuthority?.trim() ?: return null
            if (rawAuthority.isEmpty() || rawAuthority.contains('/') || rawAuthority.contains('\\')) return null
            val host = uri.host?.trim()
            if (host.isNullOrEmpty() || host.contains('/') || host.contains('\\')) return null
            if (host.any { it.isWhitespace() || Character.getType(it.code) == Character.CONTROL.toInt() }) return null
            return trimmed
        }

        internal fun sanitizeCacheFileName(raw: String?): String? {
            val clean = raw?.trim() ?: return null
            if (clean.isEmpty() || clean.length > 64) return null
            if (clean == "." || clean == ".." || clean.startsWith("..") || clean.contains("..")) return null
            if (!SAFE_CACHE_NAME_REGEX.matches(clean)) return null
            return clean
        }

        internal data class IncomingUriValidationResult(
            val allowed: Boolean,
            val reason: String? = null,
            val scheme: String? = null,
            val normalizedAuthority: String? = null,
            val resolvedFilePath: String? = null,
        )

        private val URI_SCHEME_REGEX = Regex("""^[a-z][a-z0-9+.-]*$""")
        private val SENSITIVE_SYSTEM_FILE_ROOTS = listOf(
            "/data",
            "/proc",
            "/sys",
            "/dev",
            "/etc",
            "/acct",
            "/system",
            "/system_ext",
            "/vendor",
            "/product",
            "/apex",
            "/oem",
            "/odm",
            "/config",
            "/d",
            "/debug_ramdisk",
            "/root",
            "/sbin",
            "/bin",
        )

        private fun percentDecodeStrict(input: String): String? {
            if (!input.contains('%')) return input
            val out = ByteArrayOutputStream(input.length)
            var i = 0
            while (i < input.length) {
                val ch = input[i]
                if (ch == '%') {
                    if (i + 2 >= input.length) return null
                    val hi = Character.digit(input[i + 1], 16)
                    val lo = Character.digit(input[i + 2], 16)
                    if (hi < 0 || lo < 0) return null
                    out.write((hi shl 4) or lo)
                    i += 3
                } else {
                    val bytes = ch.toString().toByteArray(Charsets.UTF_8)
                    out.write(bytes)
                    i++
                }
            }
            return out.toString(Charsets.UTF_8.name())
        }

        private fun normalizePosixPath(rawPath: String): String? {
            if (rawPath.isEmpty() || !rawPath.startsWith("/")) return null
            if (containsControlChar(rawPath) || rawPath.indexOf('\\') >= 0) return null
            val stack = ArrayList<String>()
            for (seg in rawPath.split('/')) {
                when (seg) {
                    "", "." -> continue
                    ".." -> if (stack.isNotEmpty()) stack.removeAt(stack.lastIndex)
                    else -> stack.add(seg)
                }
            }
            return if (stack.isEmpty()) "/" else "/${stack.joinToString("/")}"
        }

        private fun isSameOrChildPath(path: String, rootDir: String): Boolean {
            val cleanRoot = rootDir.trimEnd('/')
            if (cleanRoot.isEmpty()) return false
            return path == cleanRoot || path.startsWith("$cleanRoot/")
        }

        private fun isStrictChildPath(path: String, rootDir: String): Boolean {
            val cleanRoot = rootDir.trimEnd('/')
            if (cleanRoot.isEmpty()) return false
            return path.startsWith("$cleanRoot/") && path.length > cleanRoot.length + 1
        }

        internal fun resolveBestEffortRealPath(file: File, maxSymlinkHops: Int = 32): String? {
            val directReal = runCatching { file.toPath().toRealPath().normalize().toString() }.getOrNull()
            if (directReal != null) return directReal

            val initialNormalized = normalizePosixPath(file.absolutePath) ?: return null
            var queue = ArrayDeque<String>()
            for (seg in initialNormalized.split('/')) {
                if (seg.isNotEmpty()) queue.addLast(seg)
            }
            val resolved = ArrayList<String>()
            var hops = 0
            while (queue.isNotEmpty()) {
                val seg = queue.removeFirst()
                when (seg) {
                    "." -> continue
                    ".." -> {
                        if (resolved.isNotEmpty()) resolved.removeAt(resolved.lastIndex)
                        continue
                    }
                }
                val candidatePathStr = if (resolved.isEmpty()) "/$seg" else "/${resolved.joinToString("/")}/$seg"
                val candidatePath = runCatching { File(candidatePathStr).toPath() }.getOrNull() ?: return null
                val isLink = runCatching { Files.isSymbolicLink(candidatePath) }.getOrDefault(false)
                if (isLink) {
                    hops++
                    if (hops > maxSymlinkHops) return null
                    val target = runCatching { Files.readSymbolicLink(candidatePath) }.getOrNull() ?: return null
                    val targetStr = target.toString()
                    val newQueue = ArrayDeque<String>()
                    if (target.isAbsolute || targetStr.startsWith("/")) {
                        resolved.clear()
                    }
                    for (tSeg in targetStr.split('/')) {
                        if (tSeg.isNotEmpty()) newQueue.addLast(tSeg)
                    }
                    while (queue.isNotEmpty()) {
                        newQueue.addLast(queue.removeFirst())
                    }
                    queue = newQueue
                } else {
                    resolved.add(seg)
                }
            }
            return if (resolved.isEmpty()) "/" else "/${resolved.joinToString("/")}"
        }

        internal fun isSensitiveSystemFilePath(rawPath: String?): Boolean {
            if (rawPath.isNullOrBlank()) return true
            val norm = normalizePosixPath(rawPath) ?: return true
            val lower = norm.lowercase(Locale.ROOT)
            return SENSITIVE_SYSTEM_FILE_ROOTS.any { root -> isSameOrChildPath(lower, root) }
        }

        private fun matchesAppPrivatePathLiteral(
            normalizedPath: String,
            pkgLower: String,
            privateRootPaths: List<String>,
        ): Boolean {
            val pathLower = normalizedPath.lowercase(Locale.ROOT)
            for (root in privateRootPaths) {
                if (isSameOrChildPath(normalizedPath, root) ||
                    isSameOrChildPath(pathLower, root.lowercase(Locale.ROOT))
                ) {
                    return true
                }
            }
            if (pkgLower.isNotEmpty()) {
                val escapedPkg = Regex.escape(pkgLower)
                if (isSameOrChildPath(pathLower, "/data/data/$pkgLower")) return true
                if (Regex("""^/data/user(?:_de)?/[0-9]+/$escapedPkg(?:/.*)?$""").matches(pathLower)) return true
                if (Regex("""^/mnt/expand/[^/]+/user(?:_de)?/[0-9]+/$escapedPkg(?:/.*)?$""").matches(pathLower)) return true
                if (Regex("""^/(?:sdcard|storage/emulated/[0-9]+|storage/[^/]+)/android/(?:data|obb)/$escapedPkg(?:/.*)?$""").matches(pathLower)) {
                    return true
                }
            }
            return false
        }

        /**
         * Pure check for whether a filesystem path (or its symlink-resolved real path)
         * points into this application's private storage directories.
         */
        internal fun isAppPrivateFilePath(
            rawPath: String?,
            packageName: String,
            appPrivateDirs: List<File> = emptyList(),
        ): Boolean {
            if (rawPath.isNullOrBlank()) return true
            if (containsControlChar(rawPath) || rawPath.indexOf('\\') >= 0) return true
            val pkgLower = packageName.trim().lowercase(Locale.ROOT)
            val normRaw = normalizePosixPath(rawPath) ?: return true

            val privateRoots = LinkedHashSet<String>()
            for (dir in appPrivateDirs) {
                normalizePosixPath(dir.absolutePath)?.let { privateRoots.add(it) }
                resolveBestEffortRealPath(dir)?.let { privateRoots.add(it) }
            }
            val privateRootList = privateRoots.toList()
            if (matchesAppPrivatePathLiteral(normRaw, pkgLower, privateRootList)) return true

            val resolved = resolveBestEffortRealPath(File(normRaw)) ?: return true
            return matchesAppPrivatePathLiteral(resolved, pkgLower, privateRootList)
        }

        private fun parseAndValidateContentAuthority(
            rawAuthority: String?,
            encodedAuthority: String?,
            packageName: String,
            ownAuthorities: Set<String>,
            allowOwnDocumentsProvider: Boolean,
        ): IncomingUriValidationResult {
            val pkg = packageName.trim().lowercase(Locale.ROOT)
            if (pkg.isEmpty()) {
                return IncomingUriValidationResult(allowed = false, reason = "missing_package_name", scheme = "content")
            }

            val candidates = LinkedHashSet<String>()
            if (!encodedAuthority.isNullOrEmpty()) {
                if (containsControlChar(encodedAuthority)) {
                    return IncomingUriValidationResult(allowed = false, reason = "malformed_authority", scheme = "content")
                }
                val decoded = percentDecodeStrict(encodedAuthority)
                    ?: return IncomingUriValidationResult(allowed = false, reason = "malformed_authority", scheme = "content")
                candidates.add(decoded)
            }
            if (!rawAuthority.isNullOrEmpty()) {
                candidates.add(rawAuthority)
            }
            if (candidates.isEmpty()) {
                return IncomingUriValidationResult(allowed = false, reason = "empty_authority", scheme = "content")
            }

            val normalizedOwnAuthorities = ownAuthorities
                .flatMap { it.split(';') }
                .map { it.trim().trimEnd('.').lowercase(Locale.ROOT) }
                .filter { it.isNotEmpty() }
                .toSet()

            var lastNormalizedAuth: String? = null
            for (candidate in candidates) {
                if (candidate.isBlank() ||
                    containsControlChar(candidate) ||
                    candidate.any { it.isWhitespace() || it == '/' || it == '\\' || it == '?' || it == '#' }
                ) {
                    return IncomingUriValidationResult(allowed = false, reason = "malformed_authority", scheme = "content")
                }
                val firstAt = candidate.indexOf('@')
                val lastAt = candidate.lastIndexOf('@')
                if (firstAt != lastAt) {
                    return IncomingUriValidationResult(allowed = false, reason = "malformed_authority_userinfo", scheme = "content")
                }
                val hadUserIdPrefix = firstAt >= 0
                val hostPart = if (hadUserIdPrefix) {
                    val userIdPart = candidate.substring(0, firstAt)
                    if (userIdPart.isEmpty() || !userIdPart.all { it in '0'..'9' }) {
                        return IncomingUriValidationResult(allowed = false, reason = "malformed_authority_userinfo", scheme = "content")
                    }
                    candidate.substring(firstAt + 1)
                } else {
                    candidate
                }
                if (hostPart.isEmpty() || hostPart.contains(':')) {
                    return IncomingUriValidationResult(allowed = false, reason = "malformed_authority", scheme = "content")
                }
                val normalizedAuth = hostPart.trimEnd('.').lowercase(Locale.ROOT)
                if (normalizedAuth.isEmpty()) {
                    return IncomingUriValidationResult(allowed = false, reason = "empty_authority", scheme = "content")
                }
                val isOwn = normalizedAuth == pkg ||
                    normalizedAuth.startsWith("$pkg.") ||
                    normalizedAuth in normalizedOwnAuthorities
                if (isOwn) {
                    if (allowOwnDocumentsProvider && !hadUserIdPrefix && normalizedAuth == "$pkg.documents") {
                        lastNormalizedAuth = normalizedAuth
                        continue
                    }
                    return IncomingUriValidationResult(
                        allowed = false,
                        reason = "blocked_own_app_provider",
                        scheme = "content",
                        normalizedAuthority = normalizedAuth,
                    )
                }
                lastNormalizedAuth = normalizedAuth
            }

            return IncomingUriValidationResult(
                allowed = true,
                scheme = "content",
                normalizedAuthority = lastNormalizedAuth,
            )
        }

        private fun validateIncomingFilePath(
            rawPath: String?,
            encodedPath: String?,
            authority: String?,
            encodedAuthority: String?,
            hasQuery: Boolean,
            hasFragment: Boolean,
            packageName: String,
            appPrivateDirs: List<File>,
            allowedPublicFileRoots: List<File>,
        ): IncomingUriValidationResult {
            val pkg = packageName.trim().lowercase(Locale.ROOT)
            if (pkg.isEmpty()) {
                return IncomingUriValidationResult(allowed = false, reason = "missing_package_name", scheme = "file")
            }
            if (!authority.isNullOrEmpty() || !encodedAuthority.isNullOrEmpty()) {
                return IncomingUriValidationResult(allowed = false, reason = "non_empty_file_authority", scheme = "file")
            }
            if (hasQuery || hasFragment) {
                return IncomingUriValidationResult(allowed = false, reason = "file_query_or_fragment_blocked", scheme = "file")
            }

            val pathCandidates = LinkedHashSet<String>()
            if (!encodedPath.isNullOrEmpty()) {
                if (containsControlChar(encodedPath) || encodedPath.indexOf('\\') >= 0) {
                    return IncomingUriValidationResult(allowed = false, reason = "malformed_file_path", scheme = "file")
                }
                if (encodedPath.split('/').any { it == ".." }) {
                    return IncomingUriValidationResult(allowed = false, reason = "path_traversal", scheme = "file")
                }
                val decoded = percentDecodeStrict(encodedPath)
                    ?: return IncomingUriValidationResult(allowed = false, reason = "malformed_file_path", scheme = "file")
                pathCandidates.add(decoded)
            }
            if (!rawPath.isNullOrEmpty()) {
                pathCandidates.add(rawPath)
            }
            if (pathCandidates.isEmpty()) {
                return IncomingUriValidationResult(allowed = false, reason = "empty_file_path", scheme = "file")
            }

            val normalizedPublicRoots = LinkedHashSet<String>()
            for (root in allowedPublicFileRoots) {
                normalizePosixPath(root.absolutePath)?.let { normalizedPublicRoots.add(it) }
                resolveBestEffortRealPath(root)?.let { normalizedPublicRoots.add(it) }
            }

            var finalResolvedPath: String? = null
            for (candidatePath in pathCandidates) {
                if (!candidatePath.startsWith("/") ||
                    containsControlChar(candidatePath) ||
                    candidatePath.indexOf('\\') >= 0
                ) {
                    return IncomingUriValidationResult(allowed = false, reason = "malformed_file_path", scheme = "file")
                }
                if (candidatePath.split('/').any { it == ".." }) {
                    return IncomingUriValidationResult(allowed = false, reason = "path_traversal", scheme = "file")
                }
                val normPath = normalizePosixPath(candidatePath)
                    ?: return IncomingUriValidationResult(allowed = false, reason = "malformed_file_path", scheme = "file")
                if (normPath == "/") {
                    return IncomingUriValidationResult(allowed = false, reason = "directory_path_blocked", scheme = "file")
                }

                val candidateFile = File(normPath)
                if (isSymbolicLinkNoFollow(candidateFile)) {
                    return IncomingUriValidationResult(allowed = false, reason = "symlink_file_blocked", scheme = "file")
                }

                val resolved = resolveBestEffortRealPath(candidateFile)
                    ?: return IncomingUriValidationResult(allowed = false, reason = "path_resolution_failed", scheme = "file")
                if (isSymbolicLinkNoFollow(File(resolved))) {
                    return IncomingUriValidationResult(allowed = false, reason = "symlink_file_blocked", scheme = "file")
                }

                if (isAppPrivateFilePath(normPath, pkg, appPrivateDirs) ||
                    isAppPrivateFilePath(resolved, pkg, appPrivateDirs)
                ) {
                    return IncomingUriValidationResult(
                        allowed = false,
                        reason = "blocked_app_private_path",
                        scheme = "file",
                        resolvedFilePath = resolved,
                    )
                }

                if (isSensitiveSystemFilePath(normPath) || isSensitiveSystemFilePath(resolved)) {
                    return IncomingUriValidationResult(
                        allowed = false,
                        reason = "blocked_sensitive_system_path",
                        scheme = "file",
                        resolvedFilePath = resolved,
                    )
                }

                if (isDirectoryNoFollow(candidateFile) || isDirectoryNoFollow(File(resolved))) {
                    return IncomingUriValidationResult(
                        allowed = false,
                        reason = "directory_path_blocked",
                        scheme = "file",
                        resolvedFilePath = resolved,
                    )
                }

                if (normalizedPublicRoots.isNotEmpty()) {
                    val insidePublic = normalizedPublicRoots.any { root ->
                        isStrictChildPath(resolved, root)
                    }
                    if (!insidePublic) {
                        return IncomingUriValidationResult(
                            allowed = false,
                            reason = "outside_public_storage",
                            scheme = "file",
                            resolvedFilePath = resolved,
                        )
                    }
                }
                finalResolvedPath = resolved
            }

            return IncomingUriValidationResult(
                allowed = true,
                scheme = "file",
                resolvedFilePath = finalResolvedPath,
            )
        }

        internal fun validateIncomingUriComponents(
            scheme: String?,
            authority: String?,
            encodedAuthority: String? = authority,
            path: String?,
            encodedPath: String? = path,
            hasQuery: Boolean = false,
            hasFragment: Boolean = false,
            packageName: String,
            ownAuthorities: Set<String> = emptySet(),
            appPrivateDirs: List<File> = emptyList(),
            allowedPublicFileRoots: List<File> = emptyList(),
            allowOwnDocumentsProvider: Boolean = false,
        ): IncomingUriValidationResult {
            val cleanScheme = scheme?.trim()?.lowercase(Locale.ROOT).orEmpty()
            if (cleanScheme.isEmpty() || !URI_SCHEME_REGEX.matches(cleanScheme)) {
                return IncomingUriValidationResult(allowed = false, reason = "invalid_scheme")
            }
            return when (cleanScheme) {
                "content" -> parseAndValidateContentAuthority(
                    rawAuthority = authority,
                    encodedAuthority = encodedAuthority,
                    packageName = packageName,
                    ownAuthorities = ownAuthorities,
                    allowOwnDocumentsProvider = allowOwnDocumentsProvider,
                )
                "file" -> validateIncomingFilePath(
                    rawPath = path,
                    encodedPath = encodedPath,
                    authority = authority,
                    encodedAuthority = encodedAuthority,
                    hasQuery = hasQuery,
                    hasFragment = hasFragment,
                    packageName = packageName,
                    appPrivateDirs = appPrivateDirs,
                    allowedPublicFileRoots = allowedPublicFileRoots,
                )
                else -> IncomingUriValidationResult(
                    allowed = false,
                    reason = "unsupported_scheme:$cleanScheme",
                    scheme = cleanScheme,
                )
            }
        }

        /**
         * Pure URI security validator for external Intent/Share/Drop/Clipboard and readPickedUri defense-in-depth.
         * Blocks confused-deputy reads against this app's own ContentProviders (including `userId@` prefixes
         * and case variants), private filesystem paths, symlink escapes, path traversal, and sensitive OS paths.
         */
        internal fun validateIncomingContentUri(
            rawUri: String?,
            packageName: String,
            ownAuthorities: Set<String> = emptySet(),
            appPrivateDirs: List<File> = emptyList(),
            allowedPublicFileRoots: List<File> = emptyList(),
            allowOwnDocumentsProvider: Boolean = false,
        ): IncomingUriValidationResult {
            if (rawUri == null) {
                return IncomingUriValidationResult(allowed = false, reason = "empty_uri")
            }
            if (containsControlChar(rawUri)) {
                return IncomingUriValidationResult(allowed = false, reason = "control_char_in_uri")
            }
            val trimmed = rawUri.trim()
            if (trimmed.isEmpty()) {
                return IncomingUriValidationResult(allowed = false, reason = "empty_uri")
            }
            val colonIdx = trimmed.indexOf(':')
            if (colonIdx <= 0) {
                return IncomingUriValidationResult(allowed = false, reason = "missing_scheme")
            }
            val scheme = trimmed.substring(0, colonIdx).lowercase(Locale.ROOT)
            if (!URI_SCHEME_REGEX.matches(scheme)) {
                return IncomingUriValidationResult(allowed = false, reason = "invalid_scheme")
            }
            if (scheme != "content" && scheme != "file") {
                return IncomingUriValidationResult(
                    allowed = false,
                    reason = "unsupported_scheme:$scheme",
                    scheme = scheme,
                )
            }

            val ssp = trimmed.substring(colonIdx + 1)
            val hasFragment = ssp.contains('#')
            val beforeFrag = ssp.substringBefore('#')
            val hasQuery = beforeFrag.contains('?')
            val beforeQuery = beforeFrag.substringBefore('?')

            val rawAuthority: String?
            val rawPath: String
            if (beforeQuery.startsWith("//")) {
                val afterSlashes = beforeQuery.substring(2)
                val slashIdx = afterSlashes.indexOf('/')
                if (slashIdx >= 0) {
                    rawAuthority = afterSlashes.substring(0, slashIdx)
                    rawPath = afterSlashes.substring(slashIdx)
                } else {
                    rawAuthority = afterSlashes
                    rawPath = ""
                }
            } else {
                if (scheme == "content") {
                    return IncomingUriValidationResult(
                        allowed = false,
                        reason = "missing_authority",
                        scheme = scheme,
                    )
                }
                rawAuthority = null
                rawPath = beforeQuery
            }

            return validateIncomingUriComponents(
                scheme = scheme,
                authority = rawAuthority,
                encodedAuthority = rawAuthority,
                path = null,
                encodedPath = rawPath,
                hasQuery = hasQuery,
                hasFragment = hasFragment,
                packageName = packageName,
                ownAuthorities = ownAuthorities,
                appPrivateDirs = appPrivateDirs,
                allowedPublicFileRoots = allowedPublicFileRoots,
                allowOwnDocumentsProvider = allowOwnDocumentsProvider,
            )
        }

        /**
         * Strict deep-link validator for scripting.fun import links.
         * Allows `scripting://...` or `http(s)://(scripting.fun|*.scripting.fun)/...import_scripts...`,
         * rejecting spoofed domains such as `scripting.fun.evil.com`, `evilscripting.fun`,
         * `evil-scripting.fun`, or non-http(s) schemes like `ftp://` and `javascript:`.
         */
        internal fun isTrustedScriptingImportDeepLink(
            scheme: String?,
            host: String?,
            path: String?,
        ): Boolean {
            if (scheme == null || containsControlChar(scheme)) return false
            val normalizedScheme = scheme.trim().lowercase(Locale.ROOT)
            if (normalizedScheme == "scripting") return true
            if (normalizedScheme != "https" && normalizedScheme != "http") return false

            if (host == null || containsControlChar(host)) return false
            val trimmedHost = host.trim()
            if (trimmedHost.isEmpty() ||
                trimmedHost.any { it.isWhitespace() || it == '/' || it == '\\' || it == '@' || it == ':' }
            ) {
                return false
            }
            val normalizedHost = trimmedHost.trimEnd('.').lowercase(Locale.ROOT)
            if (normalizedHost.isEmpty() || normalizedHost.startsWith(".") || normalizedHost.contains("..")) {
                return false
            }
            val hostTrusted = normalizedHost == "scripting.fun" ||
                (normalizedHost.endsWith(".scripting.fun") && normalizedHost.length > ".scripting.fun".length)
            if (!hostTrusted) return false

            if (path == null || containsControlChar(path)) return false
            return path.lowercase(Locale.ROOT).contains("import_scripts")
        }

        internal fun sanitizeSafeFileName(raw: String?, fallback: String): String {
            val src = raw ?: return fallback
            if (src.indexOf('\u0000') >= 0) return fallback
            val stripped = buildString(src.length) {
                for (ch in src) {
                    val c = ch.code
                    if (c < 0x20 || c == 0x7F) continue
                    append(ch)
                }
            }
            val cleaned = UNSAFE_FILE_CHARS_REGEX
                .replace(stripped, "_")
                .trim()
                .trimStart('.', '_')
                .trim()
            if (cleaned.isEmpty() || cleaned == "." || cleaned == ".." || cleaned.all { it == '.' || it == '_' }) {
                return fallback
            }
            return cleaned.take(128)
        }
        private const val REQ_PICK_FILE = 4101
        private const val REQ_CAMERA = 4102
        private const val REQ_RUNTIME_PERM = 4103
        private const val REQ_CAMERA_PERM = 4104
        private const val PREFS_PENDING_NOTIF_ACTIONS = "gb_pending_notif_actions"

        @Volatile
        private var activePluginRef: WeakReference<GrassBagBridgePlugin>? = null
        private val pendingNotificationActionQueue = ArrayList<Map<String, String>>()

        fun hasActiveUi(): Boolean {
            val live = activePluginRef?.get() ?: return false
            return !live.detached && live.eventSink != null
        }

        fun dispatchNotificationAction(
            ctx: Context,
            payload: Map<String, String>,
            onSettled: (() -> Unit)? = null
        ) {
            val live = activePluginRef?.get()
            if (live != null && !live.detached && live.eventSink != null) {
                // Deliver ONCE directly over live EventSink (do NOT leave a duplicate in the queue
                // that would re-fire after Dart's 180s dedupe window expires!).
                live.sendEvent("notification.action", payload)
                onSettled?.invoke()
                return
            }
            val hostId = payload["hostId"].orEmpty()
            val interactionId = payload["interactionId"].orEmpty()
            val decision = payload["decision"].orEmpty()
            if ((hostId.isEmpty() || hostId == "local") && interactionId.isNotEmpty() && decision.isNotEmpty()) {
                Thread({
                    val respondedOverUds = respondLocalUdsInteractionDirect(ctx, interactionId, decision)
                    if (!respondedOverUds) {
                        enqueuePersistedNotificationAction(ctx, payload)
                    }
                    onSettled?.invoke()
                }, "gb-notif-uds").start()
                return
            }
            enqueuePersistedNotificationAction(ctx, payload)
            onSettled?.invoke()
        }

        private fun respondLocalUdsInteractionDirect(
            ctx: Context,
            interactionId: String,
            decision: String
        ): Boolean {
            return runCatching {
                val appCtx = ctx.applicationContext
                val sockFile = File(appCtx.filesDir, "run/bridge.sock")
                if (!sockFile.exists()) return false
                var token = RuntimeController.peekBridgeToken().orEmpty()
                if (token.isEmpty()) {
                    val localTokensFile = File(appCtx.filesDir, "run/.local-tokens")
                    if (localTokensFile.isFile) {
                        val raw = runCatching { localTokensFile.readText(Charsets.UTF_8) }.getOrNull()
                        if (!raw.isNullOrBlank()) {
                            token = runCatching { JSONObject(raw).optString("bridge", "") }.getOrDefault("").trim()
                        }
                    }
                }
                if (token.isEmpty()) {
                    val packed = runCatching {
                        KeystoreVault.getInstance(appCtx).getSecret("local_runtime_tokens_v1")
                    }.getOrNull()
                    if (!packed.isNullOrBlank()) {
                        token = runCatching { JSONObject(packed).optString("bridge", "") }.getOrDefault("").trim()
                    }
                }
                val bodyBytes = JSONObject().put("decision", decision).toString().toByteArray(Charsets.UTF_8)
                val encodedId = Uri.encode(interactionId)
                val reqHeader = buildString {
                    append("POST /gbridge/v1/interactions/$encodedId/respond HTTP/1.1\r\n")
                    append("Host: localhost\r\n")
                    if (token.isNotEmpty()) append("Authorization: Bearer $token\r\n")
                    append("Content-Type: application/json\r\n")
                    append("Content-Length: ${bodyBytes.size}\r\n")
                    append("Connection: close\r\n\r\n")
                }.toByteArray(Charsets.UTF_8)
                android.net.LocalSocket().use { sock ->
                    sock.connect(
                        android.net.LocalSocketAddress(
                            sockFile.absolutePath,
                            android.net.LocalSocketAddress.Namespace.FILESYSTEM
                        )
                    )
                    sock.soTimeout = 4000
                    sock.outputStream.write(reqHeader)
                    sock.outputStream.write(bodyBytes)
                    sock.outputStream.flush()
                    val statusLine = sock.inputStream.bufferedReader(Charsets.UTF_8).readLine().orEmpty()
                    val code = statusLine.split(' ').getOrNull(1)?.toIntOrNull() ?: -1
                    code in 200..299
                }
            }.getOrDefault(false)
        }

        private fun enqueuePersistedNotificationAction(ctx: Context, payload: Map<String, String>) {
            synchronized(pendingNotificationActionQueue) {
                val merged = readPersistedActionsLocked(ctx)
                merged.add(payload)
                while (merged.size > 16) merged.removeAt(0)
                pendingNotificationActionQueue.clear()
                pendingNotificationActionQueue.addAll(merged)
                writePersistedActionsLocked(ctx, merged)
            }
        }

        private fun readPersistedActionsLocked(ctx: Context): ArrayList<Map<String, String>> {
            val out = ArrayList<Map<String, String>>()
            val seen = HashSet<String>()
            for (m in pendingNotificationActionQueue) {
                val key = "${m["hostId"]}:${m["interactionId"]}:${m["decision"]}"
                if (seen.add(key)) out.add(m)
            }
            runCatching {
                val prefs = ctx.getSharedPreferences(PREFS_PENDING_NOTIF_ACTIONS, Context.MODE_PRIVATE)
                val raw = prefs.getString("items", null)
                if (!raw.isNullOrEmpty()) {
                    val arr = JSONArray(raw)
                    for (i in 0 until arr.length()) {
                        val obj = arr.optJSONObject(i) ?: continue
                        val m = mapOf(
                            "interactionId" to obj.optString("interactionId", ""),
                            "decision" to obj.optString("decision", ""),
                            "hostId" to obj.optString("hostId", ""),
                            "sessionId" to obj.optString("sessionId", ""),
                        )
                        val key = "${m["hostId"]}:${m["interactionId"]}:${m["decision"]}"
                        if (m["interactionId"]?.isNotEmpty() == true && seen.add(key)) {
                            out.add(m)
                        }
                    }
                }
            }
            return out
        }

        private fun writePersistedActionsLocked(ctx: Context, list: List<Map<String, String>>) {
            runCatching {
                val prefs = ctx.getSharedPreferences(PREFS_PENDING_NOTIF_ACTIONS, Context.MODE_PRIVATE)
                if (list.isEmpty()) {
                    prefs.edit { remove("items") }
                } else {
                    val arr = JSONArray()
                    for (m in list) {
                        arr.put(JSONObject(m))
                    }
                    prefs.edit { putString("items", arr.toString()) }
                }
            }
        }

        fun drainQueuedNotificationActions(ctx: Context? = null): List<Map<String, String>> {
            synchronized(pendingNotificationActionQueue) {
                val resolvedCtx = ctx ?: activePluginRef?.get()?.activity?.applicationContext
                val copy = if (resolvedCtx != null) {
                    readPersistedActionsLocked(resolvedCtx)
                } else {
                    ArrayList(pendingNotificationActionQueue)
                }
                pendingNotificationActionQueue.clear()
                if (resolvedCtx != null) {
                    writePersistedActionsLocked(resolvedCtx, emptyList())
                }
                return copy
            }
        }
    }
}
