package dev.grassbag.grassbag

import android.app.Activity
import android.app.AlarmManager
import android.app.Notification
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.database.Cursor
import android.database.MatrixCursor
import android.os.Build
import android.os.Bundle
import android.os.CancellationSignal
import android.os.ParcelFileDescriptor
import android.os.StatFs
import android.os.storage.StorageManager
import android.provider.DocumentsContract.Document
import android.provider.DocumentsContract.Root
import android.provider.DocumentsProvider
import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification
import android.service.quicksettings.Tile
import android.service.quicksettings.TileService
import android.util.Log
import android.webkit.MimeTypeMap
import androidx.core.app.RemoteInput
import androidx.core.content.edit
import androidx.core.service.quicksettings.PendingIntentActivityWrapper
import androidx.core.service.quicksettings.TileServiceCompat
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.FileNotFoundException
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList

/**
 * Boot and Package-Replaced Receiver:
 *  1. Automatically heals `GrassBagAccessibilityService` on phone reboot or APK update whenever
 *     `WRITE_SECURE_SETTINGS` / Shizuku / Wireless ADB keypair is available.
 *  2. Restores persisted container scheduled wakeup alarms across reboots and app upgrades.
 */
class GrassBagBootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent?) {
        val action = intent?.action ?: return
        if (action != Intent.ACTION_BOOT_COMPLETED && action != Intent.ACTION_MY_PACKAGE_REPLACED) {
            return
        }
        val appCtx = context.applicationContext
        runCatching { SafetyGate.init(appCtx) }
        runCatching { AdbPrivilegeController.init(appCtx) }

        val pending = goAsync()
        Thread({
            try {
                if (AdbPrivilegeController.isAccessibilityAutoHealArmed() ||
                    GrassBagAccessibilityService.isSettingEnabled(appCtx)
                ) {
                    AdbPrivilegeController.ensureAccessibilityEnabledAndBoundSync(
                        timeoutMs = 2_800L,
                        trigger = action.substringAfterLast('.')
                    )
                }
                NativeScheduleAlarmBridge.restorePersistedAlarms(appCtx)
            } catch (t: Throwable) {
                Log.w("GrassBagBootReceiver", "Receiver warning: ${t.message}")
            } finally {
                runCatching { pending?.finish() }
            }
        }, "gb-boot-receiver").start()
    }
}

/**
 * Non-exported Native Scheduled-Task Alarm Receiver:
 *  Wakes the local Ubuntu + DSH engine when an internal `AlarmManager` scheduled wakeup fires.
 */
class GrassBagScheduleAlarmReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent?) {
        if (intent?.action != NativeScheduleAlarmBridge.ACTION_NATIVE_SCHEDULE_ALARM) return
        val appCtx = context.applicationContext
        runCatching { SafetyGate.init(appCtx) }
        runCatching { AdbPrivilegeController.init(appCtx) }

        val scheduleId = intent.getStringExtra("scheduleId").orEmpty()
        val label = intent.getStringExtra("label")?.ifBlank { "定时自动化任务" } ?: "定时自动化任务"

        val pending = goAsync()
        Thread({
            try {
                NativeScheduleAlarmBridge.onAlarmFired(appCtx, scheduleId, label)
            } catch (t: Throwable) {
                Log.w("GrassBagScheduleAlarm", "Receiver warning: ${t.message}")
            } finally {
                runCatching { pending?.finish() }
            }
        }, "gb-schedule-alarm-receiver").start()
    }
}

/**
 * Native `AlarmManager` wakeup bridge allowing container DSH schedules (`droid-schedule`)
 * to wake up the Android engine reliably out of Doze mode and persist across reboots.
 */
object NativeScheduleAlarmBridge {
    const val ACTION_NATIVE_SCHEDULE_ALARM = "dev.grassbag.grassbag.ACTION_NATIVE_SCHEDULE_ALARM"
    private const val PREFS_NAME = "gb_native_schedules_v1"

