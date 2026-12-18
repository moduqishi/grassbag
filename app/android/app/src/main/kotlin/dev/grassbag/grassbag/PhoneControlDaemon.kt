package dev.grassbag.grassbag

import android.app.ActivityOptions
import android.content.Context
import android.content.Intent
import android.net.LocalServerSocket
import android.net.LocalSocket
import android.net.LocalSocketAddress
import android.net.Uri
import android.os.Process
import android.provider.AlarmClock
import android.view.Display
import androidx.core.net.toUri
import org.json.JSONArray
import org.json.JSONObject
import java.io.BufferedInputStream
import java.io.File
import java.io.OutputStream
import java.security.MessageDigest
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

/**
 * Private 0600 Unix Domain Socket HTTP daemon serving `dsh-gbridge/lib/phone-tools.js`.
 *
 * Handles native SafetyGate enforcement, out-of-app Liquid Glass confirmation/handoff cards
 * via [PhoneOverlayController] (`TYPE_ACCESSIBILITY_OVERLAY`), live Dynamic Island HUD updates,
 * pause/resume waiting, and rich phone tools (`phone_screen`, `phone_screenshot`, `phone_apps`,
 * `phone_open`, `phone_tap`, `phone_long_press`, `phone_swipe`, `phone_type`, `phone_key`,
 * `phone_intent`, `phone_wait`, `phone_handoff`).
 */
