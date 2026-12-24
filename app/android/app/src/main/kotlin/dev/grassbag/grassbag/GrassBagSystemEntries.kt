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
import android.system.ErrnoException
import android.system.Os
import android.system.OsConstants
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
import java.io.IOException
import java.nio.file.FileSystemException
import java.nio.file.Files
import java.nio.file.LinkOption
import java.nio.file.NoSuchFileException
import java.nio.file.attribute.BasicFileAttributes
import java.util.Locale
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
    internal enum class OpenAccessMode {
        READ_ONLY,
        WRITE_ONLY,
        READ_WRITE,
    }

    internal data class OpenModeSpec(
        val accessMode: OpenAccessMode,
        val append: Boolean,
        val truncate: Boolean,
    )

    companion object {
        private const val ROOT_ID_WORKSPACE = "grassbag_workspace"
        private const val ROOT_ID_HOME = "grassbag_home"
        private const val MAX_CREATE_DEDUP_ATTEMPTS = 10_000

        internal val BLOCKED_HOME_SECRET_DIRS = setOf(".dsh", ".android", ".ssh", ".gnupg")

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

        private sealed class StatResult {
            data class Found(
                val isSymlink: Boolean,
                val isDir: Boolean,
                val isRegular: Boolean,
            ) : StatResult()

            data object NotFound : StatResult()
            data object Error : StatResult()
        }

        private fun isAndroidOsUnavailable(t: Throwable): Boolean {
            if (t is ErrnoException) return false
            if (t is LinkageError || t is UnsupportedOperationException) return true
            if (t is RuntimeException && t.message?.contains("not mocked", ignoreCase = true) == true) {
                return true
            }
            return false
        }

        private fun statNoFollow(file: File): StatResult {
            try {
                val st = Os.lstat(file.absolutePath)
                return StatResult.Found(
                    isSymlink = OsConstants.S_ISLNK(st.st_mode),
                    isDir = OsConstants.S_ISDIR(st.st_mode),
                    isRegular = OsConstants.S_ISREG(st.st_mode),
                )
            } catch (e: ErrnoException) {
                return if (e.errno == OsConstants.ENOENT || e.errno == OsConstants.ENOTDIR) {
                    StatResult.NotFound
                } else {
                    StatResult.Error
                }
            } catch (t: Throwable) {
                if (!isAndroidOsUnavailable(t)) {
                    return StatResult.Error
                }
            }
            return try {
                val attrs = Files.readAttributes(
                    file.toPath(),
                    BasicFileAttributes::class.java,
                    LinkOption.NOFOLLOW_LINKS,
                )
                StatResult.Found(
                    isSymlink = attrs.isSymbolicLink,
                    isDir = attrs.isDirectory,
                    isRegular = attrs.isRegularFile,
                )
            } catch (_: NoSuchFileException) {
                StatResult.NotFound
            } catch (_: FileSystemException) {
                val path = file.toPath()
                if (!Files.exists(path, LinkOption.NOFOLLOW_LINKS) && !Files.isSymbolicLink(path)) {
                    StatResult.NotFound
                } else {
                    StatResult.Error
                }
            } catch (_: Throwable) {
                StatResult.Error
            }
        }

        internal fun isSymlinkNoFollow(file: File): Boolean = when (val st = statNoFollow(file)) {
            is StatResult.Found -> st.isSymlink
            StatResult.NotFound -> false
            StatResult.Error -> true
        }

        internal fun isDirectoryNoFollow(file: File): Boolean = when (val st = statNoFollow(file)) {
            is StatResult.Found -> st.isDir && !st.isSymlink
            StatResult.NotFound, StatResult.Error -> false
        }

        internal fun isRegularFileNoFollow(file: File): Boolean = when (val st = statNoFollow(file)) {
            is StatResult.Found -> st.isRegular && !st.isSymlink
            StatResult.NotFound, StatResult.Error -> false
        }

        internal fun existsNoFollow(file: File): Boolean = when (statNoFollow(file)) {
            is StatResult.Found -> true
            StatResult.NotFound -> false
            StatResult.Error -> true
        }

        internal fun isBlockedHomeRelativePath(rel: String): Boolean {
            if (rel.isEmpty()) return false
            if (rel.indexOf('\u0000') >= 0) return true
            val normalizedSegments = ArrayDeque<String>()
            for (rawSegment in rel.replace('\\', '/').split('/')) {
                if (rawSegment.isEmpty() || rawSegment == ".") continue
                if (rawSegment == "..") {
                    if (normalizedSegments.isEmpty()) return true
                    normalizedSegments.removeLast()
                    continue
                }
                normalizedSegments.addLast(rawSegment)
            }
            val firstSegment = normalizedSegments.firstOrNull()?.lowercase(Locale.ROOT) ?: return false
            return firstSegment in BLOCKED_HOME_SECRET_DIRS
        }

        internal fun hasSymlinkInRelativeChain(rootDir: File, relativePath: String): Boolean {
            if (isSymlinkNoFollow(rootDir)) return true
            val canonicalRoot = runCatching { rootDir.canonicalFile }.getOrNull() ?: return true
            if (relativePath.isEmpty()) return false
            val segments = relativePath.split('/')
            var current = canonicalRoot
            for (segment in segments) {
                if (segment.isEmpty() || segment == "." || segment == ".." || segment.indexOf('\u0000') >= 0) {
                    return true
                }
                current = File(current, segment)
                when (val st = statNoFollow(current)) {
                    is StatResult.Found -> {
                        if (st.isSymlink) return true
                    }
                    StatResult.NotFound -> break
                    StatResult.Error -> return true
                }
            }
            return false
        }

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
            val normalized = segments.joinToString("/")
            if (isBlockedHomeRelativePath(normalized)) {
                throw SecurityException("Access to protected GrassBag secret directory is blocked")
            }
            return normalized
        }

        internal fun buildDocIdForFile(homeDir: File, file: File): String {
            val home = homeDir.canonicalFile
            val canon = file.canonicalFile
            if (!isWithinDir(home, canon)) {
                throw SecurityException("Path escapes GrassBag home root")
            }
            if (canon == home) return "home:"
            val rel = canon.path.removePrefix(home.path).trimStart(File.separatorChar)
            if (isBlockedHomeRelativePath(rel)) {
                throw SecurityException("Access to protected GrassBag secret directory is blocked")
            }
            return "home:$rel"
        }

        internal fun isProtectedRoot(homeDir: File, workspaceDir: File, candidate: File): Boolean {
            val canon = candidate.canonicalFile
            return canon == homeDir.canonicalFile || canon == workspaceDir.canonicalFile
        }

        internal fun resolveSafeHomeFile(homeDir: File, docId: String): File {
            if (isSymlinkNoFollow(homeDir)) {
                throw SecurityException("GrassBag home root must not be a symlink")
            }
            val home = homeDir.canonicalFile
            val rel = resolveDocRelativePath(docId)
            if (hasSymlinkInRelativeChain(home, rel)) {
                throw SecurityException("Refusing to traverse or access symlink via SAF: $docId")
            }
            val raw = if (rel.isEmpty()) home else File(home, rel)
            val target = raw.canonicalFile
            if (!isWithinDir(home, target)) {
                throw SecurityException("Path escapes GrassBag home root")
            }
            if (target != home) {
                val canonRel = target.path.removePrefix(home.path).trimStart(File.separatorChar)
                if (isBlockedHomeRelativePath(canonRel)) {
                    throw SecurityException("Access to protected GrassBag secret directory is blocked")
                }
            }
            return target
        }

        internal fun resolveSafeQueryTarget(homeDir: File, docId: String): File {
            val file = resolveSafeHomeFile(homeDir, docId)
            when (val st = statNoFollow(file)) {
                StatResult.NotFound -> throw FileNotFoundException("Not found: $docId")
                StatResult.Error -> throw SecurityException("Unable to inspect document via SAF: $docId")
                is StatResult.Found -> {
                    if (st.isSymlink) {
                        throw SecurityException("Refusing to access symlink via SAF: $docId")
                    }
                    if (!st.isDir && !st.isRegular) {
                        throw SecurityException("Refusing to access non-regular file via SAF: $docId")
                    }
                }
            }
            return file
        }

        internal fun resolveSafeRegularFileForOpen(homeDir: File, docId: String): File {
            val file = resolveSafeHomeFile(homeDir, docId)
            when (val st = statNoFollow(file)) {
                StatResult.NotFound -> throw FileNotFoundException("Not found: $docId")
                StatResult.Error -> throw SecurityException("Unable to inspect document via SAF: $docId")
                is StatResult.Found -> {
                    if (st.isSymlink) {
                        throw SecurityException("Refusing to open symlink via SAF: $docId")
                    }
                    if (!st.isRegular) {
                        throw SecurityException("Refusing to open non-regular file via SAF: $docId")
                    }
                }
            }
            return file
        }

        internal fun isVisibleChildDocument(homeDir: File, parentDir: File, child: File): Boolean {
            return runCatching {
                if (isSymlinkNoFollow(homeDir) || isSymlinkNoFollow(parentDir)) {
                    return false
                }
                val childStat = statNoFollow(child)
                if (childStat !is StatResult.Found ||
                    childStat.isSymlink ||
                    (!childStat.isDir && !childStat.isRegular)
                ) {
                    return false
                }
                val home = homeDir.canonicalFile
                val parent = parentDir.canonicalFile
                if (!isWithinDir(home, parent)) return false
                if (parent != home) {
                    val parentRel = parent.path.removePrefix(home.path).trimStart(File.separatorChar)
                    if (isBlockedHomeRelativePath(parentRel)) return false
                }
                val childCanon = child.canonicalFile
                if (!isWithinDir(home, childCanon) || childCanon.parentFile != parent) return false
                if (childCanon == home) return false
                val rel = childCanon.path.removePrefix(home.path).trimStart(File.separatorChar)
                !isBlockedHomeRelativePath(rel)
            }.getOrDefault(false)
        }

        internal fun translatePfdMode(pfdMode: Int): OpenModeSpec {
            val accessBits = pfdMode and (ParcelFileDescriptor.MODE_READ_ONLY or ParcelFileDescriptor.MODE_WRITE_ONLY)
            val accessMode = when (accessBits) {
                ParcelFileDescriptor.MODE_READ_ONLY -> OpenAccessMode.READ_ONLY
                ParcelFileDescriptor.MODE_WRITE_ONLY -> OpenAccessMode.WRITE_ONLY
                ParcelFileDescriptor.MODE_READ_WRITE -> OpenAccessMode.READ_WRITE
                else -> throw IllegalArgumentException("Unsupported ParcelFileDescriptor mode: $pfdMode")
            }
            val append = (pfdMode and ParcelFileDescriptor.MODE_APPEND) != 0
            val truncate = (pfdMode and ParcelFileDescriptor.MODE_TRUNCATE) != 0
            if (accessMode == OpenAccessMode.READ_ONLY && (append || truncate)) {
                throw IllegalArgumentException("Read-only mode cannot combine append or truncate")
            }
            return OpenModeSpec(
                accessMode = accessMode,
                append = append,
                truncate = truncate,
            )
        }

        internal fun createSafeDocument(
            homeDir: File,
            parentDocumentId: String,
            mimeType: String,
            displayName: String,
        ): String {
            val home = homeDir.canonicalFile
            val parent = resolveSafeHomeFile(homeDir, parentDocumentId)
            if (!isDirectoryNoFollow(parent)) {
                throw FileNotFoundException("Parent is not a directory: $parentDocumentId")
            }
            val safeName = sanitizeDocumentName(displayName) ?: "untitled"
            val parentRel = if (parent == home) "" else parent.path.removePrefix(home.path).trimStart(File.separatorChar)
            val initialRel = if (parentRel.isEmpty()) safeName else "$parentRel/$safeName"
            if (isBlockedHomeRelativePath(initialRel)) {
                throw SecurityException("Refusing to create entry in protected GrassBag secret directory: $safeName")
            }
            var target = File(parent, safeName)
            var seq = 1
            while (true) {
                when (statNoFollow(target)) {
                    StatResult.NotFound -> break
                    StatResult.Error -> throw SecurityException("Unable to inspect target path: ${target.name}")
                    is StatResult.Found -> {
                        if (seq > MAX_CREATE_DEDUP_ATTEMPTS) {
                            throw FileNotFoundException("Too many conflicting files for $safeName")
                        }
                        val base = safeName.substringBeforeLast('.', safeName)
                        val ext = safeName.substringAfterLast('.', "")
                        val candidate = if (ext.isEmpty() || base == safeName) {
                            "$safeName ($seq)"
                        } else {
                            "$base ($seq).$ext"
                        }
                        target = File(parent, candidate)
                        seq++
                    }
                }
            }
            val finalRel = if (parentRel.isEmpty()) target.name else "$parentRel/${target.name}"
            if (isBlockedHomeRelativePath(finalRel)) {
                throw SecurityException("Refusing to create entry in protected GrassBag secret directory: ${target.name}")
            }
            if (hasSymlinkInRelativeChain(home, finalRel)) {
                throw SecurityException("Refusing to create document through symlink: $finalRel")
            }
            val targetCanon = target.canonicalFile
            if (!isWithinDir(home, targetCanon) || targetCanon.parentFile != parent) {
                throw SecurityException("Target escapes GrassBag home root")
            }
            val isDirCreate = Document.MIME_TYPE_DIR == mimeType
            val ok = if (isDirCreate) target.mkdir() else target.createNewFile()
            if (!ok) throw FileNotFoundException("Failed to create $safeName")
            if (isSymlinkNoFollow(target) || (isDirCreate && !isDirectoryNoFollow(target)) || (!isDirCreate && !isRegularFileNoFollow(target))) {
                throw SecurityException("Created target failed file type verification: ${target.name}")
            }
            return buildDocIdForFile(home, target)
        }

        internal fun deleteSafeDocument(homeDir: File, workspaceDir: File, documentId: String) {
            val home = homeDir.canonicalFile
            val workspace = workspaceDir.canonicalFile
            val file = resolveSafeHomeFile(homeDir, documentId)
            if (isProtectedRoot(home, workspace, file)) {
                throw SecurityException("Refusing to delete GrassBag root directory: $documentId")
            }
            when (val st = statNoFollow(file)) {
                StatResult.NotFound -> throw FileNotFoundException("Not found: $documentId")
                StatResult.Error -> throw SecurityException("Unable to inspect document via SAF: $documentId")
                is StatResult.Found -> {
                    if (st.isSymlink) {
                        throw SecurityException("Refusing to delete symlink via SAF: $documentId")
                    }
                }
            }
            TarGzExtractor.deleteTreeNoFollow(file)
            if (existsNoFollow(file)) {
                throw FileNotFoundException("Failed to delete $documentId")
            }
        }

        internal fun renameSafeDocument(
            homeDir: File,
            workspaceDir: File,
            documentId: String,
            displayName: String,
        ): String {
            val home = homeDir.canonicalFile
            val workspace = workspaceDir.canonicalFile
            val file = resolveSafeHomeFile(homeDir, documentId)
            if (isProtectedRoot(home, workspace, file)) {
                throw SecurityException("Refusing to rename GrassBag root directory: $documentId")
            }
            when (val st = statNoFollow(file)) {
                StatResult.NotFound -> throw FileNotFoundException("Not found: $documentId")
                StatResult.Error -> throw SecurityException("Unable to inspect document via SAF: $documentId")
                is StatResult.Found -> {
                    if (st.isSymlink) {
                        throw SecurityException("Refusing to rename symlink via SAF: $documentId")
                    }
                    if (!st.isDir && !st.isRegular) {
                        throw SecurityException("Refusing to rename non-regular file via SAF: $documentId")
                    }
                }
            }
            val parent = file.parentFile?.canonicalFile
                ?: throw SecurityException("Cannot rename root directory")
            if (!isWithinDir(home, parent) || isSymlinkNoFollow(parent)) {
                throw SecurityException("Path escapes GrassBag home root")
            }
            val safeName = sanitizeDocumentName(displayName)
                ?: throw IllegalArgumentException("Invalid document name")
            val parentRel = if (parent == home) "" else parent.path.removePrefix(home.path).trimStart(File.separatorChar)
            val destRel = if (parentRel.isEmpty()) safeName else "$parentRel/$safeName"
            if (isBlockedHomeRelativePath(destRel)) {
                throw SecurityException("Refusing to rename into protected GrassBag secret directory: $safeName")
            }
            if (hasSymlinkInRelativeChain(home, destRel)) {
                throw SecurityException("Refusing to overwrite or traverse symlink: $safeName")
            }
            val dest = File(parent, safeName)
            if (isSymlinkNoFollow(dest)) {
                throw SecurityException("Refusing to overwrite symlink")
            }
            val destCanon = dest.canonicalFile
            if (!isWithinDir(home, destCanon) || destCanon.parentFile != parent) {
                throw SecurityException("Destination escapes GrassBag home root")
            }
            val destCanonRel = destCanon.path.removePrefix(home.path).trimStart(File.separatorChar)
            if (isBlockedHomeRelativePath(destCanonRel)) {
                throw SecurityException("Refusing to rename into protected GrassBag secret directory: $safeName")
            }
            if (destCanon != file && existsNoFollow(dest)) {
                throw FileNotFoundException("Target already exists: $safeName")
            }
            if (!file.renameTo(dest)) {
                throw FileNotFoundException("Failed to rename to $safeName")
            }
            return buildDocIdForFile(home, dest)
        }
    }

    private fun homeBaseDir(): File {
        val ctx = context ?: throw IllegalStateException("Context unavailable")
        return File(ctx.filesDir, "volumes/home").apply { mkdirs() }
    }

    private fun workspaceBaseDir(): File =
        File(homeBaseDir(), "workspace").apply { mkdirs() }

    private fun fileForDocId(docId: String): File = resolveSafeHomeFile(homeBaseDir(), docId)

    private fun docIdForFile(file: File): String = buildDocIdForFile(homeBaseDir(), file)

    private fun openRegularFileNoFollowPfd(
        homeDir: File,
        documentId: String,
        file: File,
        rel: String,
        pfdMode: Int,
    ): ParcelFileDescriptor {
        val spec = translatePfdMode(pfdMode)
        val accessFlag = when (spec.accessMode) {
            OpenAccessMode.READ_ONLY -> OsConstants.O_RDONLY
            OpenAccessMode.WRITE_ONLY -> OsConstants.O_WRONLY
            OpenAccessMode.READ_WRITE -> OsConstants.O_RDWR
        }
        var openFlags = accessFlag or OsConstants.O_NOFOLLOW or OsConstants.O_NONBLOCK or OsConstants.O_CLOEXEC
        if (spec.append) {
            openFlags = openFlags or OsConstants.O_APPEND
        }
        val fd = try {
            Os.open(file.absolutePath, openFlags, 0)
        } catch (e: ErrnoException) {
            when (e.errno) {
                OsConstants.ELOOP ->
                    throw SecurityException("Refusing to open symlink via SAF: $documentId", e)
                OsConstants.EISDIR ->
                    throw SecurityException("Refusing to open directory via SAF: $documentId", e)
                OsConstants.ENXIO ->
                    throw SecurityException("Refusing to open non-regular file via SAF: $documentId", e)
                OsConstants.ENOENT, OsConstants.ENOTDIR ->
                    throw FileNotFoundException("Not found: $documentId")
                else ->
                    throw FileNotFoundException("Failed to open $documentId: ${e.message}")
            }
        }
        return try {
            val st = Os.fstat(fd)
            if (!OsConstants.S_ISREG(st.st_mode)) {
                throw SecurityException("Refusing to open non-regular file via SAF: $documentId")
            }
            if (hasSymlinkInRelativeChain(homeDir, rel)) {
                throw SecurityException("Refusing to traverse symlink via SAF: $documentId")
            }
            val pathStat = try {
                Os.lstat(file.absolutePath)
            } catch (e: ErrnoException) {
                throw SecurityException("Failed to re-verify target path identity for $documentId", e)
            }
            if (!OsConstants.S_ISREG(pathStat.st_mode) ||
                pathStat.st_dev != st.st_dev ||
                pathStat.st_ino != st.st_ino
            ) {
                throw SecurityException("Target file changed during open via SAF: $documentId")
            }
            if (spec.truncate) {
                Os.ftruncate(fd, 0L)
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                val currentFlags = Os.fcntlInt(fd, OsConstants.F_GETFL, 0)
                if ((currentFlags and OsConstants.O_NONBLOCK) != 0) {
                    Os.fcntlInt(fd, OsConstants.F_SETFL, currentFlags and OsConstants.O_NONBLOCK.inv())
                }
            }
            ParcelFileDescriptor.dup(fd)
        } catch (e: ErrnoException) {
            throw FileNotFoundException("Failed to prepare file descriptor for $documentId: ${e.message}")
        } catch (e: IOException) {
            if (e is FileNotFoundException) throw e
            throw FileNotFoundException("Failed to duplicate file descriptor for $documentId: ${e.message}")
        } finally {
            runCatching { Os.close(fd) }
        }
    }

    private fun mimeTypeForFile(file: File): String {
        if (isDirectoryNoFollow(file)) return Document.MIME_TYPE_DIR
        val ext = file.extension.lowercase(Locale.ROOT)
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
        val isDir = isDirectoryNoFollow(file)
        val isReg = isRegularFileNoFollow(file)
        if (isDir) {
            if (file.canWrite()) flags = flags or Document.FLAG_DIR_SUPPORTS_CREATE
        } else if (isReg && file.canWrite()) {
            flags = flags or Document.FLAG_SUPPORTS_WRITE
        }
        val homeCanon = homeBaseDir().canonicalFile
        val workspaceCanon = workspaceBaseDir().canonicalFile
        val fileCanon = file.canonicalFile
        if (file.parentFile?.canWrite() == true &&
            fileCanon != homeCanon &&
            fileCanon != workspaceCanon &&
            !isSymlinkNoFollow(file)
        ) {
            flags = flags or Document.FLAG_SUPPORTS_DELETE or Document.FLAG_SUPPORTS_RENAME
        }
        result.newRow().apply {
            add(Document.COLUMN_DOCUMENT_ID, docIdForFile(file))
            add(Document.COLUMN_MIME_TYPE, mimeTypeForFile(file))
            add(Document.COLUMN_DISPLAY_NAME, if (fileCanon == homeCanon) "root" else file.name)
            add(Document.COLUMN_LAST_MODIFIED, file.lastModified())
            add(Document.COLUMN_FLAGS, flags)
            add(Document.COLUMN_SIZE, if (isReg) file.length() else 0L)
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
        val file = resolveSafeQueryTarget(homeBaseDir(), documentId)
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
        if (!isDirectoryNoFollow(parent)) {
            throw FileNotFoundException("Not a directory: $parentDocumentId")
        }
        val children = parent.listFiles() ?: emptyArray()
        children
            .filter { child -> isVisibleChildDocument(home, parent, child) }
            .sortedWith(compareBy<File>({ !isDirectoryNoFollow(it) }, { it.name.lowercase(Locale.ROOT) }))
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
        val pfdMode = ParcelFileDescriptor.parseMode(mode)
        val rawHome = homeBaseDir()
        val rel = resolveDocRelativePath(documentId)
        val file = resolveSafeRegularFileForOpen(rawHome, documentId)
        return openRegularFileNoFollowPfd(rawHome.canonicalFile, documentId, file, rel, pfdMode)
    }

    override fun createDocument(parentDocumentId: String, mimeType: String, displayName: String): String {
        return createSafeDocument(homeBaseDir(), parentDocumentId, mimeType, displayName)
    }

    override fun deleteDocument(documentId: String) {
        deleteSafeDocument(homeBaseDir(), workspaceBaseDir(), documentId)
    }

    override fun renameDocument(documentId: String, displayName: String): String {
        return renameSafeDocument(homeBaseDir(), workspaceBaseDir(), documentId, displayName)
    }
}