    fun registerWakeup(context: Context, id: String, triggerAtEpochMs: Long, label: String): Boolean {
        val cleanId = id.trim().take(96).ifEmpty { "default" }
        val appCtx = context.applicationContext
        if (triggerAtEpochMs <= System.currentTimeMillis() + 1_000L) return false
        val cleanLabel = label.take(80)
        if (!scheduleAlarmInternal(appCtx, cleanId, triggerAtEpochMs, cleanLabel)) {
            return false
        }
        val sp = appCtx.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val entry = JSONObject()
            .put("id", cleanId)
            .put("triggerAtMs", triggerAtEpochMs)
            .put("label", cleanLabel)
        sp.edit { putString("sched_$cleanId", entry.toString()) }
        return true
    }

    fun cancelWakeup(context: Context, id: String): Boolean {
        val cleanId = id.trim().ifEmpty { return false }
        val appCtx = context.applicationContext
        appCtx.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE).edit {
            remove("sched_$cleanId")
        }
        val am = appCtx.getSystemService(Context.ALARM_SERVICE) as? AlarmManager ?: return false
        val pi = buildPendingIntent(appCtx, cleanId, "")
        runCatching { am.cancel(pi) }
        runCatching { pi.cancel() }
        cancelLegacyPendingIntent(appCtx, cleanId)
        return true
    }

    fun listWakeupsJson(context: Context): JSONArray {
        val sp = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val arr = JSONArray()
        for ((k, v) in sp.all) {
            if (!k.startsWith("sched_") || v !is String) continue
            runCatching { arr.put(JSONObject(v)) }
        }
        return arr
    }

    fun restorePersistedAlarms(context: Context) {
        val appCtx = context.applicationContext
        val sp = appCtx.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val now = System.currentTimeMillis()
        val expired = ArrayList<String>()
        for ((k, v) in sp.all) {
            if (!k.startsWith("sched_") || v !is String) continue
            val obj = runCatching { JSONObject(v) }.getOrNull() ?: continue
            val id = obj.optString("id", "")
            val at = obj.optLong("triggerAtMs", 0L)
            val label = obj.optString("label", "定时任务")
            if (id.isEmpty() || at <= now) {
                if (id.isNotEmpty()) {
                    cancelLegacyPendingIntent(appCtx, id)
                }
                expired.add(k)
            } else {
                scheduleAlarmInternal(appCtx, id, at, label)
            }
        }
        if (expired.isNotEmpty()) {
            sp.edit {
                expired.forEach { remove(it) }
            }
        }
    }

    fun onAlarmFired(context: Context, scheduleId: String, label: String) {
        val appCtx = context.applicationContext
        if (scheduleId.isNotEmpty()) {
            appCtx.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE).edit {
                remove("sched_$scheduleId")
            }
        }
        runCatching {
            GrassBagEngineService.startOrUpdate(
                ctx = appCtx,
                heading = "GrassBag 正在执行定时任务",
                detail = label,
                wakeLockMs = 3 * 60 * 1000L,
                holdWifiLock = true
            )
            RuntimeController.prewarmInBackground(appCtx)
        }
    }

    private fun requestCodeFor(id: String): Int = (id.hashCode() and 0x3FFFFFFF) + 9100

    private fun buildPendingIntent(context: Context, id: String, label: String): PendingIntent {
        val intent = Intent(context, GrassBagScheduleAlarmReceiver::class.java).apply {
            action = ACTION_NATIVE_SCHEDULE_ALARM
            putExtra("scheduleId", id)
            putExtra("label", label)
        }
        return PendingIntent.getBroadcast(
            context,
            requestCodeFor(id),
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
    }

    private fun cancelLegacyPendingIntent(context: Context, id: String) {
        val am = context.getSystemService(Context.ALARM_SERVICE) as? AlarmManager ?: return
        val legacyIntent = Intent(context, GrassBagBootReceiver::class.java).apply {
            action = ACTION_NATIVE_SCHEDULE_ALARM
        }
        val legacyPi = PendingIntent.getBroadcast(
            context,
            requestCodeFor(id),
            legacyIntent,
            PendingIntent.FLAG_NO_CREATE or PendingIntent.FLAG_IMMUTABLE
        ) ?: return
        runCatching { am.cancel(legacyPi) }
        runCatching { legacyPi.cancel() }
    }

    private fun scheduleAlarmInternal(context: Context, id: String, triggerAtMs: Long, label: String): Boolean {
        val am = context.getSystemService(Context.ALARM_SERVICE) as? AlarmManager ?: return false
        cancelLegacyPendingIntent(context, id)
        val pi = buildPendingIntent(context, id, label)
        return runCatching {
            am.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, triggerAtMs, pi)
            true
        }.getOrDefault(false)
    }
}