class PhoneControlDaemon(
    private val context: Context,
    private val socketFile: File,
    val bearerToken: String,
    private val onEvent: (String, Map<String, Any?>) -> Unit
) {
    private data class CachedApp(
        val pkg: String,
        val label: String,
        val labelLower: String,
        val pkgLower: String
    )

    private val running = AtomicBoolean(false)
    private val lifecycleLock = Any()
    @Volatile
    private var pool: java.util.concurrent.ExecutorService = Executors.newCachedThreadPool()
    @Volatile
    private var boundSocket: LocalSocket? = null
    @Volatile
    private var serverSocket: LocalServerSocket? = null
    private val appsCacheLock = Any()
    @Volatile
    private var cachedApps: List<CachedApp>? = null
    @Volatile
    private var cachedAppsAtMs: Long = 0L
    private val inFlightToolCalls = AtomicInteger(0)
    @Volatile
    private var lastReportedActiveTurns: Int = 0
    @Volatile
    private var lastToolDoneAtMs: Long = 0L
    // Synchronous dispatch (including nested batch steps) has one isolated receipt per call.
    private val monitorStep = ThreadLocal<PhoneDisplayTurns.Step>()
    // In-process request lifetime; synchronous batch recursion inherits the same sample.
    private val mainHudTicket = ThreadLocal<MainHudPauseGeneration.Ticket>()

    // The ticket is captured on daemon ingress, not sampled inside a main-thread / IME callback.
    private fun mainHudWriteGuard(tool: String, displayId: Int, turnId: String?): (() -> Boolean)? {
        if (displayId != Display.DEFAULT_DISPLAY) return null
        val controlGuard = MainHudPauseGeneration.shared.guard(mainHudTicket.get(), displayId, tool) {
            SafetyGate.isAutomationSuspended() || SafetyGate.isEmergencyStoppedForCall(turnId)
        }
        return { !VirtualDisplayController.needsUserMainHandoff() && controlGuard() }
    }

    private fun staleMainHudWrite(tool: String, displayId: Int, turnId: String?): JSONObject? {
        if (displayId > Display.DEFAULT_DISPLAY && MainHudPauseGeneration.shared.blocksVirtualAutomation(
                mainHudTicket.get(), tool, SafetyGate.isAutomationSuspended() || SafetyGate.isEmergencyStoppedForCall(turnId),
                VirtualDisplayMonitorOverlay.peekInstance()?.isInteractive() == true
            )
        ) return JSONObject().put("ok", false).put("blocked", true)
            .put("reason", "virtual_input_control_changed")
            .put("hint", "操作已暂停或用户已接管。请等用户交还控制后，重新读取虚拟屏。")
        if (displayId == Display.DEFAULT_DISPLAY && VirtualDisplayController.needsUserMainHandoff()) {
            return VirtualDisplayController.mainHandoffRequiredError()
        }
        if (mainHudWriteGuard(tool, displayId, turnId)?.invoke() != false) {
            return null
        }
        return JSONObject()
            .put("ok", false)
            .put("blocked", true)
            .put("reason", if (SafetyGate.isEmergencyStoppedForCall(turnId)) "emergency_stop_active"
                else MainHudPauseGeneration.FENCED_TRANSPORT_ERROR)
            .put("hint", "暂停或急停前的主屏操作已失效。请重新读取主屏，再按当前画面选择动作。")
    }

    private fun fencedTransportResult(
        result: AdbPrivilegeController.ShellExecResult,
        tool: String,
        displayId: Int,
        turnId: String?
    ): JSONObject? {
        if (result.exitCode != MainHudPauseGeneration.FENCED_TRANSPORT_EXIT) return null
        return staleMainHudWrite(tool, displayId, turnId)
            ?: JSONObject().put("ok", false).put("blocked", true)
                .put("reason", MainHudPauseGeneration.FENCED_TRANSPORT_ERROR)
    }

    private inline fun requireTargetDisplayId(
        args: JSONObject,
        fixedDisplayId: Int?,
        sessionId: String?,
        turnId: String?,
        allowStartingVirtual: Boolean = false,
        cachedNodeDisplayId: Int? = null,
        onFailure: (JSONObject) -> Nothing
    ): Int {
        return when (val target = VirtualDisplayController.resolveTarget(
            requested = args.optCleanString("display", "auto"),
            fixedDisplayId = fixedDisplayId,
            turnVirtualDisplayId = SafetyGate.displayTurns.virtualTarget(sessionId, turnId),
            allowStartingVirtual = allowStartingVirtual,
            cachedNodeDisplayId = cachedNodeDisplayId
        )) {
            is PhoneDisplayRouting.Target.Existing -> target.id
            PhoneDisplayRouting.Target.StartVirtual -> {
                val started = VirtualDisplayController.ensureStarted(context, showMonitor = false)
                if (!started.ok || started.displayId <= Display.DEFAULT_DISPLAY) {
                    SafetyGate.beginTurn(turnId, sessionId, virtual = true, displayId = Display.INVALID_DISPLAY)
                    onFailure(VirtualDisplayController.startError(started))
                }
                started.displayId
            }
            PhoneDisplayRouting.Target.Reject.INACTIVE -> onFailure(VirtualDisplayController.inactiveError())
            PhoneDisplayRouting.Target.Reject.MAIN_HANDOFF_REQUIRED ->
                onFailure(VirtualDisplayController.mainHandoffRequiredError())
            PhoneDisplayRouting.Target.Reject.INVALID_TARGET ->
                onFailure(JSONObject().put("ok", false).put("reason", "invalid_display_target"))
            PhoneDisplayRouting.Target.Reject.BATCH_MISMATCH ->
                onFailure(JSONObject().put("ok", false).put("reason", "batch_display_mismatch"))
            PhoneDisplayRouting.Target.Reject.STALE_NODE ->
                onFailure(JSONObject().put("ok", false).put("reason", "stale_node_display_mismatch")
                    .put("hint", "操作屏幕已切换，请在目标屏重新读取界面。"))
        }
    }

    private inline fun requireInputFrame(
        displayId: Int,
        onFailure: (JSONObject) -> Nothing
    ): VirtualDisplayController.FrameTicket? =
        if (displayId == Display.DEFAULT_DISPLAY) null
        else VirtualDisplayController.awaitInputFrameTicket(displayId, maxWaitMs = 480L)
            ?: onFailure(VirtualDisplayController.inputFrameError(displayId))

    private fun virtualOpenGuard(sessionId: String?, turnId: String?, displayId: Int): () -> Boolean {
        val ledger = SafetyGate.displayTurns
        val owner = ledger.virtualTargetOwner(sessionId, turnId, displayId)
        val controls = mainHudTicket.get()
        // Delayed transports run on other threads: never read their ThreadLocal ticket.
        return {
            owner != null && ledger.virtualTargetOwner(sessionId, turnId, displayId) === owner &&
                !MainHudPauseGeneration.shared.blocksVirtualAutomation(
                    controls, "phone_open", SafetyGate.isAutomationSuspended() || SafetyGate.isEmergencyStoppedForCall(turnId),
                    VirtualDisplayMonitorOverlay.peekInstance()?.isInteractive() == true
                )
        }
    }

    private fun openOnMain(launchContext: Context, intent: Intent) {
        val options = ActivityOptions.makeBasic().setLaunchDisplayId(Display.DEFAULT_DISPLAY)
        launchContext.startActivity(intent, options.toBundle())
    }

    private fun showVirtualOpenFailure(displayId: Int, result: JSONObject) {
        if (displayId == Display.DEFAULT_DISPLAY || result.optBoolean("ok", false) ||
            displayId != VirtualDisplayController.activeDisplayId()
        ) return
        val reason = result.optString("reason")
        val actionLabel = when (reason) {
            "virtual_privilege_required" -> "需要 Shizuku 或无线调试授权隔离模式"
            "virtual_launch_not_allowed" -> "系统不允许此应用在虚拟屏打开"
            "virtual_launch_wrong_display" -> "应用未打开在虚拟屏"
            "virtual_launch_unconfirmed" -> "尚未确认虚拟屏里的应用"
            else -> "未能在虚拟屏打开"
        }
        VirtualDisplayMonitorOverlay.peekInstance()?.updateStatus(
            actionLabel = actionLabel,
            appLabel = VirtualDisplayController.currentAppLabel().ifBlank { "虚拟屏" }
        )
    }

    private fun noteDisplayUsed(displayId: Int, actionLabel: String, appLabel: String?, incrementStep: Boolean = true) {
        if (displayId != Display.DEFAULT_DISPLAY) {
            VirtualDisplayMonitorOverlay.getInstance(context).updateStatus(
                actionLabel = actionLabel,
                appLabel = appLabel,
                incrementStep = incrementStep
            )
        }
    }

    private fun attachPostActionObservation(
        target: JSONObject,
        svc: GrassBagAccessibilityService,
        displayId: Int,
        expectedPackage: String? = null,
        minWaitMs: Long = 90L,
        quietMs: Long = 120L,
        maxWaitMs: Long = 580L,
        disableDiff: Boolean = false,
        includeScreenshot: Boolean = false,
        autoScreenshotOnBlindSpot: Boolean = true
    ): JSONObject {
        if (!target.optBoolean("ok", false)) return target
        if (displayId != Display.DEFAULT_DISPLAY && displayId != VirtualDisplayController.activeDisplayId()) {
            return target // No post-action observation of a retired display.
        }
        val settledMs = svc.awaitUiSettled(
            displayId = displayId,
            expectedPackage = expectedPackage,
            minWaitMs = minWaitMs,
            quietMs = quietMs,
            maxWaitMs = maxWaitMs
        )
        target.put("settledMs", settledMs)
        target.put("display", if (displayId == Display.DEFAULT_DISPLAY) "main" else "virtual")
        target.put("displayId", displayId)

        val treeRes = svc.captureScreenTree(
            maxNodes = 110,
            displayId = displayId,
            disableDiff = disableDiff,
            format = "compact"
        )
        if (treeRes.optBoolean("ok", false)) {
            if (treeRes.has("package")) target.put("package", treeRes.optString("package"))
            if (treeRes.has("appLabel")) target.put("appLabel", treeRes.optString("appLabel"))
            if (treeRes.has("nodeCount")) target.put("nodeCount", treeRes.optInt("nodeCount"))
            if (treeRes.has("diff")) target.put("diff", treeRes.optBoolean("diff"))
            if (treeRes.optBoolean("unchanged", false)) target.put("unchanged", true)
            if (treeRes.has("screen")) target.put("screen", treeRes.optJSONObject("screen"))
            if (treeRes.has("tree")) target.put("tree", treeRes.optString("tree"))
            if (treeRes.optBoolean("canvasBlindSpot", false)) {
                target.put("canvasBlindSpot", true)
            }
            val wantShot = includeScreenshot || (autoScreenshotOnBlindSpot && treeRes.optBoolean("canvasBlindSpot", false))
            if (wantShot) {
                val shot = svc.captureScreenshotBase64(maxWidth = 720, quality = 66, displayId = displayId)
                if (shot.optBoolean("ok", false) && shot.has("base64")) {
                    target.put("base64", shot.optString("base64"))
                    target.put("mimeType", shot.optString("mimeType", "image/jpeg"))
                    target.put("width", shot.optInt("width"))
                    target.put("height", shot.optInt("height"))
                }
            }
        } else if (treeRes.optBoolean("blocked", false)) {
            target.put("screenBlocked", true)
            target.put("screenBlockReason", treeRes.optString("reason", "blocked_sensitive_package"))
        }
        return target
    }

    private fun requireAccessibilityOrAutoHeal(toolName: String): GrassBagAccessibilityService? {
        GrassBagAccessibilityService.current()?.let { return it }
        AdbPrivilegeController.init(context.applicationContext)
        if (AdbPrivilegeController.canAutoEnableAccessibility()) {
            AdbPrivilegeController.ensureAccessibilityEnabledAndBoundSync(
                timeoutMs = 2_800L,
                trigger = "phone_tool_$toolName"
            )
        }
        return GrassBagAccessibilityService.current()
    }

    private fun finalizeOrphanedPhoneHudIfIdle(reason: String = "completed") {
        if (inFlightToolCalls.get() > 0 || SafetyGate.isAutomationSuspended()) return
        val hadTurn = SafetyGate.hasActiveTurn()
        val existingOverlay = PhoneOverlayController.peekInstance()
        if (!hadTurn && existingOverlay == null) return
        val overlay = existingOverlay ?: PhoneOverlayController.getInstance(context)
        if (overlay.isPromptActive()) return
        val hadHud = overlay.isHudSessionActive()
        if (!hadTurn && !hadHud) return
        val stepsCount = overlay.currentStepCount()
        val lastApp = overlay.currentAppLabel()
        val virtualOnlyTurn = SafetyGate.displayTurns.virtualOnly(null, null)
        SafetyGate.endAllTurns()
        val isStopped = SafetyGate.isNonSuccessTurnEndReason(reason)
        val shouldAutoReturn = !isStopped && !virtualOnlyTurn && SafetyGate.isAutoReturnEnabled()
        if (virtualOnlyTurn) {
            VirtualDisplayMonitorOverlay.peekInstance()?.updateStatus(
                actionLabel = if (isStopped) "已停止" else "后台任务已完成",
                completed = !isStopped
            )
            overlay.hideHud()
        } else {
            overlay.showCompletionAndReturn(
                summary = "",
                reason = reason,
                autoReturn = shouldAutoReturn
            )
        }
        if (GrassBagEngineService.isServiceActive()) {
            GrassBagEngineService.startOrUpdate(
                ctx = context,
                heading = "GrassBag 本机引擎运行中",
                detail = "手机操控已完成 · 后台待命保活",
                releaseWakeLock = true,
                preserveExistingBannerIfActive = GrassBagBridgePlugin.hasActiveUi()
            )
        }
        onEvent(
            "phone_turn_end",
            mapOf(
                "sessionId" to "",
                "reason" to reason,
                "summary" to "",
                "autoReturn" to shouldAutoReturn,
                "stepsCount" to stepsCount,
                "appLabel" to lastApp
            )
        )
    }

    private fun JSONObject.optCleanString(key: String, fallback: String = ""): String =
        if (isNull(key)) fallback else optString(key, fallback)

    fun start(): Boolean = synchronized(lifecycleLock) {
        if (running.get() && socketFile.exists()) return true
        if (running.get()) {
            // Socket file vanished while accept loop was running; tear down and rebind cleanly.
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
        try { if (socketFile.exists()) socketFile.delete() } catch (_: Throwable) {}
    }

    private fun acceptLoop(ss: LocalServerSocket, exec: java.util.concurrent.ExecutorService) {
        while (running.get() && serverSocket === ss) {
            try {
                val client = ss.accept() ?: break
                val ingressTicket = MainHudPauseGeneration.shared.sample {
                    SafetyGate.isAutomationSuspended() || SafetyGate.isEmergencyStoppedForCall()
                }
                try {
                    exec.execute { handleClient(client, ingressTicket) }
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

    private fun handleClient(client: LocalSocket, ingressTicket: MainHudPauseGeneration.Ticket) {
        client.use { sock ->
            try {
                // Generous timeout covering 35s confirmation cards & 180s handoff cards.
                sock.soTimeout = 195_000
                val peerUid = runCatching { sock.peerCredentials.uid }.getOrDefault(-1)
                if (peerUid != Process.myUid()) {
                    writeJson(sock.outputStream, 403, JSONObject().put("error", JSONObject().put("message", "forbidden_peer_uid")))
                    return
                }
                val req = readHttpRequest(BufferedInputStream(sock.inputStream)) ?: return
                val out = sock.outputStream
                val auth = req.headers["authorization"] ?: ""
                if (!constantTimeEquals(auth, "Bearer $bearerToken")) {
                    writeJson(out, 401, JSONObject().put("error", JSONObject().put("message", "unauthorized")))
                    return
                }
                val body = try {
                    if (req.body.isBlank()) JSONObject() else JSONObject(req.body)
                } catch (_: org.json.JSONException) {
                    writeJson(out, 400, JSONObject().put("error", JSONObject().put("message", "invalid_json")))
                    return
                }
                when (req.path) {
                    "/v1/turn-start" -> {
                        val sid = body.optCleanString("sessionId").ifBlank { null }
                        val tid = body.optCleanString("turnId").ifBlank { null }
                        val resetStop = SafetyGate.onNewUserTurnStarted(sid, tid)
                        if (resetStop) {
                            onEvent("phone_emergency_stop_cleared", mapOf("sessionId" to (sid ?: "")))
                        }
                        writeJson(out, 200, JSONObject().put("ok", true).put("resetEmergencyStop", resetStop))
                    }
                    "/v1/keepalive" -> {
                        val active = body.optBoolean("active", false)
                        val rawTurns = body.optInt("activeTurns", if (active) 1 else 0).coerceAtLeast(0)
                        val activeJobs = body.optInt("activeJobs", 0).coerceAtLeast(0)
                        val resolvedTurns = if (active && rawTurns == 0 && activeJobs == 0) 1 else rawTurns
                        val reason = body.optCleanString("reason", "").ifBlank { null }
                        val startedSid = body.optCleanString("sessionId").ifBlank { null }
                        val startedTid = body.optCleanString("turnId").ifBlank { null }
                        lastReportedActiveTurns = resolvedTurns
                        if (resolvedTurns > 0 && reason == "turn_start") {
                            if (SafetyGate.onNewUserTurnStarted(startedSid, startedTid)) {
                                onEvent("phone_emergency_stop_cleared", mapOf("sessionId" to (startedSid ?: "")))
                            }
                        }
                        GrassBagEngineService.updateNativeActiveWork(
                            ctx = context,
                            activeTurns = resolvedTurns,
                            activeJobs = activeJobs,
                            reason = reason
                        )
                        // Guarantee Phone Control HUD & SafetyGate turn state ALWAYS stop when all DSH turns end!
                        if (resolvedTurns == 0) {
                            finalizeOrphanedPhoneHudIfIdle(reason = if (reason == "error") "error" else "completed")
                        }
                        writeJson(
                            out,
                            200,
                            JSONObject()
                                .put("ok", true)
                                .put("fgsActive", GrassBagEngineService.isServiceActive())
                                .put("holdingWakeLock", GrassBagEngineService.isHoldingWakeLock())
                        )
                    }
                    "/v1/turn-end" -> {
                        val sid = body.optCleanString("sessionId").ifBlank { null }
                        val tid = body.optCleanString("turnId").ifBlank { null }
                        val reason = body.optCleanString("reason", "completed").ifBlank { "completed" }
                        val summary = body.optCleanString("summary", "").trim()
                        val virtualOnlyTurn = SafetyGate.displayTurns.virtualOnly(sid, tid)
                        val endedPhoneTurn = SafetyGate.endTurn(sid, tid)
                        val overlay = if (endedPhoneTurn || virtualOnlyTurn) {
                            PhoneOverlayController.getInstance(context)
                        } else {
                            PhoneOverlayController.peekInstance()
                        }
                        val shouldFinalize = endedPhoneTurn || (overlay?.isHudSessionActive() == true)
                        val isStopped = SafetyGate.isNonSuccessTurnEndReason(reason)
                        val shouldAutoReturn = shouldFinalize && !isStopped && !virtualOnlyTurn && SafetyGate.isAutoReturnEnabled()
                        val stepsCount = overlay?.currentStepCount() ?: 0
                        val lastApp = if (virtualOnlyTurn) {
                            VirtualDisplayController.currentAppLabel().ifBlank { overlay?.currentAppLabel().orEmpty() }
                        } else {
                            overlay?.currentAppLabel().orEmpty()
                        }
                        if ((shouldFinalize || virtualOnlyTurn) && !SafetyGate.hasActiveTurn()) {
                            val liveOverlay = overlay ?: PhoneOverlayController.getInstance(context)
                            if (virtualOnlyTurn) {
                                VirtualDisplayMonitorOverlay.peekInstance()?.updateStatus(
                                    actionLabel = summary.ifBlank { if (isStopped) "任务已停止" else "后台操控已完成" },
                                    completed = !isStopped
                                )
                                liveOverlay.hideHud()
                            } else {
                                liveOverlay.showCompletionAndReturn(
                                    summary = summary,
                                    reason = reason,
                                    autoReturn = shouldAutoReturn
                                )
                            }
                            if (GrassBagEngineService.isServiceActive()) {
                                GrassBagEngineService.startOrUpdate(
                                    ctx = context,
                                    heading = "GrassBag 本机引擎运行中",
                                    detail = "手机操控已完成 · 后台待命保活",
                                    releaseWakeLock = true,
                                    preserveExistingBannerIfActive = GrassBagBridgePlugin.hasActiveUi()
                                )
                            }
                        }
                        onEvent("phone_turn_end", mapOf(
                            "sessionId" to (sid ?: ""),
                            "reason" to reason,
                            "summary" to summary,
                            "autoReturn" to shouldAutoReturn,
                            "stepsCount" to stepsCount,
                            "appLabel" to lastApp
                        ))
                        writeJson(out, 200, JSONObject().put("ok", true).put("autoReturn", shouldAutoReturn))
                    }
                    "/v1/tool" -> {
                        val tool = body.optCleanString("tool")
                        val args = body.optJSONObject("args") ?: JSONObject()
                        val caller = body.optJSONObject("caller")
                        // Never accept client-supplied `userApproved` or self-elevating `permissionPreset`
                        // (`danger-full-access` / `full-access`) from UDS payloads; elevation ONLY follows
                        // Flutter's live synced SafetyGate chat permission preset.
                        val userApproved = false
                        val syncedPreset = SafetyGate.getSyncedChatPermissionPreset()
                        val requestedPreset = body.optCleanString("permissionPreset", "").ifBlank { null }
                        val permissionPreset = if (
                            requestedPreset == "danger-full-access" || requestedPreset == "full-access"
                        ) {
                            syncedPreset
                        } else {
                            requestedPreset ?: syncedPreset
                        }
                        val turnId = if (caller == null || caller.isNull("turnId")) null else caller.optString("turnId").ifBlank { null }
                        val sessionId = if (caller == null || caller.isNull("sessionId")) null else caller.optString("sessionId").ifBlank { null }

                        // A tool call cannot stand in for a native user's tap to transfer the app.
                        if (tool == "phone_virtual_display" && isUserOnlyMainHandoff(args)) {
                            writeJson(out, 403, VirtualDisplayController.mainHandoffRequiredError())
                            return
                        }

                        // PackageManager metadata does not target a display or acquire a
                        // control turn. Count and wake locks belong only to actual controls.
                        if (tool == "phone_apps") {
                            val result = readLaunchableApps(args, sessionId, turnId, permissionPreset)
                            writeJson(out, if (result.optBoolean("blocked", false)) 403 else 200, result)
                            return
                        }

                        // If user tapped 暂停 on the floating HUD or opened the capsule keyboard to add
                        // supplemental instructions, block safely (up to 3 min) until resumed/dismissed
                        // so AI never screenshots or taps the user's soft keyboard!
                        val entryTicket = ingressTicket
                        val wasSuspended = SafetyGate.isAutomationSuspended()
                        val hadActiveTurnBeforePause = wasSuspended && SafetyGate.isTurnActiveForSession(sessionId, turnId)
                        if (wasSuspended) {
                            val pauseDeadlineMs = System.currentTimeMillis() + 180_000L
                            SafetyGate.waitWhilePaused(
                                deadlineMs = pauseDeadlineMs,
                                sessionId = sessionId,
                                turnId = turnId,
                                hadActiveTurn = hadActiveTurnBeforePause
                            )
                        }
                        if (SafetyGate.isEmergencyStoppedForCall(turnId)) {
                            writeJson(
                                out,
                                403,
                                JSONObject()
                                    .put("ok", false)
                                    .put("blocked", true)
                                    .put("reason", "emergency_stop_active")
                                    .put("hint", "用户已触发急停，请立即停止本轮手机操控。")
                            )
                            return
                        }
                        if (SafetyGate.isAutomationSuspended()) {
                            writeJson(
                                out,
                                403,
                                JSONObject()
                                    .put("ok", false)
                                    .put("blocked", true)
                                    .put("reason", "pause_timeout")
                                    .put("hint", "操控处于暂停或用户补充输入状态且等待已超时，请稍后再重试。")
                            )
                            return
                        }
                        if (wasSuspended && hadActiveTurnBeforePause && !SafetyGate.isTurnActiveForSession(sessionId, turnId)) {
                            writeJson(
                                out,
                                403,
                                JSONObject()
                                    .put("ok", false)
                                    .put("blocked", true)
                                    .put("reason", "turn_ended_while_paused")
                                    .put("hint", "暂停期间本轮对话已结束，已取消滞留操作。")
                            )
                            return
                        }

                        // Keep CPU WakeLock + low-latency WifiLock alive throughout phone control
                        // (including when GrassBag moves to background over target apps or waits for confirm cards).
                        GrassBagEngineService.startOrUpdate(
                            ctx = context,
                            heading = "GrassBag 正在操控手机",
                            detail = "执行中并保持后台连接稳定 · 可在悬浮岛随时暂停或急停",
                            wakeLockMs = 10 * 60 * 1000L,
                            holdWifiLock = true,
                            preserveExistingBannerIfActive = GrassBagBridgePlugin.hasActiveUi()
                        )

                        inFlightToolCalls.incrementAndGet()
                        val res = try {
                            mainHudTicket.set(entryTicket)
                            dispatchTool(
                                tool = tool,
                                args = args,
                                sessionId = sessionId,
                                turnId = turnId,
                                permissionPreset = permissionPreset,
                                userApproved = userApproved
                            )
                        } finally {
                            mainHudTicket.remove()
                            lastToolDoneAtMs = System.currentTimeMillis()
                            if (inFlightToolCalls.decrementAndGet() <= 0 && lastReportedActiveTurns == 0) {
                                // If turn-end arrived just as the final tool finished, sweep immediately!
                                val exec = pool
                                if (running.get() && !exec.isShutdown) {
                                    runCatching {
                                        exec.execute {
                                            runCatching { Thread.sleep(450) }
                                            if (running.get() && lastReportedActiveTurns == 0 && inFlightToolCalls.get() == 0) {
                                                finalizeOrphanedPhoneHudIfIdle("completed")
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        val blocked = res.optBoolean("blocked", false)
                        val status = if (blocked) 403 else 200
                        writeJson(out, status, res)
                    }
                    else -> {
                        writeJson(out, 404, JSONObject().put("error", JSONObject().put("message", "not found")))
                    }
                }
            } catch (t: Throwable) {
                try {
                    writeJson(
                        sock.outputStream,
                        500,
                        JSONObject().put("error", JSONObject().put("message", t.message ?: "internal error"))
                    )
                } catch (_: Throwable) {}
            }
        }
    }

    private fun accessibilityMissingError(): JSONObject {
        val settingOn = GrassBagAccessibilityService.isSettingEnabled(context)
        return JSONObject()
            .put("ok", false)
            .put("reason", if (settingOn) "accessibility_service_unbound_please_retoggle" else "accessibility_service_not_enabled")
            .put(
                "hint",
                if (settingOn) {
                    "无障碍开关已开但系统服务未绑定，请在系统无障碍设置中关闭再重新开启「GrassBag 手机操控助手」，并在权限管理授予忽略电池优化。"
                } else {
                    "请前往 GrassBag「设置 → 权限管理」开启无障碍服务（Android 13+ 侧载应用需先在应用详情右上角允许受限设置）。"
                }
            )
    }

    /**
     * Evaluates SafetyGate and, when confirmation is needed, blocks directly on our native
     * out-of-app Liquid Glass confirmation card (`TYPE_ACCESSIBILITY_OVERLAY`) so it works
     * cleanly over ANY app in BOTH `工作区内修改` and `完全权限` modes!
     */
    private fun gateAndConfirm(
        tool: String,
        targetPackage: String?,
        targetAppLabel: String?,
        actionSummary: String,
        hudActionLabel: String,
        sessionId: String?,
        turnId: String?,
        permissionPreset: String?,
        targetLabel: String? = null,
        isSensitiveTarget: Boolean = false,
        userApproved: Boolean = false,
        outShowedPrompt: AtomicBoolean? = null,
        displayId: Int = Display.DEFAULT_DISPLAY
    ): JSONObject? {
        staleMainHudWrite(tool, displayId, turnId)?.let { return it }
        val verdict = SafetyGate.evaluateAction(
            tool = tool,
            targetPackage = targetPackage,
            sessionId = sessionId,
            turnId = turnId,
            permissionPreset = permissionPreset,
            targetLabel = targetLabel,
            isSensitiveTarget = isSensitiveTarget,
            userApproved = userApproved
        )
        val overlay = PhoneOverlayController.getInstance(context)
        val isVirtual = displayId != Display.DEFAULT_DISPLAY
        fun noteVirtualAction(appLabel: String?) {
            monitorStep.set(SafetyGate.displayTurns.approve(sessionId, turnId, displayId))
            if (tool == "phone_open") {
                noteDisplayUsed(displayId, "正在请求虚拟屏打开…",
                    VirtualDisplayController.currentAppLabel().ifBlank { "虚拟屏" })
            } else {
                noteDisplayUsed(displayId, hudActionLabel, appLabel)
            }
        }
        when (verdict) {
            is SafetyGate.ActionVerdict.Deny -> {
                return JSONObject()
                    .put("ok", false)
                    .put("blocked", true)
                    .put("reason", verdict.reason)
                    .apply { if (!verdict.hint.isNullOrBlank()) put("hint", verdict.hint) }
            }
            is SafetyGate.ActionVerdict.Allow -> {
                SafetyGate.beginTurn(turnId, sessionId, virtual = isVirtual, displayId = displayId)
                val resolvedApp = targetAppLabel ?: targetPackage
                if (isVirtual) {
                    noteVirtualAction(resolvedApp)
                } else {
                    overlay.showOrUpdateHud(
                        actionLabel = hudActionLabel,
                        appLabel = resolvedApp,
                        appPackage = targetPackage,
                        toolName = tool
                    )
                }
                emitStepTelemetry(tool, hudActionLabel, resolvedApp, overlay, sessionId)
                return null
            }
            is SafetyGate.ActionVerdict.NeedConfirm -> {
                outShowedPrompt?.set(true)
                SafetyGate.beginTurn(turnId, sessionId, virtual = isVirtual, displayId = displayId)
                val resolvedApp = targetAppLabel ?: targetPackage
                val decision = overlay.confirm(
                    title = if (isVirtual) "GrassBag 请求操控虚拟屏" else "GrassBag 请求操控手机",
                    actionSummary = actionSummary,
                    appLabel = resolvedApp,
                    riskBadge = verdict.riskBadge,
                    allowTurnOption = verdict.allowTurnOption,
                    timeoutMs = 35_000L
                )
                return when (decision) {
                    PhoneOverlayController.ConfirmDecision.ALLOW_ONCE -> {
                        staleMainHudWrite(tool, displayId, turnId)?.let { return it }
                        SafetyGate.recordAudit(tool, targetPackage ?: "screen", true, "allowed:native_overlay_once")
                        if (isVirtual) {
                            noteVirtualAction(resolvedApp)
                        } else {
                            overlay.showOrUpdateHud(
                                actionLabel = hudActionLabel,
                                appLabel = resolvedApp,
                                appPackage = targetPackage,
                                toolName = tool
                            )
                        }
                        emitStepTelemetry(tool, hudActionLabel, resolvedApp, overlay, sessionId)
                        null
                    }
                    PhoneOverlayController.ConfirmDecision.ALLOW_TURN -> {
                        staleMainHudWrite(tool, displayId, turnId)?.let { return it }
                        SafetyGate.grantTurnAllow(sessionId, turnId)
                        if (isVirtual) {
                            noteVirtualAction(resolvedApp)
                        } else {
                            overlay.showOrUpdateHud(
                                actionLabel = hudActionLabel,
                                appLabel = resolvedApp,
                                appPackage = targetPackage,
                                toolName = tool
                            )
                        }
                        emitStepTelemetry(tool, hudActionLabel, resolvedApp, overlay, sessionId)
                        null
                    }
                    PhoneOverlayController.ConfirmDecision.DENY -> {
                        SafetyGate.recordAudit(tool, targetPackage ?: "screen", false, "user_cancelled_step")
                        JSONObject()
                            .put("ok", false)
                            .put("blocked", true)
                            .put("reason", "user_cancelled")
                            .put("hint", "用户取消了这一步操作，请尊重用户决定，不要强行重试。")
                    }
                    PhoneOverlayController.ConfirmDecision.STOP -> {
                        JSONObject()
                            .put("ok", false)
                            .put("blocked", true)
                            .put("reason", "emergency_stop_active")
                            .put("hint", "用户在悬浮卡片选择了急停任务，请立即停止后续手机操控。")
                    }
                    PhoneOverlayController.ConfirmDecision.TIMEOUT -> {
                        SafetyGate.recordAudit(tool, targetPackage ?: "screen", false, "confirm_timeout")
                        JSONObject()
                            .put("ok", false)
                            .put("blocked", true)
                            .put("reason", "confirm_timeout")
                            .put("hint", "确认弹窗已超时未响应，操作未执行。")
                    }
                    PhoneOverlayController.ConfirmDecision.UNAVAILABLE -> {
                        // Overlay unavailable (neither Accessibility nor SYSTEM_ALERT_WINDOW is active):
                        // give crystal-clear guidance instead of silent deadlock.
                        JSONObject()
                            .put("ok", false)
                            .put("blocked", true)
                            .put("reason", "overlay_unavailable")
                            .put("hint", "无法在当前界面显示悬浮确认卡片。请前往「设置 → 权限管理」开启无障碍服务（或悬浮窗权限），或在对话左下角将权限切为「完全权限」。")
                    }
                }
            }
        }
    }

    private fun emitStepTelemetry(
        tool: String,
        actionLabel: String,
        appLabel: String?,
        overlay: PhoneOverlayController,
        sessionId: String? = null
    ) {
        onEvent(
            "phone_step_event",
            mapOf(
                "active" to true,
                "sessionId" to (sessionId ?: ""),
                "tool" to tool,
                "action" to actionLabel,
                "appLabel" to (appLabel ?: ""),
                "stepCount" to overlay.currentStepCount(),
                "paused" to SafetyGate.isPaused(),
                "ts" to System.currentTimeMillis()
            )
        )
    }

    private fun getLaunchableAppsCached(forceRefresh: Boolean = false): List<CachedApp> {
        val now = System.currentTimeMillis()
        val existing = cachedApps
        if (!forceRefresh && existing != null && (now - cachedAppsAtMs) < 60_000L) {
            return existing
        }
        synchronized(appsCacheLock) {
            val recheck = cachedApps
            if (!forceRefresh && recheck != null && (System.currentTimeMillis() - cachedAppsAtMs) < 60_000L) {
                return recheck
            }
            val pm = context.packageManager
            val mainIntent = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER)
            val activities = runCatching { pm.queryIntentActivities(mainIntent, 0) }.getOrDefault(emptyList())
            val seen = HashSet<String>(activities.size)
            val list = ArrayList<CachedApp>(activities.size)
            for (ri in activities) {
                val pkg = ri.activityInfo?.packageName ?: continue
                if (!seen.add(pkg)) continue
                val label = runCatching { ri.loadLabel(pm)?.toString() }.getOrNull()?.trim().orEmpty().ifBlank { pkg }
                list.add(CachedApp(pkg, label, label.lowercase(), pkg.lowercase()))
            }
            cachedApps = list
            cachedAppsAtMs = System.currentTimeMillis()
            return list
        }
    }

    private fun resolveAppByNameOrPackage(rawPkg: String, rawAppName: String): Pair<String, String>? {
        val pm = context.packageManager
        if (rawPkg.isNotBlank()) {
            val intent = pm.getLaunchIntentForPackage(rawPkg)
            if (intent != null) {
                val label = runCatching {
                    pm.getApplicationLabel(pm.getApplicationInfo(rawPkg, 0)).toString()
                }.getOrDefault(rawPkg)
                return rawPkg to label
            }
        }
        val query = rawAppName.ifBlank { rawPkg }.trim().lowercase()
        if (query.isEmpty()) return null
        val apps = getLaunchableAppsCached(forceRefresh = false)
        var exact: Pair<String, String>? = null
        var partial: Pair<String, String>? = null
        for (app in apps) {
            if (app.labelLower == query || app.pkgLower == query) {
                exact = app.pkg to app.label
                break
            }
            if (partial == null && (app.labelLower.contains(query) || (query.contains(app.labelLower) && app.labelLower.length >= 2) || app.pkgLower.contains(query))) {
                partial = app.pkg to app.label
            }
        }
        return exact ?: partial
    }

    private fun listLaunchableApps(query: String, forceRefresh: Boolean = false): JSONObject {
        val apps = getLaunchableAppsCached(forceRefresh = forceRefresh)
        val q = query.trim().lowercase()
        val arr = JSONArray()
        for (app in apps) {
            if (app.pkg == "dev.grassbag.grassbag") continue
            if (q.isNotEmpty() && !app.labelLower.contains(q) && !app.pkgLower.contains(q)) {
                continue
            }
            arr.put(
                JSONObject()
                    .put("name", app.label)
                    .put("package", app.pkg)
                    .put("blocked", SafetyGate.isPackageBlocked(app.pkg))
            )
            if (arr.length() >= 80) break
        }
        return JSONObject().put("ok", true).put("count", arr.length()).put("apps", arr)
    }

    private fun readLaunchableApps(
        args: JSONObject,
        sessionId: String?,
        turnId: String?,
        permissionPreset: String?
    ): JSONObject {
        if (SafetyGate.isEmergencyStoppedForCall(turnId)) {
            return JSONObject().put("ok", false).put("blocked", true)
                .put("reason", "emergency_stop_active")
                .put("hint", "用户已触发急停，请立即停止本轮手机操控。")
        }
        return when (val verdict = SafetyGate.evaluateAction(
            tool = "phone_apps",
            targetPackage = "launcher",
            sessionId = sessionId,
            turnId = turnId,
            permissionPreset = permissionPreset
        )) {
            is SafetyGate.ActionVerdict.Allow ->
                listLaunchableApps(args.optCleanString("query", ""), args.optBoolean("refresh", false))
            is SafetyGate.ActionVerdict.Deny ->
                JSONObject().put("ok", false).put("blocked", true).put("reason", verdict.reason)
                    .apply { if (!verdict.hint.isNullOrBlank()) put("hint", verdict.hint) }
            // A different future policy must not be satisfied by starting a control HUD.
            is SafetyGate.ActionVerdict.NeedConfirm ->
                JSONObject().put("ok", false).put("blocked", true).put("reason", "requires_user_confirmation")
        }
    }

    private fun dispatchTool(
        tool: String,
        args: JSONObject,
        sessionId: String?,
        turnId: String?,
        permissionPreset: String?,
        userApproved: Boolean,
        fixedDisplayId: Int? = null
    ): JSONObject {
        val outer = monitorStep.get()
        monitorStep.remove()
        try {
            val result = performTool(tool, args, sessionId, turnId, permissionPreset, userApproved, fixedDisplayId)
            val step = monitorStep.get()
            if (step != null && result.optBoolean("ok", false) && SafetyGate.displayTurns.succeed(step)) {
                VirtualDisplayMonitorOverlay.getInstance(context).showTaskIfReady(step.displayId)
            }
            return result
        } finally {
            if (outer == null) monitorStep.remove() else monitorStep.set(outer)
        }
    }

    private fun isUserOnlyMainHandoff(args: JSONObject): Boolean =
        args.optCleanString("action", "status").trim().equals("bring_to_main", ignoreCase = true)

    private fun performTool(
        tool: String,
        args: JSONObject,
        sessionId: String?,
        turnId: String?,
        permissionPreset: String?,
        userApproved: Boolean,
        fixedDisplayId: Int?
    ): JSONObject {
        if (tool == "phone_apps") return readLaunchableApps(args, sessionId, turnId, permissionPreset)
        val overlay = PhoneOverlayController.getInstance(context)
        return when (tool) {
            "phone_virtual_display" -> {
                val act = args.optCleanString("action", "status").trim().lowercase()
                if (isUserOnlyMainHandoff(args)) return VirtualDisplayController.mainHandoffRequiredError()
                SafetyGate.beginTurn(turnId, sessionId, virtual = true)
                when (act) {
                    "status" -> JSONObject().put("ok", true).put("virtualDisplay", VirtualDisplayController.statusJson())
                    "start" -> {
                        val res = VirtualDisplayController.ensureStarted(context, showMonitor = false)
                        SafetyGate.displayTurns.bindVirtual(sessionId, turnId, res.displayId)
                        JSONObject()
                            .put("ok", res.ok)
                            .put("active", res.ok)
                            .put("displayId", res.displayId)
                            .put("width", res.width)
                            .put("height", res.height)
                            .put("densityDpi", res.densityDpi)
                            .put("tier", res.tier)
                            .apply { if (res.error != null) put("error", res.error) }
                    }
                    "stop" -> {
                        SafetyGate.displayTurns.bindVirtual(sessionId, turnId, Display.INVALID_DISPLAY)
                        VirtualDisplayController.stop(hideMonitor = true)
                        JSONObject().put("ok", true).put("active", false)
                    }
                    "show_monitor" -> {
                        val started = VirtualDisplayController.ensureStarted(context, showMonitor = false)
                        SafetyGate.displayTurns.bindVirtual(sessionId, turnId, started.displayId)
                        if (!started.ok) return VirtualDisplayController.startError(started).put("active", false)
                        monitorStep.set(SafetyGate.displayTurns.approve(sessionId, turnId, started.displayId, expand = true))
                        JSONObject().put("ok", true).put("active", true).put("displayId", started.displayId)
                    }
                    "hide_monitor" -> {
                        VirtualDisplayMonitorOverlay.peekInstance()?.dock(toRight = true)
                        JSONObject().put("ok", true).put("docked", true)
                    }
                    else -> JSONObject().put("ok", false).put("reason", "unsupported_virtual_display_action:$act")
                }
            }
            "phone_batch" -> {
                val rawActions = args.optJSONArray("actions")
                if (rawActions == null || rawActions.length() == 0) {
                    return JSONObject().put("ok", false).put("reason", "non_empty_actions_array_required")
                }
                val svc = requireAccessibilityOrAutoHeal(tool) ?: return accessibilityMissingError()
                val total = rawActions.length().coerceAtMost(12)
                val stopOnError = args.optBoolean("stopOnError", true)
                val observeMode = args.optCleanString("observe", "diff").trim().lowercase()
                val hasOpenStep = (0 until total).any { idx ->
                    val step = rawActions.optJSONObject(idx)
                    val stepType = step?.optCleanString("type", "")
                        ?.ifBlank { step.optCleanString("action_type", "") }?.trim()?.lowercase()
                    stepType == "open" || stepType == "phone_open"
                }
                val resolvedDisplayId = requireTargetDisplayId(args, fixedDisplayId, sessionId, turnId, allowStartingVirtual = hasOpenStep) {
                    return it
                }
                val stepResults = JSONArray()
                var completed = 0
                var failedAt = -1
                var lastErrReason: String? = null
                var blocked = false
                var virtualLaunchFailed = false
                var expectedPkgForFinalSettle: String? = null

                for (i in 0 until total) {
                    if (SafetyGate.isEmergencyStoppedForCall(turnId)) {
                        blocked = true
                        failedAt = i
                        lastErrReason = "emergency_stop_active"
                        break
                    }
                    if (resolvedDisplayId != Display.DEFAULT_DISPLAY &&
                        resolvedDisplayId != VirtualDisplayController.activeDisplayId()
                    ) {
                        failedAt = i
                        lastErrReason = "virtual_display_not_active"
                        break
                    }
                    val stepObj = rawActions.optJSONObject(i) ?: continue
                    val rawType = stepObj.optCleanString("type", "").ifBlank { stepObj.optCleanString("action_type", "") }.trim().lowercase()
                    val mappedTool = when (rawType) {
                        "open", "phone_open" -> "phone_open"
                        "tap", "click", "phone_tap" -> "phone_tap"
                        "long_press", "longpress", "phone_long_press" -> "phone_long_press"
                        "type", "input", "set_text", "phone_type" -> "phone_type"
                        "swipe", "drag", "phone_swipe" -> "phone_swipe"
                        "scroll", "phone_scroll" -> "phone_scroll"
                        "key", "press_key", "phone_key" -> "phone_key"
                        "back" -> "phone_key"
                        "home" -> "phone_key"
                        "wait", "sleep", "phone_wait" -> "phone_wait"
                        else -> ""
                    }
                    if (mappedTool.isEmpty()) {
                        stepResults.put(JSONObject().put("index", i).put("type", rawType).put("ok", false).put("reason", "unsupported_batch_action:$rawType"))
                        failedAt = i
                        lastErrReason = "unsupported_batch_action:$rawType"
                        if (stopOnError) break else continue
                    }
                    val stepArgs = JSONObject(stepObj.toString()).apply {
                        put("observe", false)
                        if (rawType == "back") put("action", "back")
                        if (rawType == "home") put("action", "home")
                    }
                    val res = dispatchTool(
                        tool = mappedTool,
                        args = stepArgs,
                        sessionId = sessionId,
                        turnId = turnId,
                        permissionPreset = permissionPreset,
                        userApproved = userApproved,
                        fixedDisplayId = resolvedDisplayId
                    )
                    val stepSummary = JSONObject()
                        .put("index", i)
                        .put("type", rawType)
                        .put("ok", res.optBoolean("ok", false))
                    if (res.has("label")) stepSummary.put("label", res.optString("label"))
                    if (res.has("opened")) stepSummary.put("opened", res.optString("opened"))
                    if (res.has("resolvedPackage")) {
                        expectedPkgForFinalSettle = res.optString("resolvedPackage").ifBlank { null }
                    }
                    if (res.has("reason")) stepSummary.put("reason", res.optString("reason"))
                    stepResults.put(stepSummary)

                    if (!res.optBoolean("ok", false)) {
                        failedAt = i
                        lastErrReason = res.optString("reason", "step_failed")
                        blocked = res.optBoolean("blocked", false)
                        // After an unverified launch, later coordinates may belong to another app.
                        virtualLaunchFailed = mappedTool == "phone_open" && resolvedDisplayId != Display.DEFAULT_DISPLAY
                        if (stopOnError || virtualLaunchFailed) break
                    } else {
                        completed++
                        // Brief adaptive settle between chained actions so next step sees live UI
                        if (i + 1 < total) {
                            when (mappedTool) {
                                "phone_open" -> svc.awaitUiSettled(
                                    displayId = resolvedDisplayId,
                                    expectedPackage = expectedPkgForFinalSettle,
                                    minWaitMs = 200L,
                                    quietMs = 140L,
                                    maxWaitMs = 1_400L
                                )
                                "phone_wait" -> Unit
                                else -> svc.awaitUiSettled(
                                    displayId = resolvedDisplayId,
                                    minWaitMs = 65L,
                                    quietMs = 95L,
                                    maxWaitMs = 360L
                                )
                            }
                        }
                    }
                }

                val out = JSONObject()
                    .put("ok", failedAt == -1)
                    .put("completedSteps", completed)
                    .put("totalSteps", total)
                    .put("steps", stepResults)
                    .put("display", if (resolvedDisplayId == Display.DEFAULT_DISPLAY) "main" else "virtual")
                    .put("displayId", resolvedDisplayId)
                if (failedAt >= 0) {
                    out.put("failedAt", failedAt)
                    if (!lastErrReason.isNullOrBlank()) out.put("reason", lastErrReason)
                    if (blocked) out.put("blocked", true)
                }

                if (observeMode != "none" && !blocked &&
                    (resolvedDisplayId == Display.DEFAULT_DISPLAY ||
                        (!virtualLaunchFailed && resolvedDisplayId == VirtualDisplayController.activeDisplayId()))
                ) {
                    svc.awaitUiSettled(
                        displayId = resolvedDisplayId,
                        expectedPackage = expectedPkgForFinalSettle,
                        minWaitMs = if (expectedPkgForFinalSettle != null) 180L else 95L,
                        quietMs = 120L,
                        maxWaitMs = if (expectedPkgForFinalSettle != null) 1_400L else 560L
                    )
                    if (observeMode == "screenshot") {
                        val shot = svc.captureScreenshotBase64(maxWidth = 720, quality = 68, displayId = resolvedDisplayId)
                        if (shot.optBoolean("ok", false) && shot.has("base64")) {
                            out.put("base64", shot.optString("base64"))
                            out.put("mimeType", shot.optString("mimeType", "image/jpeg"))
                            out.put("width", shot.optInt("width"))
                            out.put("height", shot.optInt("height"))
                            out.put("package", shot.optString("package"))
                            out.put("appLabel", shot.optString("appLabel"))
                        }
                    } else {
                        val disableDiff = observeMode == "full" || observeMode == "both"
                        val includeShot = observeMode == "both"
                        val treeRes = svc.captureScreenTree(
                            maxNodes = 115,
                            displayId = resolvedDisplayId,
                            disableDiff = disableDiff,
                            format = "compact"
                        )
                        if (treeRes.optBoolean("ok", false)) {
                            out.put("package", treeRes.optString("package"))
                            out.put("appLabel", treeRes.optString("appLabel"))
                            out.put("nodeCount", treeRes.optInt("nodeCount"))
                            out.put("diff", treeRes.optBoolean("diff"))
                            if (treeRes.optBoolean("unchanged", false)) out.put("unchanged", true)
                            out.put("screen", treeRes.optJSONObject("screen"))
                            out.put("tree", treeRes.optString("tree"))
                            if (includeShot || treeRes.optBoolean("canvasBlindSpot", false)) {
                                val shot = svc.captureScreenshotBase64(maxWidth = 720, quality = 66, displayId = resolvedDisplayId)
                                if (shot.optBoolean("ok", false) && shot.has("base64")) {
                                    out.put("base64", shot.optString("base64"))
                                    out.put("mimeType", shot.optString("mimeType", "image/jpeg"))
                                    out.put("width", shot.optInt("width"))
                                    out.put("height", shot.optInt("height"))
                                }
                            }
                        }
                    }
                }
                out
            }
            "phone_wait" -> {
                val ms = args.optLong("ms", 1000L).coerceIn(100L, 10_000L)
                val displayId = requireTargetDisplayId(args, fixedDisplayId, sessionId, turnId) { return it }
                val wantObserve = args.optBoolean("observe", true)
                SafetyGate.beginTurn(turnId, sessionId, virtual = displayId != Display.DEFAULT_DISPLAY, displayId = displayId)
                if (displayId != Display.DEFAULT_DISPLAY) {
                    noteDisplayUsed(displayId, "等待界面稳定…", null, incrementStep = false)
                } else {
                    overlay.showOrUpdateHud(actionLabel = "等待界面稳定…", incrementStep = false, toolName = tool)
                }
                runCatching { Thread.sleep(ms) }
                val res = JSONObject().put("ok", true).put("waitedMs", ms)
                if (wantObserve) {
                    GrassBagAccessibilityService.current()?.let { svc ->
                        attachPostActionObservation(res, svc, displayId, minWaitMs = 0L, quietMs = 0L, maxWaitMs = 50L)
                    }
                }
                res
            }
            "phone_screen" -> {
                val svc = requireAccessibilityOrAutoHeal(tool) ?: return accessibilityMissingError()
                val displayId = requireTargetDisplayId(args, fixedDisplayId, sessionId, turnId) { return it }
                val pkg = svc.currentForegroundPackage(displayId)
                val appLabel = svc.resolveAppLabel(pkg)
                if (displayId != Display.DEFAULT_DISPLAY || pkg != "dev.grassbag.grassbag") {
                    val denied = gateAndConfirm(
                        tool = tool,
                        targetPackage = pkg,
                        targetAppLabel = appLabel,
                        actionSummary = "读取屏幕界面",
                        hudActionLabel = "读取当前屏幕",
                        sessionId = sessionId,
                        turnId = turnId,
                        permissionPreset = permissionPreset,
                        userApproved = userApproved,
                        displayId = displayId
                    )
                    if (denied != null) return denied
                }
                val maxNodes = args.optInt("maxNodes", 120).coerceIn(10, 260)
                val disableDiff = args.optBoolean("full", false) || args.optBoolean("disableDiff", false)
                val format = args.optCleanString("format", "compact").trim().lowercase()
                val includeScreenshot = args.optBoolean("includeScreenshot", false)
                val res = svc.captureScreenTree(
                    maxNodes = maxNodes,
                    displayId = displayId,
                    disableDiff = disableDiff,
                    format = format
                )
                val wantShot = res.optBoolean("ok", false) &&
                    (includeScreenshot || res.optBoolean("canvasBlindSpot", false))
                if (wantShot) {
                    val shot = svc.captureScreenshotBase64(maxWidth = 720, quality = 66, displayId = displayId)
                    if (shot.optBoolean("ok", false) && shot.has("base64")) {
                        res.put("base64", shot.optString("base64"))
                        res.put("mimeType", shot.optString("mimeType", "image/jpeg"))
                        res.put("width", shot.optInt("width"))
                        res.put("height", shot.optInt("height"))
                    }
                }
                res
            }
            "phone_screenshot" -> {
                val svc = requireAccessibilityOrAutoHeal(tool) ?: return accessibilityMissingError()
                val displayId = requireTargetDisplayId(args, fixedDisplayId, sessionId, turnId) { return it }
                val pkg = svc.currentForegroundPackage(displayId)
                val appLabel = svc.resolveAppLabel(pkg)
                val denied = gateAndConfirm(
                    tool = tool,
                    targetPackage = pkg,
                    targetAppLabel = appLabel,
                    actionSummary = "截取当前屏幕画面",
                    hudActionLabel = "截取屏幕画面",
                    sessionId = sessionId,
                    turnId = turnId,
                    permissionPreset = permissionPreset,
                    userApproved = userApproved,
                    displayId = displayId
                )
                if (denied != null) return denied
                val shot = svc.captureScreenshotBase64(
                    maxWidth = args.optInt("maxWidth", 720).coerceIn(320, 1080),
                    quality = args.optInt("quality", 68).coerceIn(35, 90),
                    displayId = displayId
                )
                if (shot.optBoolean("ok", false) && args.optBoolean("includeScreen", false)) {
                    val tree = svc.captureScreenTree(maxNodes = 100, displayId = displayId, disableDiff = true, format = "compact")
                    if (tree.optBoolean("ok", false) && tree.has("tree")) {
                        shot.put("tree", tree.optString("tree"))
                        shot.put("nodeCount", tree.optInt("nodeCount"))
                    }
                }
                shot
            }
            "phone_tap", "phone_long_press" -> {
                val svc = requireAccessibilityOrAutoHeal(tool) ?: return accessibilityMissingError()
                val nodeId = args.optCleanString("nodeId", "").trim()
                val cachedNode = if (nodeId.isNotEmpty()) svc.getCachedNode(nodeId) else null
                val displayId = requireTargetDisplayId(args, fixedDisplayId, sessionId, turnId, cachedNodeDisplayId = cachedNode?.displayId) {
                    return it
                }
                val inputFrame = requireInputFrame(displayId) { return it }
                val blockedMultiWin = svc.findBlockedVisibleWindowPackage(ignoreSelf = true, displayId = displayId)
                if (blockedMultiWin != null) {
                    SafetyGate.recordAudit(tool, blockedMultiWin, false, "blocked_sensitive_package")
                    return JSONObject().put("ok", false).put("blocked", true).put("reason", "blocked_sensitive_package")
                        .put("blockedPackage", blockedMultiWin)
                }
                val pkg = svc.currentForegroundPackage(displayId)
                if (cachedNode != null && !pkg.isNullOrBlank() && cachedNode.packageName.isNotBlank() && cachedNode.packageName != pkg) {
                    return JSONObject().put("ok", false).put("reason", "stale_node_package_mismatch")
                        .put("hint", "前台应用已切换（${cachedNode.packageName} -> $pkg），请先重新调用 phone_screen 获取最新界面元素。")
                }
                val x = cachedNode?.cx?.toDouble() ?: args.optDouble("x", -1.0)
                val y = cachedNode?.cy?.toDouble() ?: args.optDouble("y", -1.0)
                if (!x.isFinite() || !y.isFinite() || x < 0.0 || y < 0.0) {
                    return JSONObject().put("ok", false).put("reason", "valid nodeId or non-negative finite x, y coordinates are required")
                }
                val appLabel = svc.resolveAppLabel(pkg) ?: (pkg ?: "当前应用")
                // Fast-path: when tapping a fresh (< 4s) non-sensitive cached node on the same package & display,
                // skip the expensive 1,200-node full tree re-walk (live re-inspection still runs for raw coords or after confirm prompts!).
                val isFreshSafeNode = cachedNode != null &&
                    !cachedNode.sensitive &&
                    cachedNode.displayId == displayId &&
                    (System.currentTimeMillis() - cachedNode.capturedAtMs) < 4_000L &&
                    (pkg.isNullOrBlank() || cachedNode.packageName == pkg)
                val (inspectedLabel, hitsSensitive) = if (isFreshSafeNode) {
                    Pair(cachedNode!!.label, false)
                } else {
                    svc.inspectPointTarget(x.toFloat(), y.toFloat(), displayId)
                }
                val elemLabel = inspectedLabel?.takeIf { it.isNotBlank() } ?: cachedNode?.label
                val gateLabel = listOfNotNull(inspectedLabel, cachedNode?.label).distinct().joinToString(" ").ifBlank { null }
                val isLong = tool == "phone_long_press"
                val verb = if (isLong) "长按" else "点击"
                val targetDesc = if (!elemLabel.isNullOrBlank()) "「$elemLabel」" else "位置 (${x.toInt()}, ${y.toInt()})"
                val showedPrompt = AtomicBoolean(false)
                val denied = gateAndConfirm(
                    tool = tool,
                    targetPackage = pkg,
                    targetAppLabel = appLabel,
                    actionSummary = "在「$appLabel」中$verb$targetDesc",
                    hudActionLabel = "$verb$targetDesc",
                    sessionId = sessionId,
                    turnId = turnId,
                    permissionPreset = permissionPreset,
                    targetLabel = gateLabel,
                    isSensitiveTarget = hitsSensitive || (cachedNode?.sensitive == true),
                    userApproved = userApproved,
                    outShowedPrompt = showedPrompt,
                    displayId = displayId
                )
                if (denied != null) return denied
                if (SafetyGate.isEmergencyStopped()) {
                    return JSONObject().put("ok", false).put("blocked", true).put("reason", "foreground_changed_or_stopped")
                }
                if (showedPrompt.get()) {
                    val postPkg = svc.currentForegroundPackage(displayId)
                    val postBlockedWin = svc.findBlockedVisibleWindowPackage(ignoreSelf = true, displayId = displayId)
                    val appSwappedDuringConfirm = postPkg.isNullOrBlank() || (!pkg.isNullOrBlank() && postPkg != pkg)
                    val preSensitive = hitsSensitive || (cachedNode?.sensitive == true)
                    val (postLabel, postSensitive) = svc.inspectPointTarget(x.toFloat(), y.toFloat(), displayId)
                    val prevSensWord = SafetyGate.sensitiveActionHit(gateLabel)
                    val postSensWord = SafetyGate.sensitiveActionHit(postLabel)
                    val newSensitiveAppeared = (postSensitive && !preSensitive) ||
                        (postSensWord != null && postSensWord != prevSensWord)
                    if (SafetyGate.isPackageBlocked(postPkg) ||
                        SafetyGate.isSystemWriteBlocked(postPkg) ||
                        postBlockedWin != null ||
                        appSwappedDuringConfirm ||
                        newSensitiveAppeared
                    ) {
                        return JSONObject().put("ok", false).put("blocked", true).put("reason", "foreground_changed_or_stopped")
                    }
                }
                val dur = if (isLong) args.optLong("durationMs", 650L).coerceIn(400L, 1800L) else 35L
                staleMainHudWrite(tool, displayId, turnId)?.let { return it }
                var tapRes = if (displayId != Display.DEFAULT_DISPLAY) {
                    VirtualDisplayController.injectTap(
                        x.toFloat(), y.toFloat(), dur, elemLabel, expectedDisplayId = displayId, expectedFrame = inputFrame
                    ).apply {
                        if (!elemLabel.isNullOrBlank()) put("label", elemLabel)
                    }
                } else {
                    svc.executeTapGesture(x.toFloat(), y.toFloat(), dur, elemLabel, displayId = displayId,
                        canWriteMain = mainHudWriteGuard(tool, displayId, turnId)).apply {
                        if (!elemLabel.isNullOrBlank()) put("label", elemLabel)
                    }
                }
                if (!tapRes.optBoolean("ok", false) &&
                    MainHudPauseGeneration.canRetryGesture(tapRes.optString("reason"), tapRes.optBoolean("blocked")) &&
                    displayId == Display.DEFAULT_DISPLAY &&
                    !SafetyGate.isEmergencyStoppedForCall(turnId) &&
                    AdbPrivilegeController.activePrivilegeChannel() != "none"
                ) {
                    staleMainHudWrite(tool, displayId, turnId)?.let { return it }
                    val xi = x.toInt()
                    val yi = y.toInt()
                    val cmd = if (isLong) "input swipe $xi $yi $xi $yi $dur" else "input tap $xi $yi"
                    val canWrite = mainHudWriteGuard(tool, displayId, turnId)
                    val tapOverlay = PhoneOverlayController.getInstance(context)
                    val dodgedHud = tapOverlay.beginGestureAvoidance(x.toFloat(), y.toFloat())
                    val shRes = try {
                        if (dodgedHud) runCatching { Thread.sleep(24L) }
                        AdbPrivilegeController.execPrivilegedShellSync(cmd, timeoutMs = 4_000L) {
                            svc.permitsMainGesture(x.toFloat(), y.toFloat()) && canWrite?.invoke() == true
                        }
                    } finally {
                        if (dodgedHud) tapOverlay.endGestureAvoidance()
                    }
                    fencedTransportResult(shRes, tool, displayId, turnId)?.let { return it }
                    if (shRes.ok) {
                        tapRes = JSONObject()
                            .put("ok", true)
                            .put("x", x)
                            .put("y", y)
                            .put("via", shRes.channel)
                            .apply { if (!elemLabel.isNullOrBlank()) put("label", elemLabel) }
                    }
                }
                val wantObserve = args.optBoolean("observe", true)
                if (wantObserve && tapRes.optBoolean("ok", false)) {
                    attachPostActionObservation(
                        target = tapRes,
                        svc = svc,
                        displayId = displayId,
                        minWaitMs = if (isLong) 140L else 95L,
                        quietMs = 120L,
                        maxWaitMs = 560L,
                        includeScreenshot = args.optBoolean("includeScreenshot", false)
                    )
                }
                tapRes
            }
            "phone_scroll" -> {
                val svc = requireAccessibilityOrAutoHeal(tool) ?: return accessibilityMissingError()
                val nodeId = args.optCleanString("nodeId", "").trim().ifBlank { null }
                val cachedNode = nodeId?.let { svc.getCachedNode(it) }
                val displayId = requireTargetDisplayId(args, fixedDisplayId, sessionId, turnId, cachedNodeDisplayId = cachedNode?.displayId) {
                    return it
                }
                val inputFrame = requireInputFrame(displayId) { return it }
                val blockedMultiWin = svc.findBlockedVisibleWindowPackage(ignoreSelf = true, displayId = displayId)
                if (blockedMultiWin != null) {
                    SafetyGate.recordAudit(tool, blockedMultiWin, false, "blocked_sensitive_package")
                    return JSONObject().put("ok", false).put("blocked", true).put("reason", "blocked_sensitive_package")
                        .put("blockedPackage", blockedMultiWin)
                }
                val direction = args.optCleanString("direction", "down").trim().lowercase()
                val pages = args.optDouble("pages", 0.75).coerceIn(0.25, 2.5)
                val pkg = svc.currentForegroundPackage(displayId)
                val appLabel = svc.resolveAppLabel(pkg) ?: (pkg ?: "当前应用")
                val dirLabel = when (direction) {
                    "up", "u" -> "向上滚动"
                    "down", "d" -> "向下滚动"
                    "left", "l" -> "向左滚动"
                    "right", "r" -> "向右滚动"
                    else -> "滚动屏幕"
                }
                val denied = gateAndConfirm(
                    tool = tool,
                    targetPackage = pkg,
                    targetAppLabel = appLabel,
                    actionSummary = "在「$appLabel」中$dirLabel",
                    hudActionLabel = dirLabel,
                    sessionId = sessionId,
                    turnId = turnId,
                    permissionPreset = permissionPreset,
                    userApproved = userApproved,
                    displayId = displayId
                )
                if (denied != null) return denied
                val repeats = kotlin.math.ceil(pages).toInt().coerceIn(1, 3)
                val perSwipePages = pages / repeats
                var lastRes = JSONObject().put("ok", true)
                for (step in 0 until repeats) {
                    staleMainHudWrite(tool, displayId, turnId)?.let { return it }
                    if (SafetyGate.isEmergencyStopped()) break
                    val vec = svc.computeScrollVectors(direction, perSwipePages, nodeId, displayId)
                    lastRes = if (displayId != Display.DEFAULT_DISPLAY) {
                        VirtualDisplayController.injectSwipe(
                            vec[0], vec[1], vec[2], vec[3], durationMs = 230L,
                            expectedDisplayId = displayId, expectedFrame = inputFrame
                        )
                    } else {
                        svc.executeSwipeGesture(vec[0], vec[1], vec[2], vec[3], durationMs = 230L, displayId = displayId,
                            canWriteMain = mainHudWriteGuard(tool, displayId, turnId))
                    }
                    if (!lastRes.optBoolean("ok", false)) break
                    if (step + 1 < repeats) runCatching { Thread.sleep(110L) }
                }
                lastRes.put("direction", direction).put("pages", pages)
                if (args.optBoolean("observe", true) && lastRes.optBoolean("ok", false)) {
                    attachPostActionObservation(
                        target = lastRes,
                        svc = svc,
                        displayId = displayId,
                        minWaitMs = 150L,
                        quietMs = 130L,
                        maxWaitMs = 620L
                    )
                }
                lastRes
            }
            "phone_swipe" -> {
                val svc = requireAccessibilityOrAutoHeal(tool) ?: return accessibilityMissingError()
                val displayId = requireTargetDisplayId(args, fixedDisplayId, sessionId, turnId) { return it }
                val inputFrame = requireInputFrame(displayId) { return it }
                val blockedMultiWin = svc.findBlockedVisibleWindowPackage(ignoreSelf = true, displayId = displayId)
                if (blockedMultiWin != null) {
                    SafetyGate.recordAudit(tool, blockedMultiWin, false, "blocked_sensitive_package")
                    return JSONObject().put("ok", false).put("blocked", true).put("reason", "blocked_sensitive_package")
                        .put("blockedPackage", blockedMultiWin)
                }
                val x1 = args.optDouble("x1", -1.0)
                val y1 = args.optDouble("y1", -1.0)
                val x2 = args.optDouble("x2", -1.0)
                val y2 = args.optDouble("y2", -1.0)
                val dur = args.optLong("durationMs", 240L)
                if (!x1.isFinite() || !y1.isFinite() || !x2.isFinite() || !y2.isFinite() || x1 < 0 || y1 < 0 || x2 < 0 || y2 < 0) {
                    return JSONObject().put("ok", false).put("reason", "valid non-negative finite swipe coordinates are required")
                }
                val pkg = svc.currentForegroundPackage(displayId)
                val appLabel = svc.resolveAppLabel(pkg) ?: (pkg ?: "当前应用")
                val showedPrompt = AtomicBoolean(false)
                val denied = gateAndConfirm(
                    tool = tool,
                    targetPackage = pkg,
                    targetAppLabel = appLabel,
                    actionSummary = "在「$appLabel」中滑动屏幕",
                    hudActionLabel = "滑动屏幕",
                    sessionId = sessionId,
                    turnId = turnId,
                    permissionPreset = permissionPreset,
                    userApproved = userApproved,
                    outShowedPrompt = showedPrompt,
                    displayId = displayId
                )
                if (denied != null) return denied
                if (SafetyGate.isEmergencyStopped()) {
                    return JSONObject().put("ok", false).put("blocked", true).put("reason", "foreground_changed_or_stopped")
                }
                if (showedPrompt.get()) {
                    val postPkg = svc.currentForegroundPackage(displayId)
                    val postBlockedWin = svc.findBlockedVisibleWindowPackage(ignoreSelf = true, displayId = displayId)
                    val appSwappedDuringConfirm = postPkg.isNullOrBlank() || (!pkg.isNullOrBlank() && postPkg != pkg)
                    if (SafetyGate.isPackageBlocked(postPkg) ||
                        SafetyGate.isSystemWriteBlocked(postPkg) ||
                        postBlockedWin != null ||
                        appSwappedDuringConfirm
                    ) {
                        return JSONObject().put("ok", false).put("blocked", true).put("reason", "foreground_changed_or_stopped")
                    }
                }
                staleMainHudWrite(tool, displayId, turnId)?.let { return it }
                var swipeRes = if (displayId != Display.DEFAULT_DISPLAY) {
                    VirtualDisplayController.injectSwipe(
                        x1.toFloat(), y1.toFloat(), x2.toFloat(), y2.toFloat(), dur,
                        expectedDisplayId = displayId, expectedFrame = inputFrame
                    )
                } else {
                    svc.executeSwipeGesture(x1.toFloat(), y1.toFloat(), x2.toFloat(), y2.toFloat(), dur, displayId = displayId,
                        canWriteMain = mainHudWriteGuard(tool, displayId, turnId))
                }
                if (!swipeRes.optBoolean("ok", false) &&
                    MainHudPauseGeneration.canRetryGesture(swipeRes.optString("reason"), swipeRes.optBoolean("blocked")) &&
                    displayId == Display.DEFAULT_DISPLAY &&
                    !SafetyGate.isEmergencyStoppedForCall(turnId) &&
                    AdbPrivilegeController.activePrivilegeChannel() != "none"
                ) {
                    staleMainHudWrite(tool, displayId, turnId)?.let { return it }
                    val cmd = "input swipe ${x1.toInt()} ${y1.toInt()} ${x2.toInt()} ${y2.toInt()} ${dur.coerceIn(80L, 2000L)}"
                    val canWrite = mainHudWriteGuard(tool, displayId, turnId)
                    val swipeOverlay = PhoneOverlayController.getInstance(context)
                    val dodgedHud = swipeOverlay.beginGestureAvoidance(
                        x1.toFloat(), y1.toFloat(), x2.toFloat(), y2.toFloat()
                    )
                    val shRes = try {
                        if (dodgedHud) runCatching { Thread.sleep(24L) }
                        AdbPrivilegeController.execPrivilegedShellSync(cmd, timeoutMs = 4_500L) {
                            svc.permitsMainGesture(x1.toFloat(), y1.toFloat()) && canWrite?.invoke() == true
                        }
                    } finally {
                        if (dodgedHud) swipeOverlay.endGestureAvoidance()
                    }
                    fencedTransportResult(shRes, tool, displayId, turnId)?.let { return it }
                    if (shRes.ok) {
                        swipeRes = JSONObject()
                            .put("ok", true)
                            .put("x1", x1).put("y1", y1).put("x2", x2).put("y2", y2)
                            .put("via", shRes.channel)
                    }
                }
                if (args.optBoolean("observe", true) && swipeRes.optBoolean("ok", false)) {
                    attachPostActionObservation(
                        target = swipeRes,
                        svc = svc,
                        displayId = displayId,
                        minWaitMs = 150L,
                        quietMs = 130L,
                        maxWaitMs = 620L
                    )
                }
                swipeRes
            }
            "phone_key" -> {
                val svc = requireAccessibilityOrAutoHeal(tool) ?: return accessibilityMissingError()
                val displayId = requireTargetDisplayId(args, fixedDisplayId, sessionId, turnId) { return it }
                val inputFrame = requireInputFrame(displayId) { return it }
                val action = args.optCleanString("action", "back").ifBlank { "back" }.lowercase()
                val label = when (action) {
                    "back" -> "返回上一页"
                    "home" -> "回到手机桌面"
                    "recents" -> "打开最近任务"
                    "notifications" -> "展开通知栏"
                    else -> "按系统键 $action"
                }
                val pkg = svc.currentForegroundPackage(displayId)
                val targetForCheck = if (action == "home") "system_home" else pkg
                val denied = gateAndConfirm(
                    tool = tool,
                    targetPackage = targetForCheck,
                    targetAppLabel = "系统导航",
                    actionSummary = label,
                    hudActionLabel = label,
                    sessionId = sessionId,
                    turnId = turnId,
                    permissionPreset = permissionPreset,
                    userApproved = userApproved,
                    displayId = displayId
                )
                if (denied != null) return denied
                staleMainHudWrite(tool, displayId, turnId)?.let { return it }
                val res = if (inputFrame != null) {
                    VirtualDisplayController.injectSystemKey(action, expectedDisplayId = displayId, expectedFrame = inputFrame)
                } else svc.executeSystemAction(action, displayId = displayId, canWriteMain = mainHudWriteGuard(tool, displayId, turnId))
                if (args.optBoolean("observe", true) && res.optBoolean("ok", false)) {
                    attachPostActionObservation(
                        target = res,
                        svc = svc,
                        displayId = displayId,
                        minWaitMs = 130L,
                        quietMs = 120L,
                        maxWaitMs = 580L
                    )
                }
                res
            }
            "phone_type" -> {
                val svc = requireAccessibilityOrAutoHeal(tool) ?: return accessibilityMissingError()
                val nodeId = args.optCleanString("nodeId", "").trim().ifBlank { null }
                val cachedNode = nodeId?.let { svc.getCachedNode(it) }
                val displayId = requireTargetDisplayId(args, fixedDisplayId, sessionId, turnId, cachedNodeDisplayId = cachedNode?.displayId) {
                    return it
                }
                val inputFrame = requireInputFrame(displayId) { return it }
                val blockedMultiWin = svc.findBlockedVisibleWindowPackage(ignoreSelf = true, displayId = displayId)
                if (blockedMultiWin != null) {
                    SafetyGate.recordAudit(tool, blockedMultiWin, false, "blocked_sensitive_package")
                    return JSONObject().put("ok", false).put("blocked", true).put("reason", "blocked_sensitive_package")
                        .put("blockedPackage", blockedMultiWin)
                }
                val text = args.optCleanString("text", "")
                val pkg = svc.currentForegroundPackage(displayId)
                val appLabel = svc.resolveAppLabel(pkg) ?: (pkg ?: "当前应用")
                val targetX = cachedNode?.cx?.toDouble() ?: args.optDouble("x", -1.0)
                val targetY = cachedNode?.cy?.toDouble() ?: args.optDouble("y", -1.0)
                val hasExplicitTarget = nodeId != null || (targetX.isFinite() && targetY.isFinite() && targetX >= 0.0 && targetY >= 0.0)
                val (_, focusedSensitive, focusedLabel) = svc.inspectFocusedInput(displayId = displayId, nodeId = nodeId)
                val (pointLabel, pointSensitive) = if (hasExplicitTarget && cachedNode == null) {
                    svc.inspectPointTarget(targetX.toFloat(), targetY.toFloat(), displayId)
                } else {
                    Pair(cachedNode?.label, cachedNode?.sensitive == true)
                }
                val sensitive = focusedSensitive || pointSensitive
                val fieldLabel = listOfNotNull(focusedLabel, pointLabel).distinct().joinToString(" ").ifBlank { null }
                val preview = if (text.length > 48) text.take(48) + "…" else text
                val submit = args.optBoolean("submit", false)
                val showedPrompt = AtomicBoolean(false)
                val denied = gateAndConfirm(
                    tool = tool,
                    targetPackage = pkg,
                    targetAppLabel = appLabel,
                    actionSummary = "在「$appLabel」中输入：\"$preview\"",
                    hudActionLabel = "输入「${if (text.length > 14) text.take(14) + "…" else text}」",
                    sessionId = sessionId,
                    turnId = turnId,
                    permissionPreset = permissionPreset,
                    targetLabel = fieldLabel,
                    isSensitiveTarget = sensitive,
                    userApproved = userApproved,
                    outShowedPrompt = showedPrompt,
                    displayId = displayId
                )
                if (denied != null) return denied
                if (SafetyGate.isEmergencyStopped()) {
                    return JSONObject().put("ok", false).put("blocked", true).put("reason", "foreground_changed_or_stopped")
                }
                if (showedPrompt.get()) {
                    val postPkg = svc.currentForegroundPackage(displayId)
                    val postBlockedWin = svc.findBlockedVisibleWindowPackage(ignoreSelf = true, displayId = displayId)
                    val appSwappedDuringConfirm = postPkg.isNullOrBlank() || (!pkg.isNullOrBlank() && postPkg != pkg)
                    val (_, postSensitive, postFieldLabel) = svc.inspectFocusedInput(displayId = displayId, nodeId = nodeId)
                    val prevSensWord = SafetyGate.sensitiveActionHit(fieldLabel)
                    val postSensWord = SafetyGate.sensitiveActionHit(postFieldLabel)
                    val newSensitiveAppeared = (postSensitive && !sensitive) ||
                        (postSensWord != null && postSensWord != prevSensWord)
                    if (SafetyGate.isPackageBlocked(postPkg) ||
                        SafetyGate.isSystemWriteBlocked(postPkg) ||
                        postBlockedWin != null ||
                        appSwappedDuringConfirm ||
                        newSensitiveAppeared
                    ) {
                        return JSONObject().put("ok", false).put("blocked", true).put("reason", "foreground_changed_or_stopped")
                    }
                }
                if (displayId != Display.DEFAULT_DISPLAY) {
                    VirtualDisplayMonitorOverlay.peekInstance()?.showTypeFx(preview)
                } else {
                    overlay.showTypeFx(preview)
                }
                staleMainHudWrite(tool, displayId, turnId)?.let { return it }
                var typeRes = svc.executeType(text, submit = submit, nodeId = nodeId, displayId = displayId, virtualFrame = inputFrame,
                    canWriteMain = mainHudWriteGuard(tool, displayId, turnId))
                // Codex-style smart target focus: if direct setText didn't find a focused field and the caller
                // provided nodeId or (x, y), tap to focus the field and immediately retry setText in ONE turn!
                if (!typeRes.optBoolean("ok", false) &&
                    typeRes.optString("reason") == "no_editable_field_focused" &&
                    hasExplicitTarget &&
                    targetX.isFinite() && targetY.isFinite() && targetX >= 0.0 && targetY >= 0.0
                ) {
                    val focus = if (displayId != Display.DEFAULT_DISPLAY) {
                        VirtualDisplayController.injectTap(
                            targetX.toFloat(), targetY.toFloat(), 35L, fieldLabel,
                            expectedDisplayId = displayId, expectedFrame = inputFrame
                        )
                    } else {
                        staleMainHudWrite(tool, displayId, turnId)?.let { return it }
                        svc.executeTapGesture(targetX.toFloat(), targetY.toFloat(), 35L, fieldLabel, displayId = displayId,
                            canWriteMain = mainHudWriteGuard(tool, displayId, turnId))
                    }
                    if (!focus.optBoolean("ok", false)) return focus
                    svc.awaitUiSettled(displayId = displayId, minWaitMs = 90L, quietMs = 80L, maxWaitMs = 300L)
                    staleMainHudWrite(tool, displayId, turnId)?.let { return it }
                    typeRes = svc.executeType(text, submit = submit, nodeId = nodeId, displayId = displayId, virtualFrame = inputFrame,
                    canWriteMain = mainHudWriteGuard(tool, displayId, turnId))
                }
                if (args.optBoolean("observe", true) && typeRes.optBoolean("ok", false)) {
                    attachPostActionObservation(
                        target = typeRes,
                        svc = svc,
                        displayId = displayId,
                        minWaitMs = if (submit) 150L else 85L,
                        quietMs = 120L,
                        maxWaitMs = if (submit) 650L else 420L
                    )
                }
                typeRes
            }
            "phone_open" -> {
                val rawPkg = args.optCleanString("package", "").trim()
                val rawAppName = args.optCleanString("appName", "").ifBlank { args.optCleanString("name", "") }.trim()
                val url = args.optCleanString("url", "").trim()
                val displayId = requireTargetDisplayId(args, fixedDisplayId, sessionId, turnId, allowStartingVirtual = true) { return it }
                val wantObserve = args.optBoolean("observe", true)
                val wantShot = args.optBoolean("includeScreenshot", false)
                if (url.isNotEmpty() && rawPkg.isEmpty() && rawAppName.isEmpty()) {
                    val parsed = runCatching { url.toUri() }.getOrNull()
                    val scheme = parsed?.scheme?.lowercase()
                    if (scheme != "http" && scheme != "https") {
                        return JSONObject().put("ok", false).put("blocked", true).put("reason", "disallowed_url_scheme")
                    }
                    val intent = Intent(Intent.ACTION_VIEW, parsed)
                    val matchedPkgs = runCatching {
                        context.packageManager.queryIntentActivities(intent, 0)
                            .mapNotNull { it.activityInfo?.packageName }
                            .distinct()
                    }.getOrDefault(emptyList())
                    val blockedTarget = matchedPkgs.firstOrNull { SafetyGate.isPackageBlocked(it) }
                    if (blockedTarget != null) {
                        SafetyGate.recordAudit(tool, blockedTarget, false, "blocked_sensitive_url_target")
                        return JSONObject()
                            .put("ok", false)
                            .put("blocked", true)
                            .put("reason", "blocked_sensitive_package")
                            .put("hint", "该链接可能唤起受保护的金融/支付应用（$blockedTarget），已禁止自动打开。")
                    }
                    val resolvedPkg = context.packageManager.resolveActivity(intent, 0)?.activityInfo?.packageName
                        ?: return JSONObject().put("ok", false).put("reason", "no_browser_found")
                    if (displayId != Display.DEFAULT_DISPLAY && resolvedPkg !in matchedPkgs) {
                        return JSONObject().put("ok", false).put("reason", "virtual_url_handler_unconfirmed")
                            .put("hint", "虚拟屏打开链接需要一个明确的默认浏览器；未切到主屏。")
                    }
                    val everyWriteTarget = matchedPkgs.firstOrNull { SafetyGate.isConfirmEveryWritePackage(it) }
                    val gateTargetPkg = everyWriteTarget ?: resolvedPkg
                    val gateAppLabel = if (everyWriteTarget != null) {
                        GrassBagAccessibilityService.current()?.resolveAppLabel(everyWriteTarget) ?: everyWriteTarget
                    } else {
                        "浏览器"
                    }
                    val denied = gateAndConfirm(
                        tool = tool,
                        targetPackage = gateTargetPkg,
                        targetAppLabel = gateAppLabel,
                        actionSummary = "打开链接：$url",
                        hudActionLabel = "打开网页链接",
                        sessionId = sessionId,
                        turnId = turnId,
                        permissionPreset = permissionPreset,
                        userApproved = userApproved,
                        displayId = displayId
                    )
                    if (denied != null) return denied
                    val openRes = if (displayId != Display.DEFAULT_DISPLAY) {
                        VirtualDisplayController.launchOnVirtualDisplay(
                            context = context,
                            expectedDisplayId = displayId,
                            intent = intent.setPackage(resolvedPkg),
                            expectedPackage = resolvedPkg,
                            appLabel = "浏览器",
                            opened = url,
                            isUrl = true,
                            ownsLaunch = virtualOpenGuard(sessionId, turnId, displayId)
                        )
                    } else {
                        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        val launchCtx: Context = GrassBagAccessibilityService.current() ?: context
                        staleMainHudWrite(tool, displayId, turnId)?.let { return it }
                        val err = runCatching { openOnMain(launchCtx, intent) }.exceptionOrNull()
                        if (err != null) JSONObject().put("ok", false).put("reason", "activity_launch_failed:${err.message}")
                        else JSONObject().put("ok", true).put("opened", url).put("resolvedPackage", resolvedPkg)
                    }
                    showVirtualOpenFailure(displayId, openRes)
                    if (wantObserve && openRes.optBoolean("ok", false)) {
                        GrassBagAccessibilityService.current()?.let { svc ->
                            attachPostActionObservation(
                                target = openRes,
                                svc = svc,
                                displayId = displayId,
                                expectedPackage = resolvedPkg,
                                minWaitMs = 240L,
                                quietMs = 150L,
                                maxWaitMs = 1_600L,
                                disableDiff = true,
                                includeScreenshot = wantShot
                            )
                        }
                    }
                    return openRes
                }
                val resolved = resolveAppByNameOrPackage(rawPkg, rawAppName)
                    ?: return JSONObject()
                        .put("ok", false)
                        .put("reason", "target_app_not_found")
                        .put("hint", "未找到对应应用「${rawAppName.ifBlank { rawPkg }}」，请先调用 phone_apps 查看设备已安装应用及其准确包名。")
                val (resolvedPkg, resolvedLabel) = resolved
                val denied = gateAndConfirm(
                    tool = tool,
                    targetPackage = resolvedPkg,
                    targetAppLabel = resolvedLabel,
                    actionSummary = "打开应用「$resolvedLabel」",
                    hudActionLabel = "打开「$resolvedLabel」",
                    sessionId = sessionId,
                    turnId = turnId,
                    permissionPreset = permissionPreset,
                    userApproved = userApproved,
                    displayId = displayId
                )
                if (denied != null) return denied
                val openRes = if (displayId != Display.DEFAULT_DISPLAY) {
                    val launchIntent = context.packageManager.getLaunchIntentForPackage(resolvedPkg)
                        ?: return JSONObject().put("ok", false).put("reason", "launch_intent_missing")
                    VirtualDisplayController.launchOnVirtualDisplay(
                        context = context,
                        expectedDisplayId = displayId,
                        intent = launchIntent,
                        expectedPackage = resolvedPkg,
                        appLabel = resolvedLabel,
                        opened = resolvedLabel,
                        ownsLaunch = virtualOpenGuard(sessionId, turnId, displayId)
                    )
                } else {
                    val intent = context.packageManager.getLaunchIntentForPackage(resolvedPkg)
                        ?: return JSONObject().put("ok", false).put("reason", "launch_intent_missing")
                    intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    val launchCtx: Context = GrassBagAccessibilityService.current() ?: context
                    staleMainHudWrite(tool, displayId, turnId)?.let { return it }
                    val launchErr = runCatching { openOnMain(launchCtx, intent) }.exceptionOrNull()
                    if (launchErr != null) {
                        val comp = intent.component?.flattenToShortString()
                        if (comp != null && AdbPrivilegeController.activePrivilegeChannel() != "none") {
                            staleMainHudWrite(tool, displayId, turnId)?.let { return it }
                            val sh = AdbPrivilegeController.execPrivilegedShellSync("am start --display 0 -n ${shellQuote(comp)}",
                                timeoutMs = 5_000L, beforeDispatch = mainHudWriteGuard(tool, displayId, turnId))
                            fencedTransportResult(sh, tool, displayId, turnId)?.let { return it }
                            if (sh.ok) {
                                JSONObject().put("ok", true).put("opened", resolvedLabel).put("resolvedPackage", resolvedPkg).put("via", sh.channel)
                            } else {
                                JSONObject().put("ok", false).put("reason", "activity_launch_failed:${launchErr.message ?: launchErr.javaClass.simpleName}")
                            }
                        } else {
                            JSONObject().put("ok", false).put("reason", "activity_launch_failed:${launchErr.message ?: launchErr.javaClass.simpleName}")
                        }
                    } else {
                        JSONObject().put("ok", true).put("opened", resolvedLabel).put("resolvedPackage", resolvedPkg)
                    }
                }
                showVirtualOpenFailure(displayId, openRes)
                if (wantObserve && openRes.optBoolean("ok", false)) {
                    GrassBagAccessibilityService.current()?.let { svc ->
                        attachPostActionObservation(
                            target = openRes,
                            svc = svc,
                            displayId = displayId,
                            expectedPackage = resolvedPkg,
                            minWaitMs = 240L,
                            quietMs = 140L,
                            maxWaitMs = 1_650L,
                            disableDiff = true,
                            includeScreenshot = wantShot
                        )
                    }
                }
                openRes
            }
            "phone_intent" -> {
                val kind = args.optCleanString("kind", "").trim()
                val supportedKinds = setOf("alarm", "timer", "share", "navigation", "calendar")
                if (kind !in supportedKinds) {
                    return JSONObject()
                        .put("ok", false)
                        .put("reason", "unsupported_intent_kind")
                        .put("hint", "不支持的系统快捷动作类型：$kind（支持 alarm / timer / share / navigation / calendar）")
                }
                val requestedDisplay = args.optCleanString("display", "auto")
                fun unavailableOnVirtual() = JSONObject()
                    .put("ok", false)
                    .put("blocked", true)
                    .put("reason", "system_intent_requires_main_display")
                    .put("hint", "系统快捷动作只支持主屏模式。本次未启动系统动作，也没有自动切到主屏。")
                if (SafetyGate.displayTurns.virtualTarget(sessionId, turnId) != null ||
                    !VirtualDisplayController.permitsMainOnlySystemIntent(requestedDisplay, fixedDisplayId)
                ) {
                    return unavailableOnVirtual()
                }
                val navDest = args.optCleanString("query", "").ifBlank { args.optCleanString("destination", "") }.trim()
                if (kind == "navigation" && navDest.isEmpty()) {
                    return JSONObject()
                        .put("ok", false)
                        .put("reason", "destination_required")
                        .put("hint", "地图导航需要提供目的地 query 或 destination 参数。")
                }
                val calTitle = args.optCleanString("title", "")
                    .ifBlank { args.optCleanString("label", "") }
                    .ifBlank { "GrassBag 日程" }
                val summary = when (kind) {
                    "alarm" -> "设置闹钟 ${args.optInt("hour", 8)}:${args.optInt("minute", 0).toString().padStart(2, '0')}"
                    "timer" -> "启动计时器 ${args.optInt("seconds", 60)} 秒"
                    "share" -> "调用系统分享文本"
                    "navigation" -> "打开地图导航：$navDest"
                    "calendar" -> "新建系统日程：$calTitle"
                    else -> "执行系统快捷动作：$kind"
                }
                val denied = gateAndConfirm(
                    tool = tool,
                    targetPackage = "system_intent_$kind",
                    targetAppLabel = "系统快捷指令",
                    actionSummary = summary,
                    hudActionLabel = summary,
                    sessionId = sessionId,
                    turnId = turnId,
                    permissionPreset = permissionPreset,
                    userApproved = userApproved
                )
                if (denied != null) return denied
                val launchCtx: Context = GrassBagAccessibilityService.current() ?: context
                fun launchMainOnly(intent: Intent, result: JSONObject): JSONObject =
                    // The approval wait above may outlive a mode switch. The
                    // second check and dispatch are atomic with virtual selection.
                    VirtualDisplayController.dispatchMainOnlySystemIntent(requestedDisplay, fixedDisplayId) {
                        if (SafetyGate.displayTurns.virtualTarget(sessionId, turnId) != null) return@dispatchMainOnlySystemIntent unavailableOnVirtual()
                        staleMainHudWrite(tool, Display.DEFAULT_DISPLAY, turnId) ?: run {
                            launchCtx.startActivity(intent)
                            result
                        }
                    } ?: unavailableOnVirtual()
                runCatching {
                    when (kind) {
                        "alarm" -> {
                            val intent = Intent(AlarmClock.ACTION_SET_ALARM).apply {
                                putExtra(AlarmClock.EXTRA_HOUR, args.optInt("hour", 8))
                                putExtra(AlarmClock.EXTRA_MINUTES, args.optInt("minute", 0))
                                putExtra(AlarmClock.EXTRA_MESSAGE, args.optCleanString("label", "GrassBag 闹钟").ifBlank { "GrassBag 闹钟" })
                                putExtra(AlarmClock.EXTRA_SKIP_UI, false)
                                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            }
                            launchMainOnly(intent, JSONObject().put("ok", true).put("kind", "alarm"))
                        }
                        "timer" -> {
                            val intent = Intent(AlarmClock.ACTION_SET_TIMER).apply {
                                putExtra(AlarmClock.EXTRA_LENGTH, args.optInt("seconds", 60))
                                putExtra(AlarmClock.EXTRA_MESSAGE, args.optCleanString("label", "GrassBag 计时器").ifBlank { "GrassBag 计时器" })
                                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            }
                            launchMainOnly(intent, JSONObject().put("ok", true).put("kind", "timer"))
                        }
                        "share" -> {
                            val text = args.optCleanString("text", "").ifBlank { args.optCleanString("label", "") }
                            val intent = Intent(Intent.ACTION_SEND).apply {
                                type = "text/plain"
                                putExtra(Intent.EXTRA_TEXT, text)
                                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            }
                            launchMainOnly(
                                Intent.createChooser(intent, "分享").addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                                JSONObject().put("ok", true).put("kind", "share")
                            )
                        }
                        "navigation" -> {
                            if (navDest.isEmpty()) {
                                JSONObject().put("ok", false).put("reason", "destination_required")
                            } else {
                                val uri = "geo:0,0?q=${Uri.encode(navDest)}".toUri()
                                val intent = Intent(Intent.ACTION_VIEW, uri).apply {
                                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                }
                                launchMainOnly(
                                    intent,
                                    JSONObject().put("ok", true).put("kind", "navigation").put("query", navDest)
                                )
                            }
                        }
                        "calendar" -> {
                            val intent = Intent(Intent.ACTION_INSERT).apply {
                                data = "content://com.android.calendar/events".toUri()
                                putExtra("title", calTitle)
                                putExtra("description", args.optCleanString("description", ""))
                                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            }
                            launchMainOnly(intent, JSONObject().put("ok", true).put("kind", "calendar"))
                        }
                        else -> JSONObject().put("ok", false).put("reason", "unsupported_intent_kind")
                    }
                }.getOrElse { err ->
                    JSONObject().put("ok", false).put("reason", "intent_launch_failed:${err.message ?: err.javaClass.simpleName}")
                }
            }
            "phone_handoff" -> {
                val message = args.optCleanString("message", "").ifBlank { "请手动完成当前敏感步骤，完成后点击继续" }
                val displayId = requireTargetDisplayId(args, fixedDisplayId, sessionId, turnId) { return it }
                val frame = requireInputFrame(displayId) { return it }
                SafetyGate.beginTurn(turnId, sessionId, virtual = frame != null, displayId = displayId)
                onEvent("phone_handoff", mapOf("message" to message))
                val svc = GrassBagAccessibilityService.current()
                val appLabel = svc?.resolveAppLabel(svc.currentForegroundPackage(displayId))
                val decision = overlay.handoff(message = message, appLabel = appLabel, timeoutMs = 180_000L)
                when (decision) {
                    PhoneOverlayController.HandoffDecision.CONTINUE -> {
                        if (frame != null && !VirtualDisplayController.isInputFrameCurrent(frame)) {
                            return VirtualDisplayController.inputFrameError(displayId)
                        }
                        JSONObject().put("ok", true).put("handedOff", true).put("userCompleted", true).put("message", message)
                    }
                    PhoneOverlayController.HandoffDecision.STOP -> {
                        JSONObject().put("ok", false).put("blocked", true).put("reason", "user_stopped_during_handoff")
                    }
                    PhoneOverlayController.HandoffDecision.TIMEOUT -> {
                        JSONObject().put("ok", false).put("reason", "handoff_timeout")
                    }
                    PhoneOverlayController.HandoffDecision.UNAVAILABLE -> {
                        JSONObject()
                            .put("ok", false)
                            .put("blocked", true)
                            .put("reason", "overlay_unavailable")
                            .put("hint", "无法显示人工接管悬浮卡片。请先在「设置 → 权限管理」开启无障碍服务或悬浮窗权限后重试。")
                    }
                }
            }
            "phone_return_app" -> {
                val summary = args.optCleanString("summary", "").trim()
                val steps = overlay.currentStepCount()
                SafetyGate.endTurn(sessionId, turnId)
                overlay.showCompletionAndReturn(
                    summary = summary,
                    reason = "completed",
                    autoReturn = true
                )
                onEvent("phone_turn_end", mapOf(
                    "sessionId" to (sessionId ?: ""),
                    "reason" to "completed",
                    "summary" to summary,
                    "autoReturn" to true,
                    "stepsCount" to steps,
                    "appLabel" to overlay.currentAppLabel()
                ))
                JSONObject().put("ok", true).put("returned", true)
            }
            "phone_shell" -> {
                val cmd = args.optCleanString("command", "").ifBlank { args.optCleanString("cmd", "") }.trim()
                if (cmd.isEmpty()) {
                    return JSONObject().put("ok", false).put("reason", "empty_command")
                }
                val svc = GrassBagAccessibilityService.current()
                val fgPkg = svc?.currentForegroundPackage()
                val blockedWin = svc?.findBlockedVisibleWindowPackage(ignoreSelf = true)
                if (SafetyGate.isPackageBlocked(fgPkg) || blockedWin != null) {
                    return JSONObject().put("ok", false).put("blocked", true).put("reason", "blocked_sensitive_package")
                }
                val denied = gateAndConfirm(
                    tool = tool,
                    targetPackage = fgPkg ?: "shell",
                    targetAppLabel = "本机特权 Shell",
                    actionSummary = "执行特权指令：${cmd.take(64)}",
                    hudActionLabel = "执行系统指令",
                    sessionId = sessionId,
                    turnId = turnId,
                    permissionPreset = permissionPreset,
                    isSensitiveTarget = true,
                    userApproved = userApproved
                )
                if (denied != null) return denied
                val shRes = AdbPrivilegeController.execPrivilegedShellSync(cmd, timeoutMs = 20_000L)
                JSONObject()
                    .put("ok", shRes.ok)
                    .put("exitCode", shRes.exitCode)
                    .put("stdout", shRes.stdout)
                    .put("stderr", shRes.stderr)
                    .put("channel", shRes.channel)
                    .apply { if (shRes.error != null) put("error", shRes.error) }
            }
            else -> JSONObject().put("ok", false).put("reason", "unknown_tool:$tool")
        }
    }

    companion object {
        private const val MAX_HTTP_BODY_BYTES = 2L * 1024L * 1024L

        internal fun shellQuote(arg: String): String =
            "'" + arg.replace("'", "'\\''") + "'"

        fun constantTimeEquals(a: String, b: String): Boolean =
            MessageDigest.isEqual(a.toByteArray(Charsets.UTF_8), b.toByteArray(Charsets.UTF_8))

        data class SimpleHttpRequest(
            val method: String,
            val path: String,
            val headers: Map<String, String>,
            val body: String
        )

        fun readHttpRequest(input: BufferedInputStream): SimpleHttpRequest? {
            val headerBytes = ArrayList<Byte>(512)
            var matched = 0
            while (true) {
                val b = input.read()
                if (b == -1) return null
                headerBytes.add(b.toByte())
                matched = when {
                    (matched == 0 || matched == 2) && b == '\r'.code -> matched + 1
                    (matched == 1 || matched == 3) && b == '\n'.code -> matched + 1
                    b == '\r'.code -> 1
                    else -> 0
                }
                if (matched == 4) break
                if (headerBytes.size > 32768) return null
            }
            val headerStr = String(headerBytes.toByteArray(), Charsets.UTF_8)
            val lines = headerStr.split("\r\n")
            val first = lines.firstOrNull()?.split(" ") ?: return null
            if (first.size < 2) return null
            val headers = HashMap<String, String>()
            for (i in 1 until lines.size) {
                val idx = lines[i].indexOf(':')
                if (idx > 0) {
                    headers[lines[i].substring(0, idx).trim().lowercase()] =
                        lines[i].substring(idx + 1).trim()
                }
            }
            val rawLenHeader = headers["content-length"]
            val rawLenLong = if (rawLenHeader != null) {
                rawLenHeader.toLongOrNull() ?: throw IllegalArgumentException("invalid_content_length")
            } else {
                null
            }
            if (rawLenLong != null && (rawLenLong < 0L || rawLenLong > MAX_HTTP_BODY_BYTES)) {
                throw IllegalArgumentException("payload_too_large")
            }
            val bodyStr = if (headers["transfer-encoding"]?.contains("chunked", ignoreCase = true) == true) {
                val out = java.io.ByteArrayOutputStream()
                val scratch = ByteArray(8192)
                while (true) {
                    val lineBytes = ArrayList<Byte>(16)
                    var gotNewline = false
                    while (true) {
                        val ch = input.read()
                        if (ch == -1) break
                        if (ch == '\n'.code) {
                            gotNewline = true
                            break
                        }
                        if (ch != '\r'.code) {
                            if (lineBytes.size >= 128) throw IllegalArgumentException("chunk_header_too_long")
                            lineBytes.add(ch.toByte())
                        }
                    }
                    if (!gotNewline && lineBytes.isEmpty()) {
                        throw java.io.EOFException("unexpected_eof_in_chunk_header")
                    }
                    val sizeHex = String(lineBytes.toByteArray(), Charsets.US_ASCII).substringBefore(';').trim()
                    val chunkSizeLong = sizeHex.toLongOrNull(16)
                        ?: throw IllegalArgumentException("invalid_chunk_size")
                    if (chunkSizeLong < 0L) throw IllegalArgumentException("invalid_chunk_size")
                    if (chunkSizeLong == 0L) break
                    if (chunkSizeLong > MAX_HTTP_BODY_BYTES ||
                        out.size().toLong() > MAX_HTTP_BODY_BYTES - chunkSizeLong
                    ) {
                        throw IllegalArgumentException("payload_too_large")
                    }
                    var remaining = chunkSizeLong.toInt()
                    while (remaining > 0) {
                        val want = minOf(remaining, scratch.size)
                        val n = input.read(scratch, 0, want)
                        if (n <= 0) throw java.io.EOFException("unexpected_eof_in_chunk_body")
                        out.write(scratch, 0, n)
                        remaining -= n
                    }
                    val cr = input.read()
                    val lf = if (cr == '\r'.code) input.read() else cr
                    if (cr == -1 || lf == -1) throw java.io.EOFException("unexpected_eof_after_chunk")
                }
                String(out.toByteArray(), Charsets.UTF_8)
            } else {
                val contentLength = (rawLenLong ?: 0L).toInt()
                val out = java.io.ByteArrayOutputStream(minOf(contentLength, 65536))
                val scratch = ByteArray(8192)
                var remaining = contentLength
                while (remaining > 0) {
                    val n = input.read(scratch, 0, minOf(remaining, scratch.size))
                    if (n <= 0) throw java.io.EOFException("unexpected_eof_in_body")
                    out.write(scratch, 0, n)
                    remaining -= n
                }
                String(out.toByteArray(), Charsets.UTF_8)
            }
            return SimpleHttpRequest(
                method = first[0],
                path = first[1].substringBefore('?'),
                headers = headers,
                body = bodyStr
            )
        }

        fun writeJson(out: OutputStream, status: Int, json: JSONObject) {
            val payload = json.toString().toByteArray(Charsets.UTF_8)
            val reason = when (status) {
                200 -> "OK"
                401 -> "Unauthorized"
                403 -> "Forbidden"
                404 -> "Not Found"
                else -> "Error"
            }
            val head = "HTTP/1.1 $status $reason\r\n" +
                "Content-Type: application/json; charset=utf-8\r\n" +
                "Content-Length: ${payload.size}\r\n" +
                "Connection: close\r\n\r\n"
            out.write(head.toByteArray(Charsets.US_ASCII))
            out.write(payload)
            out.flush()
        }
    }
}
