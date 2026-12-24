package dev.grassbag.grassbag

import android.app.ActivityManager
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.hardware.display.DisplayManager
import android.net.LocalServerSocket
import android.net.LocalSocket
import android.net.LocalSocketAddress
import android.net.Uri
import android.os.BatteryManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.os.Process
import android.os.StatFs
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager
import android.speech.tts.TextToSpeech
import android.view.Display
import android.webkit.MimeTypeMap
import android.widget.Toast
import androidx.core.content.FileProvider
import androidx.core.net.toUri
import org.json.JSONObject
import java.io.BufferedInputStream
import java.io.File
import java.util.Locale
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Private 0600 UDS daemon powering `droid-clip`, `droid-notify`, `droid-share`,
 * `droid-vibrate`, `droid-tts`, and `droid-info` from inside the Linux container.
 */
class DroidBridgeDaemon(
    private val context: Context,
    private val socketFile: File,
    val bearerToken: String
) {
    private val running = AtomicBoolean(false)
    private val lifecycleLock = Any()
    @Volatile
    private var pool: java.util.concurrent.ExecutorService = Executors.newCachedThreadPool()
    private val mainHandler = Handler(Looper.getMainLooper())
    @Volatile
    private var boundSocket: LocalSocket? = null
    @Volatile
    private var serverSocket: LocalServerSocket? = null
    private var tts: TextToSpeech? = null
    private var ttsReady: Boolean = false
    private var pendingTtsText: String? = null

    private fun resolveContainerHomeFile(rawPath: String): File? =
        resolveContainerHomeFile(File(context.filesDir, "volumes/home"), rawPath)

    private fun guessMimeType(file: File): String {
        val ext = file.extension.lowercase()
        if (ext.isNotEmpty()) {
            MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext)?.let { return it }
        }
        return when (ext) {
            "apk" -> "application/vnd.android.package-archive"
            "md", "markdown" -> "text/markdown"
            "json" -> "application/json"
            "txt", "log", "py", "js", "ts", "dart", "kt", "sh" -> "text/plain"
            else -> "application/octet-stream"
        }
    }

    fun start(): Boolean = synchronized(lifecycleLock) {
        if (running.get() && socketFile.exists()) return true
        if (running.get()) {
            runCatching { stop() }
        }
        var bindSocket: LocalSocket? = null
        return try {
            val exec = if (pool.isShutdown || pool.isTerminated) {
                Executors.newCachedThreadPool().also { pool = it }
            } else {
                pool
            }
            socketFile.parentFile?.mkdirs()
            if (socketFile.exists()) socketFile.delete()
            val sock = LocalSocket()
            bindSocket = sock
            sock.bind(LocalSocketAddress(socketFile.absolutePath, LocalSocketAddress.Namespace.FILESYSTEM))
            socketFile.setReadable(false, false)
            socketFile.setWritable(false, false)
            socketFile.setReadable(true, true)
            socketFile.setWritable(true, true)
            // Keep strong reference so GC cannot close bindSocket FD underneath serverSocket.
            val ss = LocalServerSocket(sock.fileDescriptor)
            boundSocket = sock
            serverSocket = ss
            running.set(true)
            exec.execute { acceptLoop(ss, exec) }
            true
        } catch (_: Throwable) {
            running.set(false)
            runCatching { serverSocket?.close() }
            runCatching { boundSocket?.close() }
            runCatching { bindSocket?.close() }
            boundSocket = null
            serverSocket = null
            runCatching { if (socketFile.exists()) socketFile.delete() }
            false
        }
    }

    fun stop() = synchronized(lifecycleLock) {
        if (!running.getAndSet(false)) return
        try { serverSocket?.close() } catch (_: Throwable) {}
        serverSocket = null
        try { boundSocket?.close() } catch (_: Throwable) {}
        boundSocket = null
        runCatching { pool.shutdownNow() }
        try {
            mainHandler.post {
                runCatching { tts?.shutdown() }
                tts = null
                ttsReady = false
                pendingTtsText = null
            }
        } catch (_: Throwable) {}
        try { if (socketFile.exists()) socketFile.delete() } catch (_: Throwable) {}
    }

    private fun acceptLoop(ss: LocalServerSocket, exec: java.util.concurrent.ExecutorService) {
        while (running.get() && serverSocket === ss) {
            try {
                val client = ss.accept() ?: break
                try {
                    exec.execute { handleClient(client) }
                } catch (_: Throwable) {
                    runCatching { client.close() }
                    if (!running.get() || exec.isShutdown) break
                }
            } catch (_: Throwable) {
                if (!running.get() || serverSocket !== ss) break
                runCatching { Thread.sleep(150) }
            }
        }
    }

    private fun handleClient(client: LocalSocket) {
        client.use { sock ->
            try {
                sock.soTimeout = 65_000
                val peerUid = runCatching { sock.peerCredentials.uid }.getOrDefault(-1)
                if (peerUid != Process.myUid()) {
                    PhoneControlDaemon.writeJson(sock.outputStream, 403, JSONObject().put("error", JSONObject().put("message", "forbidden_peer_uid")))
                    return
                }
                val req = PhoneControlDaemon.readHttpRequest(BufferedInputStream(sock.inputStream)) ?: return
                val out = sock.outputStream
                if (!PhoneControlDaemon.constantTimeEquals(req.headers["authorization"] ?: "", "Bearer $bearerToken")) {
                    PhoneControlDaemon.writeJson(out, 401, JSONObject().put("error", JSONObject().put("message", "unauthorized")))
                    return
                }
                val body = try {
                    if (req.body.isBlank()) JSONObject() else JSONObject(req.body)
                } catch (_: org.json.JSONException) {
                    PhoneControlDaemon.writeJson(out, 400, JSONObject().put("error", JSONObject().put("message", "invalid_json")))
                    return
                }
                val action = if (body.isNull("action")) "" else body.optString("action", "")
                val argsArr = body.optJSONArray("args")
                val args = List(argsArr?.length() ?: 0) { idx ->
                    if (argsArr == null || argsArr.isNull(idx)) "" else argsArr.optString(idx, "")
                }
                val stdin = if (body.isNull("stdin")) "" else body.optString("stdin", "")
                val result = executeAction(action, args, stdin)
                PhoneControlDaemon.writeJson(out, 200, result)
            } catch (t: Throwable) {
                try {
                    PhoneControlDaemon.writeJson(
                        sock.outputStream,
                        500,
                        JSONObject().put("error", JSONObject().put("message", t.message ?: "error"))
                    )
                } catch (_: Throwable) {}
            }
        }
    }

    private fun executeAction(action: String, args: List<String>, stdin: String): JSONObject {
        return when (action) {
            "clip" -> {
                val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                val rawText = if (args.isNotEmpty()) args.joinToString(" ") else stdin
                if (rawText.isNotEmpty()) {
                    val textToSet = if (rawText.length > 262_144) rawText.substring(0, 262_144) else rawText
                    val latch = java.util.concurrent.CountDownLatch(1)
                    val writeErr = java.util.concurrent.atomic.AtomicReference<String?>(null)
                    mainHandler.post {
                        try {
                            cm.setPrimaryClip(ClipData.newPlainText("GrassBag", textToSet))
                        } catch (t: Throwable) {
                            writeErr.set(t.message ?: t.javaClass.simpleName)
                        } finally {
                            latch.countDown()
                        }
                    }
                    val completed = runCatching { latch.await(1500, java.util.concurrent.TimeUnit.MILLISECONDS) }.getOrDefault(false)
                    val errMsg = writeErr.get()
                    if (!completed) {
                        JSONObject().put("ok", false).put("error", "clipboard_write_timeout")
                    } else if (errMsg != null) {
                        JSONObject().put("ok", false).put("error", errMsg)
                    } else {
                        JSONObject().put("ok", true).put("output", "copied ${textToSet.length} chars")
                    }
                } else {
                    val clipTextRef = java.util.concurrent.atomic.AtomicReference("")
                    val latch = java.util.concurrent.CountDownLatch(1)
                    mainHandler.post {
                        try {
                            val clip = cm.primaryClip
                            val txt = if (clip != null && clip.itemCount > 0) {
                                clip.getItemAt(0)?.coerceToText(context)?.toString() ?: ""
                            } else {
                                ""
                            }
                            clipTextRef.set(txt)
                        } catch (_: Throwable) {
                            clipTextRef.set("")
                        } finally {
                            latch.countDown()
                        }
                    }
                    val completed = runCatching { latch.await(1500, java.util.concurrent.TimeUnit.MILLISECONDS) }.getOrDefault(false)
                    if (!completed) {
                        JSONObject().put("ok", false).put("error", "clipboard_read_timeout")
                    } else {
                        JSONObject().put("ok", true).put("output", clipTextRef.get())
                    }
                }
            }
            "notify" -> {
                val title = args.getOrNull(0) ?: "GrassBag"
                val message = args.drop(1).joinToString(" ").ifEmpty { stdin.ifEmpty { "任务通知" } }
                GrassBagEngineService.postAlertNotification(context, title, message)
                JSONObject().put("ok", true).put("output", "notified")
            }
            "share" -> {
                val shareTarget = resolveShareTarget(File(context.filesDir, "volumes/home"), args)
                val launchCtx: Context = GrassBagAccessibilityService.current() ?: context
                if (shareTarget.isFileMode) {
                    val fileObj = shareTarget.file
                    if (fileObj == null) {
                        JSONObject().put("ok", false).put("error", shareTarget.error ?: "file_not_found_or_blocked")
                    } else {
                        val res = runCatching {
                            val uri = FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", fileObj)
                            val mime = guessMimeType(fileObj)
                            val intent = Intent(Intent.ACTION_SEND).apply {
                                type = mime
                                putExtra(Intent.EXTRA_STREAM, uri)
                                clipData = ClipData.newRawUri(fileObj.name, uri)
                                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_GRANT_READ_URI_PERMISSION)
                            }
                            val chooser = Intent.createChooser(intent, "分享文件").apply {
                                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_GRANT_READ_URI_PERMISSION)
                            }
                            launchCtx.startActivity(chooser)
                        }
                        if (res.isSuccess) {
                            JSONObject().put("ok", true).put("output", "shared file ${fileObj.name}")
                        } else {
                            JSONObject().put("ok", false).put("error", res.exceptionOrNull()?.message ?: "share_file_failed")
                        }
                    }
                } else {
                    val text = args.joinToString(" ").ifEmpty { stdin }
                    val intent = Intent(Intent.ACTION_SEND).apply {
                        type = "text/plain"
                        putExtra(Intent.EXTRA_TEXT, text)
                        addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    }
                    val res = runCatching {
                        launchCtx.startActivity(Intent.createChooser(intent, "分享").addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                    }
                    if (res.isSuccess) {
                        JSONObject().put("ok", true).put("output", "shared")
                    } else {
                        JSONObject().put("ok", false).put("error", res.exceptionOrNull()?.message ?: "share_failed")
                    }
                }
            }
            "open" -> {
                val target = args.firstOrNull()?.trim().orEmpty().ifEmpty { stdin.trim() }
                if (target.isEmpty()) {
                    JSONObject().put("ok", false).put("error", "droid-open requires a container file path, URL, or package name")
                } else {
                    val launchCtx: Context = GrassBagAccessibilityService.current() ?: context
                    val fileObj = resolveContainerHomeFile(target)
                    if (fileObj != null) {
                        val mime = guessMimeType(fileObj)
                        val openGate = evaluateOpenFileGate(fileObj, mime)
                        if (!openGate.allowed) {
                            JSONObject().put("ok", false).put("error", openGate.reason)
                        } else {
                            val res = runCatching {
                                val uri = FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", fileObj)
                                val intent = Intent(Intent.ACTION_VIEW).apply {
                                    setDataAndType(uri, mime)
                                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_GRANT_READ_URI_PERMISSION)
                                }
                                launchCtx.startActivity(intent)
                            }
                            if (res.isSuccess) JSONObject().put("ok", true).put("output", "opened ${fileObj.name}")
                            else JSONObject().put("ok", false).put("error", res.exceptionOrNull()?.message ?: "open_file_failed")
                        }
                    } else if (isHttpLikeTarget(target)) {
                        val safeUrl = validateDroidOpenHttpUrl(target)
                        if (safeUrl == null) {
                            SafetyGate.recordAudit("droid_open", target.take(160), false, "invalid_url")
                            JSONObject().put("ok", false).put("error", "invalid_url")
                        } else {
                            val uri = safeUrl.toUri()
                            val resolvedPkg = context.packageManager.resolveActivity(Intent(Intent.ACTION_VIEW, uri), 0)?.activityInfo?.packageName
                            if (SafetyGate.isPackageBlocked(resolvedPkg)) {
                                JSONObject().put("ok", false).put("error", "blocked_sensitive_package")
                            } else {
                                val res = runCatching {
                                    launchCtx.startActivity(Intent(Intent.ACTION_VIEW, uri).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                                }
                                if (res.isSuccess) JSONObject().put("ok", true).put("output", "opened $safeUrl")
                                else JSONObject().put("ok", false).put("error", res.exceptionOrNull()?.message ?: "open_url_failed")
                            }
                        }
                    } else if (SafetyGate.isPackageBlocked(target)) {
                        JSONObject().put("ok", false).put("error", "blocked_sensitive_package")
                    } else {
                        val launch = context.packageManager.getLaunchIntentForPackage(target)
                        if (launch == null) {
                            JSONObject().put("ok", false).put("error", "target_not_found: $target")
                        } else {
                            val res = runCatching { launchCtx.startActivity(launch.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) }
                            if (res.isSuccess) JSONObject().put("ok", true).put("output", "launched $target")
                            else JSONObject().put("ok", false).put("error", res.exceptionOrNull()?.message ?: "launch_failed")
                        }
                    }
                }
            }
            "toast" -> {
                val msg = args.joinToString(" ").trim().ifEmpty { stdin.trim() }
                if (msg.isNotEmpty()) {
                    mainHandler.post {
                        runCatching { Toast.makeText(context, msg.take(160), Toast.LENGTH_SHORT).show() }
                    }
                }
                JSONObject().put("ok", true).put("output", "toasted")
            }
            "notification" -> {
                val sub = args.firstOrNull()?.lowercase() ?: "list"
                when (sub) {
                    "list" -> {
                        val res = GrassBagNotificationListenerService.listRecentJson()
                        res.put("output", res.toString(2))
                    }
                    "reply" -> {
                        val key = args.getOrNull(1).orEmpty()
                        val text = args.drop(2).joinToString(" ").ifEmpty { stdin }.trim()
                        if (key.isEmpty() || text.isEmpty()) {
                            JSONObject().put("ok", false).put("error", "usage: droid-notification reply <key> <message>")
                        } else {
                            val res = GrassBagNotificationListenerService.replySync(context, key, text)
                            res.put("output", res.toString(2))
                        }
                    }
                    else -> JSONObject().put("ok", false).put("error", "unknown subcommand: $sub (use list | reply)")
                }
            }
            "schedule" -> {
                val sub = args.firstOrNull()?.lowercase() ?: "list"
                when (sub) {
                    "list" -> {
                        val arr = NativeScheduleAlarmBridge.listWakeupsJson(context)
                        val obj = JSONObject().put("ok", true).put("schedules", arr)
                        obj.put("output", obj.toString(2))
                    }
                    "set" -> {
                        val id = args.getOrNull(1).orEmpty()
                        val epochMs = args.getOrNull(2)?.toLongOrNull() ?: 0L
                        val label = args.drop(3).joinToString(" ").ifBlank { "定时任务" }
                        val ok = NativeScheduleAlarmBridge.registerWakeup(context, id, epochMs, label)
                        if (ok) JSONObject().put("ok", true).put("output", "scheduled $id at $epochMs")
                        else JSONObject().put("ok", false).put("error", "invalid schedule id or past timestamp")
                    }
                    "cancel", "remove" -> {
                        val id = args.getOrNull(1).orEmpty()
                        val ok = NativeScheduleAlarmBridge.cancelWakeup(context, id)
                        JSONObject().put("ok", ok).put("output", if (ok) "cancelled $id" else "not found")
                    }
                    else -> JSONObject().put("ok", false).put("error", "usage: droid-schedule <list|set|cancel>")
                }
            }
            "pm" -> {
                val sub = args.firstOrNull()?.lowercase() ?: "help"
                if (sub == "install") {
                    val apkPath = args.getOrNull(1).orEmpty()
                    if (SafetyGate.isEmergencyStopped()) {
                        val auditTarget = apkPath.trim().ifEmpty { "unknown" }
                        SafetyGate.recordAudit("droid_pm_install", auditTarget, false, "emergency_stop_active")
                        JSONObject().put("ok", false).put("error", "blocked by SafetyGate: emergency_stop_active")
                    } else {
                        val apkFile = resolveContainerHomeFile(apkPath)
                        if (apkFile == null || !apkFile.name.endsWith(".apk", ignoreCase = true)) {
                            JSONObject().put("ok", false).put("error", "APK file not found under /root: $apkPath")
                        } else {
                            val gate = evaluatePmInstallGate(apkFile.name) {
                                PhoneOverlayController.getInstance(context.applicationContext).confirm(
                                    title = "确认安装应用安装包",
                                    actionSummary = "即将唤起系统安装器安装「${apkFile.name}」（来源：$apkPath）",
                                    appLabel = apkFile.name,
                                    riskBadge = "应用安装确认",
                                    allowTurnOption = false,
                                    timeoutMs = 35_000L
                                )
                            }
                            if (!gate.allowed) {
                                JSONObject().put("ok", false).put("error", gate.reason)
                            } else {
                                val launchCtx: Context = GrassBagAccessibilityService.current() ?: context
                                val res = runCatching {
                                    val uri = FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", apkFile)
                                    val intent = Intent(Intent.ACTION_VIEW).apply {
                                        setDataAndType(uri, "application/vnd.android.package-archive")
                                        addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_GRANT_READ_URI_PERMISSION)
                                    }
                                    launchCtx.startActivity(intent)
                                }
                                if (res.isSuccess) {
                                    SafetyGate.recordAudit("droid_pm_install", apkFile.name, true, "launched_installer_after_confirm")
                                    JSONObject().put("ok", true).put("output", "launched installer for ${apkFile.name}")
                                } else {
                                    val errMsg = res.exceptionOrNull()?.message ?: "install_launch_failed"
                                    SafetyGate.recordAudit("droid_pm_install", apkFile.name, false, "install_launch_failed")
                                    JSONObject().put("ok", false).put("error", errMsg)
                                }
                            }
                        }
                    }
                } else {
                    JSONObject().put("ok", false).put("error", "usage: droid-pm install </root/path/to/app.apk>")
                }
            }
            "wake" -> {
                val sub = args.firstOrNull()?.lowercase() ?: "acquire"
                if (sub == "release" || sub == "stop") {
                    if (GrassBagEngineService.isServiceActive()) {
                        GrassBagEngineService.startOrUpdate(
                            ctx = context,
                            heading = "GrassBag 本机引擎运行中",
                            detail = "容器保活锁已释放 · 后台待命",
                            releaseWakeLock = true
                        )
                    }
                    JSONObject().put("ok", true).put("output", "wake lock released")
                } else {
                    val mins = (args.getOrNull(1) ?: args.firstOrNull())?.toLongOrNull()?.coerceIn(1L, 60L) ?: 15L
                    GrassBagEngineService.startOrUpdate(
                        ctx = context,
                        heading = "GrassBag 容器任务保活中",
                        detail = "已锁定后台 CPU 与网络保活 ${mins} 分钟",
                        wakeLockMs = mins * 60 * 1000L,
                        holdWifiLock = true
                    )
                    JSONObject().put("ok", true).put("output", "wake lock held for ${mins}m")
                }
            }
            "vibrate" -> {
                val ms = args.firstOrNull()?.toLongOrNull()?.coerceIn(20L, 1500L) ?: 80L
                val vibrator = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                    (context.getSystemService(Context.VIBRATOR_MANAGER_SERVICE) as VibratorManager).defaultVibrator
                } else {
                    @Suppress("DEPRECATION")
                    context.getSystemService(Context.VIBRATOR_SERVICE) as Vibrator
                }
                vibrator.vibrate(VibrationEffect.createOneShot(ms, VibrationEffect.DEFAULT_AMPLITUDE))
                JSONObject().put("ok", true).put("output", "vibrated ${ms}ms")
            }
            "tts" -> {
                val text = args.joinToString(" ").ifEmpty { stdin }
                if (text.isNotEmpty()) {
                    mainHandler.post {
                        if (!running.get()) return@post
                        if (tts == null) {
                            pendingTtsText = text
                            ttsReady = false
                            var createdTts: TextToSpeech? = null
                            createdTts = TextToSpeech(context) { status ->
                                mainHandler.post {
                                    val instance = createdTts
                                    if (instance == null || tts !== instance || !running.get()) {
                                        runCatching { instance?.shutdown() }
                                        if (tts === instance) {
                                            tts = null
                                            ttsReady = false
                                            pendingTtsText = null
                                        }
                                        return@post
                                    }
                                    if (status == TextToSpeech.SUCCESS) {
                                        ttsReady = true
                                        instance.language = Locale.getDefault()
                                        val queued = pendingTtsText
                                        pendingTtsText = null
                                        if (!queued.isNullOrEmpty()) {
                                            instance.speak(queued, TextToSpeech.QUEUE_FLUSH, null, "grassbag-tts")
                                        }
                                    } else {
                                        runCatching { instance.shutdown() }
                                        tts = null
                                        ttsReady = false
                                        pendingTtsText = null
                                    }
                                }
                            }
                            tts = createdTts
                        } else if (ttsReady) {
                            tts?.speak(text, TextToSpeech.QUEUE_FLUSH, null, "grassbag-tts")
                        } else {
                            pendingTtsText = text
                        }
                    }
                }
                JSONObject().put("ok", true).put("output", "speaking")
            }
            "info" -> {
                val bm = context.getSystemService(Context.BATTERY_SERVICE) as BatteryManager
                val battery = bm.getIntProperty(BatteryManager.BATTERY_PROPERTY_CAPACITY)
                val pm = context.getSystemService(Context.POWER_SERVICE) as? PowerManager
                val am = context.getSystemService(Context.ACTIVITY_SERVICE) as? ActivityManager
                val memInfo = ActivityManager.MemoryInfo().also { info -> runCatching { am?.getMemoryInfo(info) } }
                val statFs = runCatching { StatFs(context.filesDir.absolutePath) }.getOrNull()
                val dm = context.getSystemService(Context.DISPLAY_SERVICE) as? DisplayManager
                val disp = dm?.getDisplay(Display.DEFAULT_DISPLAY)
                val maxHz = disp?.supportedModes?.maxOfOrNull { it.refreshRate } ?: (disp?.refreshRate ?: 60f)
                val info = JSONObject()
                    .put("manufacturer", Build.MANUFACTURER)
                    .put("model", Build.MODEL)
                    .put("sdkInt", Build.VERSION.SDK_INT)
                    .put("abi", Build.SUPPORTED_ABIS.firstOrNull() ?: "unknown")
                    .put("batteryPct", battery)
                    .put("powerSaveMode", pm?.isPowerSaveMode == true)
                    .put("thermalStatus", if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) (pm?.currentThermalStatus ?: 0) else 0)
                    .put("availRamMb", memInfo.availMem / (1024 * 1024))
                    .put("totalRamMb", memInfo.totalMem / (1024 * 1024))
                    .put("freeDiskMb", (statFs?.availableBytes ?: 0L) / (1024 * 1024))
                    .put("activeRefreshHz", disp?.refreshRate ?: 60f)
                    .put("maxRefreshHz", maxHz)
                    .put("accessibilityConnected", GrassBagAccessibilityService.isRunning())
                    .put("notificationListenerConnected", GrassBagNotificationListenerService.isConnected())
                JSONObject().put("ok", true).put("output", info.toString(2))
            }
            "adb_status" -> {
                AdbPrivilegeController.init(context.applicationContext)
                val force = args.any { it == "--probe" || it == "--force" || it == "probe" }
                val st = AdbPrivilegeController.getStatusSync(forceProbeAdb = force, forceProbeShizuku = force)
                val json = JSONObject()
                for ((k, v) in st) {
                    json.put(k, v ?: JSONObject.NULL)
                }
                json.put("ok", true)
                json.put("output", json.toString(2))
                json
            }
            "adb_grant_all" -> {
                AdbPrivilegeController.init(context.applicationContext)
                val res = AdbPrivilegeController.grantAllPermissionsSync()
                val json = JSONObject()
                for ((k, v) in res) {
                    when (v) {
                        is Map<*, *> -> {
                            val sub = JSONObject()
                            for ((sk, sv) in v) {
                                sub.put(sk.toString(), sv ?: JSONObject.NULL)
                            }
                            json.put(k, sub)
                        }
                        else -> json.put(k, v ?: JSONObject.NULL)
                    }
                }
                val ok = res["ok"] == true
                if (!ok) json.put("exitCode", 1)
                json.put("output", json.toString(2))
                json
            }
            "adb_pair" -> {
                AdbPrivilegeController.init(context.applicationContext)
                val rawInput = args.joinToString(" ").trim().ifEmpty { stdin.trim() }
                val res = AdbPrivilegeController.pairWirelessAdbSync(rawCodeInput = rawInput)
                val json = JSONObject()
                for ((k, v) in res) {
                    if (v !is Map<*, *>) json.put(k, v ?: JSONObject.NULL)
                }
                val ok = res["ok"] == true
                if (!ok) json.put("exitCode", 1)
                json.put("output", json.toString(2))
                json
            }
            "adb_connect" -> {
                AdbPrivilegeController.init(context.applicationContext)
                val target = args.firstOrNull()?.trim().orEmpty()
                val host = if (target.contains(':')) target.substringBeforeLast(':').takeIf { it.isNotEmpty() } else null
                val port = (if (target.contains(':')) target.substringAfterLast(':') else target).toIntOrNull()
                val res = AdbPrivilegeController.connectWirelessAdbSync(explicitHost = host, explicitPort = port)
                val json = JSONObject()
                for ((k, v) in res) {
                    if (v !is Map<*, *>) json.put(k, v ?: JSONObject.NULL)
                }
                val ok = res["ok"] == true
                if (!ok) json.put("exitCode", 1)
                json.put("output", json.toString(2))
                json
            }
            "adb_exec" -> {
                AdbPrivilegeController.init(context.applicationContext)
                val cmd = args.joinToString(" ").trim().ifEmpty { stdin.trim() }
                val a11y = GrassBagAccessibilityService.current()
                val fgPkg = a11y?.currentForegroundPackage()
                val blockedWin = a11y?.findBlockedVisibleWindowPackage(ignoreSelf = true)
                val gate = evaluateAdbExecGate(cmd, fgPkg, blockedWin)
                if (!gate.allowed) {
                    JSONObject().put("ok", false).put("exitCode", gate.exitCode).put("error", gate.reason)
                } else {
                    val res = AdbPrivilegeController.execPrivilegedShellSync(cmd, timeoutMs = 55_000L)
                    JSONObject()
                        .put("ok", res.ok)
                        .put("exitCode", res.exitCode)
                        .put("stdout", res.stdout)
                        .put("stderr", res.stderr)
                        .put("output", res.stdout)
                        .put("channel", res.channel)
                        .apply {
                            if (res.error != null) put("error", res.error)
                        }
                }
            }
            else -> JSONObject().put("ok", false).put("error", JSONObject().put("message", "unknown droid action: $action"))
        }
    }

    internal data class PmInstallGateResult(val allowed: Boolean, val reason: String)
    internal data class OpenFileGateResult(val allowed: Boolean, val reason: String)
    internal data class AdbExecGateResult(val allowed: Boolean, val exitCode: Int, val reason: String)
    internal data class ShareTargetResolution(val isFileMode: Boolean, val file: File?, val error: String?)

    companion object {
        private val BLOCKED_HOME_SECRET_DIRS = setOf(".dsh", ".android", ".ssh", ".gnupg")
        private val BLOCKED_OPEN_ARCHIVE_EXTENSIONS = setOf("apk", "apks", "xapk")
        private const val ANDROID_PACKAGE_ARCHIVE_MIME = "application/vnd.android.package-archive"
        private const val QUOTED_MASK_CHAR = '\u0001'
        private const val ADB_EXEC_PREFIX_FLAGS = """(?:\s+-[a-zA-Z0-9_-]+(?:=\S+|\s+[^-\s]\S*)?)*"""
        private const val PM_HIGH_RISK_SUBCOMMANDS =
            """install|uninstall|clear|disable(?:-user)?|enable|grant|revoke|""" +
                """hide|unhide|suspend|unsuspend|set-home-activity|set-permission-flags|reset-permissions"""
        private val SHELL_LINE_CONTINUATION_REGEX = Regex("""\\\r?\n""")
        private val PYTHON_BIN_REGEX = Regex("""^python(?:\d+(?:\.\d+)*)?$""")
        private val HIGH_RISK_ADB_EXEC_REGEX = Regex(
            """\b(?:""" +
                """input|screencap|screenrecord|uiautomator|monkey|""" +
                """wm(?![ \t]+(?:size|density)(?:[ \t]*$|[ \t]*[|;&\n]))|""" +
                """am$ADB_EXEC_PREFIX_FLAGS\s+(?:start(?:-activity|-service|-foreground-service|-user)?|startservice|broadcast|force-stop|kill(?:-all)?|instrument|crash|set-debug-app|stop-user|switch-user)|""" +
                """pm$ADB_EXEC_PREFIX_FLAGS\s+(?:$PM_HIGH_RISK_SUBCOMMANDS)|""" +
                """cmd$ADB_EXEC_PREFIX_FLAGS\s+package$ADB_EXEC_PREFIX_FLAGS\s+(?:$PM_HIGH_RISK_SUBCOMMANDS)|""" +
                """cmd$ADB_EXEC_PREFIX_FLAGS\s+(?:activity|input|statusbar|window|appops|settings|clipboard|overlay|accessibility|notification|device_config|lock_settings|device_policy|autofill|credential|biometric|telecom|isms|phone|shortcut|usb)|""" +
                """settings$ADB_EXEC_PREFIX_FLAGS\s+(?:put|delete|reset)|""" +
                """appops$ADB_EXEC_PREFIX_FLAGS\s+(?:set|reset)|""" +
                """content$ADB_EXEC_PREFIX_FLAGS\s+(?:insert|update|delete|call)|""" +
                """service$ADB_EXEC_PREFIX_FLAGS\s+call""" +
                """)\b"""
        )
        private val SHELL_TOKEN_SPLIT_OBFUSCATION_REGEX = Regex(
            """[A-Za-z0-9_](?:\\|''|""|['"][A-Za-z0-9_])"""
        )
        private val SHELL_COMMAND_PREFIX_KEYWORDS = setOf(
            "{", "}", "!", "if", "then", "elif", "else", "do", "while", "until", "time", "coproc", "fi", "done", "esac"
        )
        private val SHELL_VAR_DECLARATION_BUILTINS = setOf(
            "export", "declare", "typeset", "local", "readonly"
        )
        private val FIND_EXEC_FLAGS = setOf("-exec", "-execdir", "-ok", "-okdir")
        private val HIGH_RISK_SHELL_COMMAND_WORDS = setOf(
            // Direct device/UI/VM high-risk binaries
            "input", "screencap", "screenrecord", "uiautomator", "monkey",
            "sendevent",
            "app_process", "app_process32", "app_process64",
            "dalvikvm", "dalvikvm32", "dalvikvm64",
            // Shells, sourcing & evaluation builtins
            "sh", "bash", "ash", "dash", "zsh", "ksh", "mksh",
            ".", "source", "eval", "exec", "builtin",
            // Indirect executors, wrappers & privilege escalators
            "xargs", "busybox", "toybox",
            "env", "nohup", "timeout",
            "su", "run-as",
            "setsid", "nice", "ionice", "chrt", "taskset", "command",
            // Script interpreters capable of spawning commands
            "awk", "gawk", "mawk", "nawk",
            "perl", "python", "python2", "python3"
        )

        private data class ShellWord(
            val raw: String,
            val unquoted: String,
            val unquotedMask: String
        )

        private fun nextCharAfterLineContinuations(cmd: String, startIdx: Int): Char? {
            var i = startIdx
            while (i < cmd.length) {
                if (cmd[i] == '\\') {
                    if (i + 1 < cmd.length && cmd[i + 1] == '\n') {
                        i += 2
                        continue
                    }
                    if (i + 2 < cmd.length && cmd[i + 1] == '\r' && cmd[i + 2] == '\n') {
                        i += 3
                        continue
                    }
                }
                return cmd[i]
            }
            return null
        }

        private fun isShellParameterExpansionAt(cmd: String, dollarIdx: Int, inDoubleQuote: Boolean): Boolean {
            val next = nextCharAfterLineContinuations(cmd, dollarIdx + 1) ?: return false
            return when {
                next == '{' || next == '(' -> true
                next in 'A'..'Z' || next in 'a'..'z' || next == '_' -> true
                next in '0'..'9' -> true
                next == '@' || next == '*' || next == '#' || next == '?' || next == '$' || next == '!' || next == '-' -> true
                !inDoubleQuote && (next == '\'' || next == '"') -> true
                else -> false
            }
        }

        private fun hasUnquotedGlob(mask: String): Boolean {
            if ('*' in mask || '?' in mask) return true
            var openBracket = -1
            for (idx in mask.indices) {
                when (mask[idx]) {
                    '[' -> if (openBracket < 0) openBracket = idx
                    ']' -> if (openBracket >= 0 && idx > openBracket + 1) return true
                }
            }
            return false
        }

        private fun hasUnquotedBraceExpansion(mask: String): Boolean {
            if ('{' !in mask) return false
            val stack = ArrayDeque<Boolean>()
            var idx = 0
            while (idx < mask.length) {
                when (mask[idx]) {
                    '{' -> stack.addLast(false)
                    ',' -> if (stack.isNotEmpty()) {
                        stack.removeLast()
                        stack.addLast(true)
                    }
                    '.' -> if (stack.isNotEmpty() && idx + 1 < mask.length && mask[idx + 1] == '.') {
                        stack.removeLast()
                        stack.addLast(true)
                        idx++
                    }
                    '}' -> if (stack.isNotEmpty()) {
                        if (stack.removeLast()) return true
                    }
                }
                idx++
            }
            return false
        }

        private fun isShellVariableAssignment(mask: String): Boolean {
            val eqIdx = mask.indexOf('=')
            if (eqIdx <= 0) return false
            var end = eqIdx
            if (mask[end - 1] == '+') {
                end--
                if (end <= 0) return false
            }
            if (mask[end - 1] == ']') {
                val openIdx = mask.indexOf('[')
                if (openIdx <= 0 || openIdx >= end - 1) return false
                end = openIdx
            }
            val first = mask[0]
            if (!(first in 'A'..'Z' || first in 'a'..'z' || first == '_')) return false
            for (idx in 1 until end) {
                val ch = mask[idx]
                if (!(ch in 'A'..'Z' || ch in 'a'..'z' || ch in '0'..'9' || ch == '_')) return false
            }
            return true
        }

        private fun isHighRiskSimpleCommand(tokens: List<ShellWord>): Boolean {
            var idx = 0
            while (idx < tokens.size) {
                val token = tokens[idx]
                if (token.raw == token.unquoted && token.unquoted in SHELL_COMMAND_PREFIX_KEYWORDS) {
                    idx++
                    if (token.unquoted == "time") {
                        while (idx < tokens.size && tokens[idx].raw == tokens[idx].unquoted && tokens[idx].unquoted == "-p") {
                            idx++
                        }
                    }
                    continue
                }
                break
            }
            if (idx >= tokens.size) return false

            val cmdToken = tokens[idx]
            if (isShellVariableAssignment(cmdToken.unquotedMask)) return true
            if (hasUnquotedGlob(cmdToken.unquotedMask) || hasUnquotedBraceExpansion(cmdToken.unquotedMask)) return true

            val cmdBase = cmdToken.unquoted.substringAfterLast('/')
            if (cmdBase.isEmpty()) return false
            if (cmdBase in HIGH_RISK_SHELL_COMMAND_WORDS || PYTHON_BIN_REGEX.matches(cmdBase)) {
                return true
            }
            if (cmdBase in SHELL_VAR_DECLARATION_BUILTINS && idx + 1 < tokens.size) {
                return true
            }
            if (cmdBase == "set" && idx + 1 < tokens.size) {
                return true
            }
            if (cmdBase == "find") {
                for (argIdx in (idx + 1) until tokens.size) {
                    if (tokens[argIdx].unquoted in FIND_EXEC_FLAGS) return true
                }
            }
            return false
        }

        /**
         * Single-pass linear-time lexical check for shell parameter expansion, variable assignment,
         * command-word glob/brace expansion, and indirect/high-risk command words while respecting
         * single-quoted literals and avoiding false positives on arguments such as `grep timeout`.
         */
        private fun hasHighRiskShellLexicalConstruct(cmd: String): Boolean {
            val n = cmd.length
            var i = 0
            var inSingleQuote = false
            var inDoubleQuote = false
            val currentCommand = mutableListOf<ShellWord>()
            var expectRedirTarget = false

            val rawBuf = StringBuilder()
            val unquotedBuf = StringBuilder()
            val maskBuf = StringBuilder()
            var inWord = false

            fun flushWord() {
                if (!inWord) return
                val word = ShellWord(
                    raw = rawBuf.toString(),
                    unquoted = unquotedBuf.toString(),
                    unquotedMask = maskBuf.toString()
                )
                rawBuf.setLength(0)
                unquotedBuf.setLength(0)
                maskBuf.setLength(0)
                inWord = false
                if (expectRedirTarget) {
                    expectRedirTarget = false
                } else {
                    currentCommand.add(word)
                }
            }

            fun flushCommand(): Boolean {
                flushWord()
                expectRedirTarget = false
                if (currentCommand.isEmpty()) return false
                val risky = isHighRiskSimpleCommand(currentCommand)
                currentCommand.clear()
                return risky
            }

            fun isPureUnquotedDigits(): Boolean {
                if (!inWord || maskBuf.isEmpty()) return false
                for (idx in 0 until maskBuf.length) {
                    if (maskBuf[idx] !in '0'..'9') return false
                }
                return true
            }

            while (i < n) {
                val ch = cmd[i]

                if (inSingleQuote) {
                    rawBuf.append(ch)
                    maskBuf.append(QUOTED_MASK_CHAR)
                    if (ch == '\'') {
                        inSingleQuote = false
                    } else {
                        unquotedBuf.append(ch)
                    }
                    i++
                    continue
                }

                if (inDoubleQuote) {
                    if (ch == '\\' && i + 1 < n) {
                        val next = cmd[i + 1]
                        if (next == '\n') {
                            i += 2
                            continue
                        }
                        if (next == '\r' && i + 2 < n && cmd[i + 2] == '\n') {
                            i += 3
                            continue
                        }
                        if (next == '$' || next == '`' || next == '"' || next == '\\') {
                            rawBuf.append(ch).append(next)
                            unquotedBuf.append(next)
                            maskBuf.append(QUOTED_MASK_CHAR).append(QUOTED_MASK_CHAR)
                            i += 2
                            continue
                        }
                    }
                    if (ch == '"') {
                        rawBuf.append(ch)
                        maskBuf.append(QUOTED_MASK_CHAR)
                        inDoubleQuote = false
                        i++
                        continue
                    }
                    if (ch == '`') return true
                    if (ch == '$' && isShellParameterExpansionAt(cmd, i, inDoubleQuote = true)) return true
                    rawBuf.append(ch)
                    unquotedBuf.append(ch)
                    maskBuf.append(QUOTED_MASK_CHAR)
                    i++
                    continue
                }

                if (ch == '\\') {
                    if (i + 1 < n && cmd[i + 1] == '\n') {
                        i += 2
                        continue
                    }
                    if (i + 2 < n && cmd[i + 1] == '\r' && cmd[i + 2] == '\n') {
                        i += 3
                        continue
                    }
                    inWord = true
                    rawBuf.append(ch)
                    maskBuf.append(QUOTED_MASK_CHAR)
                    if (i + 1 < n) {
                        val next = cmd[i + 1]
                        rawBuf.append(next)
                        unquotedBuf.append(next)
                        maskBuf.append(QUOTED_MASK_CHAR)
                        i += 2
                    } else {
                        i++
                    }
                    continue
                }

                if (ch == '\'') {
                    inWord = true
                    inSingleQuote = true
                    rawBuf.append(ch)
                    maskBuf.append(QUOTED_MASK_CHAR)
                    i++
                    continue
                }

                if (ch == '"') {
                    inWord = true
                    inDoubleQuote = true
                    rawBuf.append(ch)
                    maskBuf.append(QUOTED_MASK_CHAR)
                    i++
                    continue
                }

                if (ch == '`') return true
                if (ch == '$' && isShellParameterExpansionAt(cmd, i, inDoubleQuote = false)) return true

                if ((ch == '<' || ch == '>') && i + 1 < n && cmd[i + 1] == '(') {
                    return true
                }

                if (ch == '#' && !inWord) {
                    while (i < n && cmd[i] != '\n' && cmd[i] != '\r') {
                        i++
                    }
                    continue
                }

                if (ch == ' ' || ch == '\t') {
                    flushWord()
                    i++
                    continue
                }

                if (ch == '\n' || ch == '\r' || ch == ';' || ch == '(' || ch == ')') {
                    if (flushCommand()) return true
                    i++
                    continue
                }

                if (ch == '|') {
                    if (flushCommand()) return true
                    i += if (i + 1 < n && (cmd[i + 1] == '|' || cmd[i + 1] == '&')) 2 else 1
                    continue
                }

                if (ch == '&') {
                    if (i + 1 < n && cmd[i + 1] == '>') {
                        flushWord()
                        expectRedirTarget = true
                        i += if (i + 2 < n && cmd[i + 2] == '>') 3 else 2
                        continue
                    }
                    if (flushCommand()) return true
                    i += if (i + 1 < n && cmd[i + 1] == '&') 2 else 1
                    continue
                }

                if (ch == '<' || ch == '>') {
                    if (isPureUnquotedDigits()) {
                        rawBuf.setLength(0)
                        unquotedBuf.setLength(0)
                        maskBuf.setLength(0)
                        inWord = false
                    } else {
                        flushWord()
                    }
                    expectRedirTarget = true
                    if (ch == '<') {
                        i += when {
                            i + 2 < n && cmd[i + 1] == '<' && cmd[i + 2] == '<' -> 3
                            i + 1 < n && (cmd[i + 1] == '<' || cmd[i + 1] == '&' || cmd[i + 1] == '>') -> 2
                            else -> 1
                        }
                    } else {
                        i += when {
                            i + 1 < n && (cmd[i + 1] == '>' || cmd[i + 1] == '&' || cmd[i + 1] == '|') -> 2
                            else -> 1
                        }
                    }
                    continue
                }

                inWord = true
                rawBuf.append(ch)
                unquotedBuf.append(ch)
                maskBuf.append(ch)
                i++
            }

            return flushCommand()
        }

        internal fun isHttpLikeTarget(target: String): Boolean =
            target.startsWith("http://", ignoreCase = true) ||
                target.startsWith("https://", ignoreCase = true)

        internal fun validateDroidOpenHttpUrl(target: String): String? {
            if (!isHttpLikeTarget(target)) return null
            return GrassBagBridgePlugin.validateExternalOpenUrl(target)
        }

        internal fun resolveShareTarget(homeDirRaw: File, args: List<String>): ShareTargetResolution {
            val fileFlagIdx = args.indexOfFirst { it == "--file" || it == "-f" }
            val explicitFileFlag = fileFlagIdx >= 0
            val singleRootPathArg = args.size == 1 && args[0].trim().let {
                it.startsWith("/root/") || it.startsWith("~/")
            }
            if (!explicitFileFlag && !singleRootPathArg) {
                return ShareTargetResolution(isFileMode = false, file = null, error = null)
            }
            val candidateFilePath = when {
                explicitFileFlag && fileFlagIdx + 1 < args.size -> args[fileFlagIdx + 1]
                singleRootPathArg -> args[0]
                else -> null
            }
            val fileObj = candidateFilePath?.let { resolveContainerHomeFile(homeDirRaw, it) }
            if (fileObj == null) {
                val auditTarget = (candidateFilePath ?: args.joinToString(" ")).take(160)
                SafetyGate.recordAudit("droid_share", auditTarget, false, "file_not_found_or_blocked")
                return ShareTargetResolution(isFileMode = true, file = null, error = "file_not_found_or_blocked")
            }
            return ShareTargetResolution(isFileMode = true, file = fileObj, error = null)
        }

        internal fun evaluateOpenFileGate(file: File, mime: String): OpenFileGateResult {
            val ext = file.extension.lowercase(Locale.ROOT)
            val normalizedMime = mime.trim().substringBefore(';').trim()
            val isPackageArchive = ext in BLOCKED_OPEN_ARCHIVE_EXTENSIONS ||
                normalizedMime.equals(ANDROID_PACKAGE_ARCHIVE_MIME, ignoreCase = true)
            if (isPackageArchive) {
                SafetyGate.recordAudit("droid_open", file.name, false, "apk_install_must_use_droid_pm")
                return OpenFileGateResult(
                    allowed = false,
                    reason = "blocked by SafetyGate: APK package installation via droid-open is disabled; use 'droid-pm install <path>' instead"
                )
            }
            return OpenFileGateResult(allowed = true, reason = "allowed")
        }

        internal fun isHighRiskAdbExecCommand(cmd: String): Boolean {
            if (HIGH_RISK_ADB_EXEC_REGEX.containsMatchIn(cmd) ||
                SHELL_TOKEN_SPLIT_OBFUSCATION_REGEX.containsMatchIn(cmd) ||
                hasHighRiskShellLexicalConstruct(cmd)
            ) {
                return true
            }
            val normalized = cmd
                .replace(SHELL_LINE_CONTINUATION_REGEX, "")
                .replace("\r\n", "\n")
                .replace('\r', '\n')
                .replace('\t', ' ')
            val deobfuscated = normalized
                .replace("\\", "")
                .replace("'", "")
                .replace("\"", "")
            return deobfuscated != cmd && HIGH_RISK_ADB_EXEC_REGEX.containsMatchIn(deobfuscated)
        }

        internal fun evaluateAdbExecGate(
            cmd: String,
            foregroundPackage: String?,
            blockedVisibleWindow: String?
        ): AdbExecGateResult {
            if (cmd.isBlank()) {
                return AdbExecGateResult(false, 2, "empty adb shell command")
            }
            val highRisk = isHighRiskAdbExecCommand(cmd)
            if (highRisk && SafetyGate.isEmergencyStopped()) {
                SafetyGate.recordAudit("droid_adb_exec", cmd.take(120), false, "emergency_stop_active")
                return AdbExecGateResult(false, 126, "blocked by SafetyGate: emergency_stop_active")
            }
            if (highRisk && (SafetyGate.isPackageBlocked(foregroundPackage) || blockedVisibleWindow != null)) {
                SafetyGate.recordAudit("droid_adb_exec", cmd.take(120), false, "protected_financial_window_visible")
                return AdbExecGateResult(
                    false,
                    126,
                    "blocked by SafetyGate: protected financial/payment window is visible"
                )
            }
            return AdbExecGateResult(true, 0, "allowed")
        }

        internal fun resolveContainerHomeFile(homeDirRaw: File, rawPath: String): File? {
            val clean = rawPath.trim()
            if (clean.isEmpty() || clean.indexOf('\u0000') >= 0) return null
            return runCatching {
                val homeDir = homeDirRaw.canonicalFile
                val homePrefix = homeDir.canonicalPath.trimEnd(File.separatorChar) + File.separator
                val candidate = when {
                    clean == "/root" || clean == "~" -> homeDir
                    clean.startsWith("/root/") -> File(homeDir, clean.removePrefix("/root/"))
                    clean.startsWith("~/") -> File(homeDir, clean.removePrefix("~/"))
                    clean.startsWith("/") -> File(clean)
                    else -> File(File(homeDir, "workspace"), clean)
                }.canonicalFile
                val candidatePath = candidate.canonicalPath
                if (!candidatePath.startsWith(homePrefix) || !candidate.isFile) return null
                val relativePath = candidatePath.removePrefix(homePrefix)
                val firstSegment = relativePath.substringBefore(File.separatorChar).lowercase(Locale.ROOT)
                if (firstSegment in BLOCKED_HOME_SECRET_DIRS) return null
                candidate
            }.getOrNull()
        }

        internal fun evaluatePmInstallGate(
            apkName: String,
            requestConfirm: () -> PhoneOverlayController.ConfirmDecision
        ): PmInstallGateResult {
            if (SafetyGate.isEmergencyStopped()) {
                SafetyGate.recordAudit("droid_pm_install", apkName, false, "emergency_stop_active")
                return PmInstallGateResult(false, "blocked by SafetyGate: emergency_stop_active")
            }
            val decision = requestConfirm()
            val approved = decision == PhoneOverlayController.ConfirmDecision.ALLOW_ONCE ||
                decision == PhoneOverlayController.ConfirmDecision.ALLOW_TURN
            if (!approved) {
                val reason = when (decision) {
                    PhoneOverlayController.ConfirmDecision.DENY -> "user_cancelled_install"
                    PhoneOverlayController.ConfirmDecision.STOP -> "emergency_stop_triggered"
                    PhoneOverlayController.ConfirmDecision.TIMEOUT -> "confirm_timeout"
                    PhoneOverlayController.ConfirmDecision.UNAVAILABLE -> "confirm_overlay_unavailable"
                    else -> "user_cancelled_install"
                }
                SafetyGate.recordAudit("droid_pm_install", apkName, false, reason)
                return PmInstallGateResult(false, reason)
            }
            if (SafetyGate.isEmergencyStopped()) {
                SafetyGate.recordAudit("droid_pm_install", apkName, false, "emergency_stop_active")
                return PmInstallGateResult(false, "blocked by SafetyGate: emergency_stop_active")
            }
            return PmInstallGateResult(true, "confirmed")
        }
    }
}