/**
 * Quick Settings Tile 1: One-tap launch into GrassBag Ask / Screen Companion from any app.
 */
class GrassBagQuickAskTileService : TileService() {
    override fun onStartListening() {
        super.onStartListening()
        qsTile?.apply {
            state = Tile.STATE_INACTIVE
            label = "GrassBag 随手问"
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                subtitle = "快速提问与操控"
            }
            updateTile()
        }
    }

    override fun onClick() {
        super.onClick()
        val intent = Intent(applicationContext, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP)
            putExtra(GrassBagEngineService.EXTRA_NOTIFY_KIND, "quick_ask")
        }
        runCatching {
            val wrapper = PendingIntentActivityWrapper(
                applicationContext,
                7910,
                intent,
                PendingIntent.FLAG_UPDATE_CURRENT,
                false
            )
            TileServiceCompat.startActivityAndCollapse(this, wrapper)
        }
    }
}

/**
 * Quick Settings Tile 2: Engine Status & Physical 1-Tap Emergency Stop!
 * Automatically highlights as "操控中 · 点击急停" whenever a Phone Control turn is active so
 * users can stop phone automation even if a full-screen game/video obscures floating overlays.
 */
class GrassBagControlTileService : TileService() {
    override fun onStartListening() {
        super.onStartListening()
        refreshTile()
    }

    private fun refreshTile() {
        val phoneActive = SafetyGate.hasActiveTurn()
        val engineRunning = GrassBagEngineService.isServiceActive()
        qsTile?.apply {
            state = if (phoneActive || engineRunning) Tile.STATE_ACTIVE else Tile.STATE_INACTIVE
            label = if (phoneActive) "点击急停操控" else "GrassBag 引擎"
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                subtitle = when {
                    phoneActive -> "正在操控手机"
                    engineRunning -> "本机运行中"
                    else -> "待命"
                }
            }
            updateTile()
        }
    }

    override fun onClick() {
        super.onClick()
        if (SafetyGate.hasActiveTurn()) {
            SafetyGate.triggerEmergencyStop()
            PhoneOverlayController.getInstance(applicationContext).dismissAll()
            refreshTile()
            return
        }
        val intent = Intent(applicationContext, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP)
        }
        runCatching {
            val wrapper = PendingIntentActivityWrapper(
                applicationContext,
                7911,
                intent,
                PendingIntent.FLAG_UPDATE_CURRENT,
                false
            )
            TileServiceCompat.startActivityAndCollapse(this, wrapper)
        }
    }
}

/**
 * System Digital Assistant Role Entrypoint (`ACTION_ASSIST` / long-press power button).
 */
class GrassBagAssistActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val launch = Intent(applicationContext, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP)
            putExtra(GrassBagEngineService.EXTRA_NOTIFY_KIND, "assist_invoke")
        }
        runCatching { startActivity(launch) }
        finish()
    }
}

/**
 * SafetyGate-Protected Notification Listener Service:
 *  - Drops notifications from financial/payment packages (`SafetyGate.isPackageBlocked`)
 *    and masks OTP/verification codes BEFORE storing in memory.
 *  - Supports 50ms background `RemoteInput` reply (e.g. WeChat/Feishu/Telegram/SMS)
 *    strictly gated by `PhoneOverlayController.confirm` user confirmation!
 */
class GrassBagNotificationListenerService : NotificationListenerService() {
    data class SafeNotifRecord(
        val key: String,
        val pkg: String,
        val title: String,
        val text: String,
        val postTime: Long,
        val canReply: Boolean
    )

    override fun onListenerConnected() {
        super.onListenerConnected()
        instance = this
        refreshActiveNotifications()
    }

    override fun onListenerDisconnected() {
        if (instance === this) instance = null
        synchronized(recordsLock) {
            cachedRecords.clear()
            replyActions.clear()
        }
        super.onListenerDisconnected()
    }

    override fun onNotificationPosted(sbn: StatusBarNotification?) {
        if (sbn != null) ingestStatusBarNotification(sbn)
    }

    override fun onNotificationRemoved(sbn: StatusBarNotification?) {
        val k = sbn?.key ?: return
        synchronized(recordsLock) {
            cachedRecords.removeIf { it.key == k }
            replyActions.remove(k)
        }
    }

    private fun refreshActiveNotifications() {
        val list = runCatching { activeNotifications }.getOrNull() ?: return
        synchronized(recordsLock) {
            cachedRecords.clear()
            replyActions.clear()
        }
        for (sbn in list) {
            ingestStatusBarNotification(sbn)
        }
    }

    private fun ingestStatusBarNotification(sbn: StatusBarNotification) {
        val pkg = sbn.packageName ?: return
        if (pkg == applicationContext.packageName || SafetyGate.isPackageBlocked(pkg)) return
        val extras = sbn.notification?.extras ?: return
        val rawTitle = extras.getCharSequence(Notification.EXTRA_TITLE)?.toString().orEmpty()
        val rawText = (extras.getCharSequence(Notification.EXTRA_BIG_TEXT)
            ?: extras.getCharSequence(Notification.EXTRA_TEXT))?.toString().orEmpty()
        val safeTitle = SafetyGate.sanitizeNotificationText(pkg, rawTitle) ?: return
        val safeText = SafetyGate.sanitizeNotificationText(pkg, rawText) ?: return
        if (safeTitle.isBlank() && safeText.isBlank()) return

        var foundReplyAction: Notification.Action? = null
        val actions = sbn.notification?.actions
        if (actions != null) {
            for (act in actions) {
                if (act?.remoteInputs?.isNotEmpty() == true && act.actionIntent != null) {
                    foundReplyAction = act
                    break
                }
            }
        }
        val key = sbn.key ?: "$pkg:${sbn.id}"
        synchronized(recordsLock) {
            if (foundReplyAction != null) {
                replyActions[key] = foundReplyAction
            } else {
                replyActions.remove(key)
            }
            cachedRecords.removeIf { it.key == key }
            cachedRecords.add(
                SafeNotifRecord(
                    key = key,
                    pkg = pkg,
                    title = safeTitle.take(120),
                    text = safeText.take(360),
                    postTime = sbn.postTime,
                    canReply = foundReplyAction != null
                )
            )
            while (cachedRecords.size > 40) {
                val removed = cachedRecords.removeAt(0)
                replyActions.remove(removed.key)
            }
        }
    }

    companion object {
        @Volatile
        private var instance: GrassBagNotificationListenerService? = null
        private val recordsLock = Any()
        private val cachedRecords = CopyOnWriteArrayList<SafeNotifRecord>()
        private val replyActions = ConcurrentHashMap<String, Notification.Action>()

        fun isConnected(): Boolean = instance != null

        fun listRecentJson(): JSONObject {
            val arr = JSONArray()
            for (rec in cachedRecords.reversed()) {
                arr.put(
                    JSONObject()
                        .put("key", rec.key)
                        .put("package", rec.pkg)
                        .put("title", rec.title)
                        .put("text", rec.text)
                        .put("postTime", rec.postTime)
                        .put("canReply", rec.canReply)
                )
            }
            return JSONObject()
                .put("ok", true)
                .put("listenerConnected", isConnected())
                .put("count", arr.length())
                .put("notifications", arr)
        }

        fun replySync(context: Context, key: String, replyText: String): JSONObject {
            if (SafetyGate.isEmergencyStopped()) {
                return JSONObject().put("ok", false).put("error", "emergency_stop_active")
            }
            val rec = cachedRecords.firstOrNull { it.key == key }
                ?: return JSONObject().put("ok", false).put("error", "notification_not_found")
            if (SafetyGate.isPackageBlocked(rec.pkg)) {
                return JSONObject().put("ok", false).put("error", "blocked_sensitive_package")
            }
            val action = replyActions[key]
                ?: return JSONObject().put("ok", false).put("error", "notification_has_no_quick_reply")
            val androidInputs = action.remoteInputs
                ?: return JSONObject().put("ok", false).put("error", "remote_input_missing")

            // Require explicit native overlay confirmation before sending any message reply!
            val overlay = PhoneOverlayController.getInstance(context.applicationContext)
            val decision = overlay.confirm(
                title = "确认后台快速回复通知",
                actionSummary = "向「${rec.title.ifBlank { rec.pkg }}」发送回复：\"${replyText.take(60)}\"",
                appLabel = rec.pkg,
                riskBadge = "发送消息确认",
                allowTurnOption = false,
                timeoutMs = 35_000L
            )
            if (decision != PhoneOverlayController.ConfirmDecision.ALLOW_ONCE &&
                decision != PhoneOverlayController.ConfirmDecision.ALLOW_TURN
            ) {
                return JSONObject().put("ok", false).put("error", "user_cancelled_reply")
            }

            return runCatching {
                val fillIntent = Intent()
                val bundle = Bundle()
                val compatInputs = ArrayList<RemoteInput>()
                for (ri in androidInputs) {
                    bundle.putCharSequence(ri.resultKey, replyText)
                    compatInputs.add(RemoteInput.Builder(ri.resultKey).setLabel(ri.label).build())
                }
                RemoteInput.addResultsToIntent(compatInputs.toTypedArray(), fillIntent, bundle)
                action.actionIntent.send(context.applicationContext, 0, fillIntent)
                SafetyGate.recordAudit("notification_reply", rec.pkg, true, "replied_via_remote_input")
                JSONObject().put("ok", true).put("repliedTo", rec.title)
            }.getOrElse { err ->
                JSONObject().put("ok", false).put("error", err.message ?: "reply_failed")
            }
        }
    }
}

/**
 * Android SAF `DocumentsProvider` mounting GrassBag's container `/root/workspace` and `/root`
 * home volume directly into Android's system Files app, Obsidian, Markor, and MT Manager!
 */
class GrassBagDocumentsProvider : DocumentsProvider() {
    companion object {
        private const val ROOT_ID_WORKSPACE = "grassbag_workspace"
        private const val ROOT_ID_HOME = "grassbag_home"

        private val DEFAULT_ROOT_PROJECTION = arrayOf(
            Root.COLUMN_ROOT_ID,
            Root.COLUMN_MIME_TYPES,
            Root.COLUMN_FLAGS,
            Root.COLUMN_ICON,
            Root.COLUMN_TITLE,
            Root.COLUMN_SUMMARY,
            Root.COLUMN_DOCUMENT_ID,
            Root.COLUMN_AVAILABLE_BYTES
        )

        private val DEFAULT_DOCUMENT_PROJECTION = arrayOf(
            Document.COLUMN_DOCUMENT_ID,
            Document.COLUMN_MIME_TYPE,
            Document.COLUMN_DISPLAY_NAME,
            Document.COLUMN_LAST_MODIFIED,
            Document.COLUMN_FLAGS,
            Document.COLUMN_SIZE
        )

        internal fun isWithinDir(dir: File, candidate: File): Boolean {
            val dirPath = dir.canonicalPath.trimEnd(File.separatorChar)
            val candPath = candidate.canonicalPath
            return candPath == dirPath || candPath.startsWith(dirPath + File.separator)
        }

        internal fun sanitizeDocumentName(rawName: String?): String? {
            if (rawName == null) return null
            if (rawName.indexOf('\u0000') >= 0) return null
            val cleaned = buildString(rawName.length) {
                for (ch in rawName) {
                    val code = ch.code
                    when {
                        code < 0x20 || code == 0x7F -> continue
                        ch == '/' || ch == '\\' -> append('_')
                        else -> append(ch)
                    }
                }
            }.trim()
            if (cleaned.isEmpty() || cleaned == "." || cleaned == "..") return null
            if (cleaned.all { it == '.' }) return null
            return cleaned.take(255)
        }

        internal fun resolveDocRelativePath(docId: String): String {
            if (docId.indexOf('\u0000') >= 0) {
                throw SecurityException("Invalid document ID")
            }
            if (!docId.startsWith("home:")) {
                throw SecurityException("Unsupported document ID prefix")
            }
            val rel = docId.removePrefix("home:").trimStart('/')
            if (rel.isEmpty()) return ""
            val segments = rel.split('/')
            if (segments.any { it == ".." || it == "." || it.isEmpty() || it.contains('\\') }) {
                throw SecurityException("Path escapes GrassBag home root")
            }
            return segments.joinToString("/")
        }

        internal fun buildDocIdForFile(homeDir: File, file: File): String {
            val home = homeDir.canonicalFile
            val canon = file.canonicalFile
            if (!isWithinDir(home, canon)) {
                throw SecurityException("Path escapes GrassBag home root")
            }
            if (canon == home) return "home:"
            val rel = canon.path.removePrefix(home.path).trimStart(File.separatorChar)
            return "home:$rel"
        }

        internal fun isProtectedRoot(homeDir: File, workspaceDir: File, candidate: File): Boolean {
            val canon = candidate.canonicalFile
            return canon == homeDir.canonicalFile || canon == workspaceDir.canonicalFile
        }
    }

    private fun homeBaseDir(): File {
        val ctx = context ?: throw IllegalStateException("Context unavailable")
        return File(ctx.filesDir, "volumes/home").apply { mkdirs() }
    }

    private fun workspaceBaseDir(): File =
        File(homeBaseDir(), "workspace").apply { mkdirs() }

    private fun rawFileForDocId(docId: String): File {
        val home = homeBaseDir().canonicalFile
        val rel = resolveDocRelativePath(docId)
        return if (rel.isEmpty()) home else File(home, rel)
    }

    private fun fileForDocId(docId: String): File {
        val home = homeBaseDir().canonicalFile
        val target = rawFileForDocId(docId).canonicalFile
        if (!isWithinDir(home, target)) {
            throw SecurityException("Path escapes GrassBag home root")
        }
        return target
    }

    private fun docIdForFile(file: File): String = buildDocIdForFile(homeBaseDir(), file)

    private fun isSymlink(file: File): Boolean {
        val st = runCatching { android.system.Os.lstat(file.absolutePath) }.getOrNull() ?: return false
        return android.system.OsConstants.S_ISLNK(st.st_mode)
    }

    private fun mimeTypeForFile(file: File): String {
        if (file.isDirectory) return Document.MIME_TYPE_DIR
        val ext = file.extension.lowercase()
        if (ext.isNotEmpty()) {
            MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext)?.let { return it }
        }
        return when (ext) {
            "md", "markdown" -> "text/markdown"
            "json", "jsonl" -> "application/json"
            "ts", "tsx", "js", "mjs", "cjs", "dart", "kt", "py", "sh", "yaml", "yml", "toml" -> "text/plain"
            else -> "application/octet-stream"
        }
    }

    private fun includeFile(result: MatrixCursor, file: File) {
        var flags = 0
        if (file.isDirectory) {
            if (file.canWrite()) flags = flags or Document.FLAG_DIR_SUPPORTS_CREATE
        } else if (file.canWrite()) {
            flags = flags or Document.FLAG_SUPPORTS_WRITE
        }
        val homeCanon = homeBaseDir().canonicalFile
        val workspaceCanon = workspaceBaseDir().canonicalFile
        val fileCanon = file.canonicalFile
        if (file.parentFile?.canWrite() == true &&
            fileCanon != homeCanon &&
            fileCanon != workspaceCanon &&
            !isSymlink(file)
        ) {
            flags = flags or Document.FLAG_SUPPORTS_DELETE or Document.FLAG_SUPPORTS_RENAME
        }
        result.newRow().apply {
            add(Document.COLUMN_DOCUMENT_ID, docIdForFile(file))
            add(Document.COLUMN_MIME_TYPE, mimeTypeForFile(file))
            add(Document.COLUMN_DISPLAY_NAME, if (fileCanon == homeCanon) "root" else file.name)
            add(Document.COLUMN_LAST_MODIFIED, file.lastModified())
            add(Document.COLUMN_FLAGS, flags)
            add(Document.COLUMN_SIZE, if (file.isFile) file.length() else 0L)
        }
    }

    override fun onCreate(): Boolean = true

    private fun availableBytesForDir(dir: File): Long {
        val sm = context?.getSystemService(StorageManager::class.java)
        if (sm != null) {
            runCatching {
                return sm.getAllocatableBytes(sm.getUuidForPath(dir))
            }
        }
        return runCatching { StatFs(dir.absolutePath).availableBytes }.getOrDefault(0L)
    }

    override fun queryRoots(projection: Array<out String>?): Cursor {
        val result = MatrixCursor(projection ?: DEFAULT_ROOT_PROJECTION)
        val ws = workspaceBaseDir()
        val home = homeBaseDir()
        result.newRow().apply {
            add(Root.COLUMN_ROOT_ID, ROOT_ID_WORKSPACE)
            add(Root.COLUMN_MIME_TYPES, "*/*")
            add(Root.COLUMN_FLAGS, Root.FLAG_SUPPORTS_CREATE or Root.FLAG_SUPPORTS_IS_CHILD)
            add(Root.COLUMN_ICON, R.mipmap.ic_launcher)
            add(Root.COLUMN_TITLE, "GrassBag 工作区")
            add(Root.COLUMN_SUMMARY, "/root/workspace")
            add(Root.COLUMN_DOCUMENT_ID, docIdForFile(ws))
            add(Root.COLUMN_AVAILABLE_BYTES, availableBytesForDir(ws))
        }
        result.newRow().apply {
            add(Root.COLUMN_ROOT_ID, ROOT_ID_HOME)
            add(Root.COLUMN_MIME_TYPES, "*/*")
            add(Root.COLUMN_FLAGS, Root.FLAG_SUPPORTS_CREATE or Root.FLAG_SUPPORTS_IS_CHILD)
            add(Root.COLUMN_ICON, R.mipmap.ic_launcher)
            add(Root.COLUMN_TITLE, "GrassBag 容器主目录")
            add(Root.COLUMN_SUMMARY, "/root")
            add(Root.COLUMN_DOCUMENT_ID, docIdForFile(home))
            add(Root.COLUMN_AVAILABLE_BYTES, availableBytesForDir(home))
        }
        return result
    }

    override fun queryDocument(documentId: String, projection: Array<out String>?): Cursor {
        val result = MatrixCursor(projection ?: DEFAULT_DOCUMENT_PROJECTION)
        val file = fileForDocId(documentId)
        if (!file.exists()) throw FileNotFoundException("Not found: $documentId")
        includeFile(result, file)
        return result
    }

    override fun queryChildDocuments(
        parentDocumentId: String,
        projection: Array<out String>?,
        sortOrder: String?
    ): Cursor {
        val result = MatrixCursor(projection ?: DEFAULT_DOCUMENT_PROJECTION)
        val home = homeBaseDir().canonicalFile
        val parent = fileForDocId(parentDocumentId)
        val children = parent.listFiles() ?: emptyArray()
        children
            .filter { child ->
                runCatching {
                    !isSymlink(child) && isWithinDir(home, child.canonicalFile)
                }.getOrDefault(false)
            }
            .sortedWith(compareBy<File>({ !it.isDirectory }, { it.name.lowercase() }))
            .forEach { includeFile(result, it) }
        return result
    }

    override fun isChildDocument(parentDocumentId: String, documentId: String): Boolean {
        return runCatching {
            val parent = fileForDocId(parentDocumentId)
            val child = fileForDocId(documentId)
            isWithinDir(parent, child)
        }.getOrDefault(false)
    }

    override fun openDocument(
        documentId: String,
        mode: String,
        signal: CancellationSignal?
    ): ParcelFileDescriptor {
        val file = fileForDocId(documentId)
        if (!file.exists()) throw FileNotFoundException("Not found: $documentId")
        return ParcelFileDescriptor.open(file, ParcelFileDescriptor.parseMode(mode))
    }

    override fun createDocument(parentDocumentId: String, mimeType: String, displayName: String): String {
        val home = homeBaseDir().canonicalFile
        val parent = fileForDocId(parentDocumentId)
        if (!parent.isDirectory) throw FileNotFoundException("Parent is not a directory: $parentDocumentId")
        val safeName = sanitizeDocumentName(displayName) ?: "untitled"
        var target = File(parent, safeName)
        var seq = 1
        while (target.exists() || isSymlink(target)) {
            val base = safeName.substringBeforeLast('.', safeName)
            val ext = safeName.substringAfterLast('.', "")
            val candidate = if (ext.isEmpty() || base == safeName) "$safeName ($seq)" else "$base ($seq).$ext"
            target = File(parent, candidate)
            seq++
        }
        val targetCanon = target.canonicalFile
        if (!isWithinDir(home, targetCanon) || targetCanon.parentFile != parent) {
            throw SecurityException("Target escapes GrassBag home root")
        }
        val ok = if (Document.MIME_TYPE_DIR == mimeType) target.mkdirs() else target.createNewFile()
        if (!ok && !target.exists()) throw FileNotFoundException("Failed to create $safeName")
        return docIdForFile(target)
    }

    override fun deleteDocument(documentId: String) {
        val home = homeBaseDir().canonicalFile
        val workspace = workspaceBaseDir().canonicalFile
        val raw = rawFileForDocId(documentId)
        if (isSymlink(raw)) {
            throw SecurityException("Refusing to delete symlink via SAF: $documentId")
        }
        val file = fileForDocId(documentId)
        if (isProtectedRoot(home, workspace, file)) {
            throw SecurityException("Refusing to delete GrassBag root directory: $documentId")
        }
        if (!file.exists()) {
            throw FileNotFoundException("Not found: $documentId")
        }
        TarGzExtractor.deleteTreeNoFollow(file)
        if (file.exists()) {
            throw FileNotFoundException("Failed to delete $documentId")
        }
    }

    override fun renameDocument(documentId: String, displayName: String): String {
        val home = homeBaseDir().canonicalFile
        val workspace = workspaceBaseDir().canonicalFile
        val raw = rawFileForDocId(documentId)
        if (isSymlink(raw)) {
            throw SecurityException("Refusing to rename symlink via SAF: $documentId")
        }
        val file = fileForDocId(documentId)
        if (isProtectedRoot(home, workspace, file)) {
            throw SecurityException("Refusing to rename GrassBag root directory: $documentId")
        }
        val parent = file.parentFile?.canonicalFile
            ?: throw SecurityException("Cannot rename root directory")
        if (!isWithinDir(home, parent)) {
            throw SecurityException("Path escapes GrassBag home root")
        }
        val safeName = sanitizeDocumentName(displayName)
            ?: throw IllegalArgumentException("Invalid document name")
        val dest = File(parent, safeName)
        if (isSymlink(dest)) {
            throw SecurityException("Refusing to overwrite symlink")
        }
        val destCanon = dest.canonicalFile
        if (!isWithinDir(home, destCanon) || destCanon.parentFile != parent) {
            throw SecurityException("Destination escapes GrassBag home root")
        }
        if (destCanon != file && dest.exists()) {
            throw FileNotFoundException("Target already exists: $safeName")
        }
        if (!file.renameTo(dest)) {
            throw FileNotFoundException("Failed to rename to $safeName")
        }
        return docIdForFile(dest)
    }
}
