package dev.grassbag.grassbag

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.app.KeyguardManager
import android.content.ContentUris
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.hardware.biometrics.BiometricManager
import android.hardware.biometrics.BiometricPrompt
import android.os.BatteryManager
import android.os.Build
import android.os.CancellationSignal
import android.os.PowerManager
import android.provider.CalendarContract
import android.provider.ContactsContract
import android.provider.Settings
import android.view.Surface
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.text.SimpleDateFormat
import java.time.Instant
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import java.util.concurrent.ExecutorService
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Phase 3-A: Scripting 100% 原生系统通道桥（Android 端）
 *
 * 提供与 iOS / macOS 一致的 MethodChannel 协议：
 * 1. localAuth.canEvaluate / localAuth.authenticate
 * 2. calendar.listCalendars / calendar.listEvents / calendar.createEvent / calendar.deleteEvent
 *    & reminder.list / reminder.create / reminder.complete
 * 3. contacts.search / contacts.getAll
 * 4. vision.recognizeText
 * 5. device.getStatus / device.setBrightness
 */
internal class MiniAppSystemBridge(
    private val activity: Activity,
    private val bgPool: ExecutorService,
    private val replySafe: (MethodChannel.Result, (MethodChannel.Result) -> Unit) -> Unit,
) {
    private val appContext: Context = activity.applicationContext

    fun tryHandle(call: MethodCall, result: MethodChannel.Result): Boolean {
        return when (call.method) {
            "localAuth.canEvaluate" -> {
                handleLocalAuthCanEvaluate(call, result)
                true
            }
            "localAuth.authenticate" -> {
                handleLocalAuthAuthenticate(call, result)
                true
            }
            "calendar.listCalendars" -> {
                handleCalendarListCalendars(result)
                true
            }
            "calendar.listEvents" -> {
                handleCalendarListEvents(call, result)
                true
            }
            "calendar.createEvent" -> {
                handleCalendarCreateEvent(call, result)
                true
            }
            "calendar.deleteEvent" -> {
                handleCalendarDeleteEvent(call, result)
                true
            }
            "reminder.list", "reminder.create", "reminder.complete" -> {
                replySafe(result) {
                    it.success(
                        mapOf(
                            "ok" to false,
                            "unsupported" to true,
                            "error" to "Android 系统未提供原生提醒事项数据库",
                        )
                    )
                }
                true
            }
            "contacts.search" -> {
                handleContactsSearch(call, result)
                true
            }
            "contacts.getAll" -> {
                handleContactsGetAll(call, result)
                true
            }
            "vision.recognizeText" -> {
                replySafe(result) {
                    it.success(
                        mapOf(
                            "ok" to false,
                            "supported" to false,
                            "reason" to "ocr_not_available_on_android",
                            "text" to "",
                            "blocks" to emptyList<Any>(),
                            "error" to "Android 端未内置离线 OCR 引擎",
                        )
                    )
                }
                true
            }
            "device.getStatus" -> {
                handleDeviceGetStatus(result)
                true
            }
            "device.setBrightness" -> {
                handleDeviceSetBrightness(call, result)
                true
            }
            else -> false
        }
    }

    // -------------------------------------------------------------------------
    // 1. Local Authentication
    // -------------------------------------------------------------------------

    private data class BiometricProbe(
        val canEvaluate: Boolean,
        val biometryType: String,
        val error: String?,
    )

    @Suppress("DEPRECATION")
    private fun probeLocalAuth(allowDeviceCredential: Boolean): BiometricProbe {
        val pm = appContext.packageManager
        val hasBiometricHardware = pm.hasSystemFeature(PackageManager.FEATURE_FINGERPRINT) ||
            (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && (
                pm.hasSystemFeature(PackageManager.FEATURE_FACE) ||
                    pm.hasSystemFeature(PackageManager.FEATURE_IRIS)
                ))
        val keyguard = appContext.getSystemService(Context.KEYGUARD_SERVICE) as? KeyguardManager
        val hasDeviceCredential = keyguard?.isDeviceSecure == true

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val bm = appContext.getSystemService(BiometricManager::class.java)
            if (bm != null) {
                val authenticators = if (allowDeviceCredential) {
                    BiometricManager.Authenticators.BIOMETRIC_WEAK or
                        BiometricManager.Authenticators.DEVICE_CREDENTIAL
                } else {
                    BiometricManager.Authenticators.BIOMETRIC_WEAK
                }
                val bioOnlyStatus = bm.canAuthenticate(BiometricManager.Authenticators.BIOMETRIC_WEAK)
                val status = bm.canAuthenticate(authenticators)
                val bioType = when {
                    bioOnlyStatus == BiometricManager.BIOMETRIC_SUCCESS -> "biometric"
                    allowDeviceCredential && hasDeviceCredential -> "passcode"
                    else -> "none"
                }
                return when (status) {
                    BiometricManager.BIOMETRIC_SUCCESS -> BiometricProbe(true, bioType, null)
                    BiometricManager.BIOMETRIC_ERROR_NONE_ENROLLED ->
                        BiometricProbe(false, "none", "尚未录入生物识别或设备锁屏凭据")
                    BiometricManager.BIOMETRIC_ERROR_NO_HARDWARE ->
                        BiometricProbe(false, "none", "设备无生物识别硬件")
                    BiometricManager.BIOMETRIC_ERROR_HW_UNAVAILABLE ->
                        BiometricProbe(false, "none", "生物识别硬件当前不可用")
                    else ->
                        BiometricProbe(false, "none", "当前设备不可使用本地身份验证")
                }
            }
        } else if (Build.VERSION.SDK_INT == Build.VERSION_CODES.Q) {
            val bm = appContext.getSystemService(BiometricManager::class.java)
            if (bm != null) {
                val status = bm.canAuthenticate()
                if (status == BiometricManager.BIOMETRIC_SUCCESS) {
                    return BiometricProbe(true, "biometric", null)
                }
                if (allowDeviceCredential && hasDeviceCredential) {
                    return BiometricProbe(true, "passcode", null)
                }
                return BiometricProbe(false, "none", "生物识别或设备锁屏凭据不可用")
            }
        }

        if (allowDeviceCredential && hasDeviceCredential) {
            return BiometricProbe(true, if (hasBiometricHardware) "biometric" else "passcode", null)
        }
        return BiometricProbe(
            canEvaluate = false,
            biometryType = "none",
            error = "当前系统版本或设备状态不支持本地身份验证",
        )
    }

    private fun handleLocalAuthCanEvaluate(call: MethodCall, result: MethodChannel.Result) {
        val allowDeviceCredential = call.argument<Boolean>("allowDeviceCredential") ?: true
        val probe = runCatching { probeLocalAuth(allowDeviceCredential) }.getOrElse {
            BiometricProbe(false, "none", it.message ?: "检测生物识别能力失败")
        }
        val payload = LinkedHashMap<String, Any>()
        payload["ok"] = true
        payload["canEvaluate"] = probe.canEvaluate
        payload["biometryType"] = probe.biometryType
        if (!probe.error.isNullOrEmpty()) {
            payload["error"] = probe.error
        }
        replySafe(result) { it.success(payload) }
    }

    @Suppress("DEPRECATION")
    private fun handleLocalAuthAuthenticate(call: MethodCall, result: MethodChannel.Result) {
        val reason = (call.argument<String>("reason") ?: "").trim().ifEmpty { "验证身份以继续" }
        val allowDeviceCredential = call.argument<Boolean>("allowDeviceCredential") ?: true
        val cancelTitle = (call.argument<String>("cancelTitle") ?: "").trim().ifEmpty { "取消" }

        if (activity.isFinishing || activity.isDestroyed) {
            replySafe(result) {
                it.success(
                    mapOf(
                        "ok" to false,
                        "biometryType" to "none",
                        "reason" to "activity_unavailable",
                        "error" to "Activity 不可用",
                    )
                )
            }
            return
        }

        val probe = runCatching { probeLocalAuth(allowDeviceCredential) }.getOrElse {
            BiometricProbe(false, "none", it.message ?: "检测生物识别能力失败")
        }
        if (!probe.canEvaluate) {
            replySafe(result) {
                it.success(
                    mapOf(
                        "ok" to false,
                        "biometryType" to probe.biometryType,
                        "reason" to "not_available",
                        "error" to (probe.error ?: "当前设备不支持本地身份验证"),
                    )
                )
            }
            return
        }

        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.P) {
            replySafe(result) {
                it.success(
                    mapOf(
                        "ok" to false,
                        "biometryType" to probe.biometryType,
                        "reason" to "unsupported_sdk",
                        "error" to "Android 9 以下不支持系统生物识别弹窗",
                    )
                )
            }
            return
        }

        val answered = AtomicBoolean(false)
        fun finishOnce(payload: Map<String, Any>) {
            if (answered.compareAndSet(false, true)) {
                replySafe(result) { it.success(payload) }
            }
        }

        activity.runOnUiThread {
            if (activity.isFinishing || activity.isDestroyed) {
                finishOnce(
                    mapOf(
                        "ok" to false,
                        "biometryType" to probe.biometryType,
                        "reason" to "activity_unavailable",
                        "error" to "Activity 不可用",
                    )
                )
                return@runOnUiThread
            }
            runCatching {
                val mainExecutor = ContextCompat.getMainExecutor(activity)
                val builder = BiometricPrompt.Builder(activity)
                    .setTitle("身份验证")
                    .setDescription(reason)

                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    if (allowDeviceCredential) {
                        builder.setAllowedAuthenticators(
                            BiometricManager.Authenticators.BIOMETRIC_WEAK or
                                BiometricManager.Authenticators.DEVICE_CREDENTIAL
                        )
                    } else {
                        builder.setAllowedAuthenticators(BiometricManager.Authenticators.BIOMETRIC_WEAK)
                        builder.setNegativeButton(cancelTitle, mainExecutor) { _, _ ->
                            finishOnce(
                                mapOf(
                                    "ok" to false,
                                    "biometryType" to probe.biometryType,
                                    "reason" to "user_canceled",
                                    "error" to "用户取消了身份验证",
                                )
                            )
                        }
                    }
                } else if (Build.VERSION.SDK_INT == Build.VERSION_CODES.Q) {
                    if (allowDeviceCredential) {
                        builder.setDeviceCredentialAllowed(true)
                    } else {
                        builder.setNegativeButton(cancelTitle, mainExecutor) { _, _ ->
                            finishOnce(
                                mapOf(
                                    "ok" to false,
                                    "biometryType" to probe.biometryType,
                                    "reason" to "user_canceled",
                                    "error" to "用户取消了身份验证",
                                )
                            )
                        }
                    }
                } else {
                    builder.setNegativeButton(cancelTitle, mainExecutor) { _, _ ->
                        finishOnce(
                            mapOf(
                                "ok" to false,
                                "biometryType" to probe.biometryType,
                                "reason" to "user_canceled",
                                "error" to "用户取消了身份验证",
                            )
                        )
                    }
                }

                val prompt = builder.build()
                val cancellationSignal = CancellationSignal()
                prompt.authenticate(
                    cancellationSignal,
                    mainExecutor,
                    object : BiometricPrompt.AuthenticationCallback() {
                        override fun onAuthenticationSucceeded(authResult: BiometricPrompt.AuthenticationResult?) {
                            finishOnce(
                                mapOf(
                                    "ok" to true,
                                    "biometryType" to probe.biometryType,
                                )
                            )
                        }

                        override fun onAuthenticationError(errorCode: Int, errString: CharSequence?) {
                            finishOnce(
                                mapOf(
                                    "ok" to false,
                                    "biometryType" to probe.biometryType,
                                    "reason" to "auth_error",
                                    "error" to (errString?.toString() ?: "身份验证失败"),
                                )
                            )
                        }

                        override fun onAuthenticationFailed() {
                            // System prompt remains open for retries; wait for final error or success.
                        }
                    }
                )
            }.onFailure { err ->
                val isSecurityError = err is SecurityException
                val payload = LinkedHashMap<String, Any>()
                payload["ok"] = false
                payload["biometryType"] = probe.biometryType
                payload["reason"] = if (isSecurityError) "permission_denied" else "auth_exception"
                if (isSecurityError) {
                    payload["permissionDenied"] = true
                    payload["code"] = "permission_denied"
                }
                payload["error"] = err.message ?: if (isSecurityError) "缺少生物识别权限" else "启动系统身份验证失败"
                finishOnce(payload)
            }
        }
    }

    // -------------------------------------------------------------------------
    // 2. Calendar (CalendarContract)
    // -------------------------------------------------------------------------

    private fun hasPermission(permission: String): Boolean =
        runCatching {
            ContextCompat.checkSelfPermission(appContext, permission) == PackageManager.PERMISSION_GRANTED
        }.getOrDefault(false)

    private fun mapBridgeFailure(
        err: Throwable,
        fallbackMessage: String,
        deniedMessage: String,
    ): Map<String, Any> {
        if (err is SecurityException) {
            return mapOf(
                "ok" to false,
                "permissionDenied" to true,
                "code" to "permission_denied",
                "error" to deniedMessage,
            )
        }
        return mapOf("ok" to false, "error" to (err.message ?: fallbackMessage))
    }

    private fun parseDateMillis(raw: Any?): Long? {
        return when (raw) {
            is Number -> {
                val d = raw.toDouble()
                if (!d.isFinite()) return null
                if (kotlin.math.abs(d) > 10_000_000_000.0) d.toLong() else (d * 1000.0).toLong()
            }
            is String -> {
                val trimmed = raw.trim()
                if (trimmed.isEmpty()) return null
                trimmed.toDoubleOrNull()?.let { d ->
                    if (d.isFinite()) {
                        return if (kotlin.math.abs(d) > 10_000_000_000.0) d.toLong() else (d * 1000.0).toLong()
                    }
                }
                runCatching { Instant.parse(trimmed).toEpochMilli() }.getOrNull()
            }
            else -> null
        }
    }

    private fun formatIsoMillis(millis: Long): String {
        val sdf = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'", Locale.US)
        sdf.timeZone = TimeZone.getTimeZone("UTC")
        return sdf.format(Date(millis))
    }

    private fun colorIntToHex(color: Int): String = String.format(Locale.US, "#%06X", 0xFFFFFF and color)

    @SuppressLint("MissingPermission")
    private fun handleCalendarListCalendars(result: MethodChannel.Result) {
        if (!hasPermission(Manifest.permission.READ_CALENDAR)) {
            replySafe(result) {
                it.success(
                    mapOf(
                        "ok" to false,
                        "permissionDenied" to true,
                        "error" to "未授予日历读取权限",
                    )
                )
            }
            return
        }
        bgPool.execute {
            val payload = runCatching {
                val calendars = ArrayList<Map<String, Any>>()
                val projection = arrayOf(
                    CalendarContract.Calendars._ID,
                    CalendarContract.Calendars.CALENDAR_DISPLAY_NAME,
                    CalendarContract.Calendars.ACCOUNT_NAME,
                    CalendarContract.Calendars.ACCOUNT_TYPE,
                    CalendarContract.Calendars.CALENDAR_COLOR,
                    CalendarContract.Calendars.CALENDAR_ACCESS_LEVEL,
                )
                appContext.contentResolver.query(
                    CalendarContract.Calendars.CONTENT_URI,
                    projection,
                    null,
                    null,
                    null,
                )?.use { cursor ->
                    val idIdx = cursor.getColumnIndex(CalendarContract.Calendars._ID)
                    val titleIdx = cursor.getColumnIndex(CalendarContract.Calendars.CALENDAR_DISPLAY_NAME)
                    val accountIdx = cursor.getColumnIndex(CalendarContract.Calendars.ACCOUNT_NAME)
                    val accountTypeIdx = cursor.getColumnIndex(CalendarContract.Calendars.ACCOUNT_TYPE)
                    val colorIdx = cursor.getColumnIndex(CalendarContract.Calendars.CALENDAR_COLOR)
                    val accessIdx = cursor.getColumnIndex(CalendarContract.Calendars.CALENDAR_ACCESS_LEVEL)
                    while (cursor.moveToNext()) {
                        val id = if (idIdx >= 0) cursor.getLong(idIdx).toString() else ""
                        val title = if (titleIdx >= 0) cursor.getString(titleIdx) ?: "" else ""
                        val source = if (accountIdx >= 0) cursor.getString(accountIdx) ?: "" else ""
                        val accountType = if (accountTypeIdx >= 0) cursor.getString(accountTypeIdx) ?: "" else ""
                        val access = if (accessIdx >= 0) cursor.getInt(accessIdx) else 0
                        val item = LinkedHashMap<String, Any>()
                        item["id"] = id
                        item["title"] = title
                        item["type"] = if (accountType == CalendarContract.ACCOUNT_TYPE_LOCAL) "local" else "calDAV"
                        item["allowsContentModifications"] = access >= CalendarContract.Calendars.CAL_ACCESS_CONTRIBUTOR
                        item["source"] = source
                        if (colorIdx >= 0 && !cursor.isNull(colorIdx)) {
                            item["color"] = colorIntToHex(cursor.getInt(colorIdx))
                        }
                        calendars.add(item)
                    }
                }
                mapOf("ok" to true, "calendars" to calendars)
            }.getOrElse { err ->
                mapBridgeFailure(err, "读取日历列表失败", "日历读取权限被系统拒绝")
            }
            replySafe(result) { it.success(payload) }
        }
    }

    @SuppressLint("MissingPermission")
    private fun handleCalendarListEvents(call: MethodCall, result: MethodChannel.Result) {
        if (!hasPermission(Manifest.permission.READ_CALENDAR)) {
            replySafe(result) {
                it.success(
                    mapOf(
                        "ok" to false,
                        "permissionDenied" to true,
                        "error" to "未授予日历读取权限",
                    )
                )
            }
            return
        }
        val now = System.currentTimeMillis()
        val startMs = parseDateMillis(call.argument<Any>("startDate")) ?: (now - 7L * 86_400_000L)
        val rawEndMs = parseDateMillis(call.argument<Any>("endDate")) ?: (now + 30L * 86_400_000L)
        val endMs = if (rawEndMs >= startMs) rawEndMs else (startMs + 86_400_000L)
        val rawCalendarIds = (call.argument<List<*>>("calendarIds") ?: emptyList<Any>())
            .mapNotNull { it?.toString()?.trim()?.takeIf { s -> s.isNotEmpty() } }
        val calendarIds = rawCalendarIds.mapNotNull { it.toLongOrNull() }.toSet()
        if (rawCalendarIds.isNotEmpty() && calendarIds.isEmpty()) {
            replySafe(result) { it.success(mapOf("ok" to true, "events" to emptyList<Any>())) }
            return
        }
        val limit = (call.argument<Number>("limit")?.toInt() ?: 200).coerceIn(1, 1000)

        bgPool.execute {
            val payload = runCatching {
                val events = ArrayList<Map<String, Any>>()
                val projection = arrayOf(
                    CalendarContract.Events._ID,
                    CalendarContract.Events.CALENDAR_ID,
                    CalendarContract.Events.TITLE,
                    CalendarContract.Events.DESCRIPTION,
                    CalendarContract.Events.EVENT_LOCATION,
                    CalendarContract.Events.DTSTART,
                    CalendarContract.Events.DTEND,
                    CalendarContract.Events.ALL_DAY,
                )
                val selection = "(${CalendarContract.Events.DELETED} != 1) AND " +
                    "(${CalendarContract.Events.DTSTART} <= ?) AND " +
                    "(${CalendarContract.Events.DTEND} >= ? OR ${CalendarContract.Events.DTSTART} >= ?)"
                val selectionArgs = arrayOf(endMs.toString(), startMs.toString(), startMs.toString())
                appContext.contentResolver.query(
                    CalendarContract.Events.CONTENT_URI,
                    projection,
                    selection,
                    selectionArgs,
                    "${CalendarContract.Events.DTSTART} ASC",
                )?.use { cursor ->
                    val idIdx = cursor.getColumnIndex(CalendarContract.Events._ID)
                    val calIdx = cursor.getColumnIndex(CalendarContract.Events.CALENDAR_ID)
                    val titleIdx = cursor.getColumnIndex(CalendarContract.Events.TITLE)
                    val descIdx = cursor.getColumnIndex(CalendarContract.Events.DESCRIPTION)
                    val locIdx = cursor.getColumnIndex(CalendarContract.Events.EVENT_LOCATION)
                    val startIdx = cursor.getColumnIndex(CalendarContract.Events.DTSTART)
                    val endIdx = cursor.getColumnIndex(CalendarContract.Events.DTEND)
                    val allDayIdx = cursor.getColumnIndex(CalendarContract.Events.ALL_DAY)
                    while (cursor.moveToNext() && events.size < limit) {
                        val calId = if (calIdx >= 0) cursor.getLong(calIdx) else -1L
                        if (calendarIds.isNotEmpty() && !calendarIds.contains(calId)) continue
                        val evStart = if (startIdx >= 0) cursor.getLong(startIdx) else startMs
                        val evEndRaw = if (endIdx >= 0 && !cursor.isNull(endIdx)) cursor.getLong(endIdx) else evStart
                        val evEnd = if (evEndRaw >= evStart) evEndRaw else evStart
                        val item = LinkedHashMap<String, Any>()
                        item["id"] = if (idIdx >= 0) cursor.getLong(idIdx).toString() else ""
                        item["calendarId"] = calId.toString()
                        item["title"] = if (titleIdx >= 0) cursor.getString(titleIdx) ?: "" else ""
                        item["startDate"] = formatIsoMillis(evStart)
                        item["endDate"] = formatIsoMillis(evEnd)
                        item["startTimestampMs"] = evStart
                        item["endTimestampMs"] = evEnd
                        item["isAllDay"] = allDayIdx >= 0 && cursor.getInt(allDayIdx) == 1
                        val notes = if (descIdx >= 0) cursor.getString(descIdx) else null
                        if (!notes.isNullOrEmpty()) item["notes"] = notes
                        val loc = if (locIdx >= 0) cursor.getString(locIdx) else null
                        if (!loc.isNullOrEmpty()) item["location"] = loc
                        events.add(item)
                    }
                }
                mapOf("ok" to true, "events" to events)
            }.getOrElse { err ->
                mapBridgeFailure(err, "读取日历日程失败", "日历读取权限被系统拒绝")
            }
            replySafe(result) { it.success(payload) }
        }
    }

    @SuppressLint("MissingPermission")
    private fun handleCalendarCreateEvent(call: MethodCall, result: MethodChannel.Result) {
        if (!hasPermission(Manifest.permission.WRITE_CALENDAR)) {
            replySafe(result) {
                it.success(
                    mapOf(
                        "ok" to false,
                        "permissionDenied" to true,
                        "error" to "未授予日历写入权限",
                    )
                )
            }
            return
        }
        val title = (call.argument<String>("title") ?: "").trim()
        if (title.isEmpty()) {
            replySafe(result) { it.success(mapOf("ok" to false, "error" to "日程标题不能为空")) }
            return
        }
        val startMs = parseDateMillis(call.argument<Any>("startDate")) ?: System.currentTimeMillis()
        val rawEndMs = parseDateMillis(call.argument<Any>("endDate")) ?: (startMs + 3_600_000L)
        val endMs = if (rawEndMs >= startMs) rawEndMs else (startMs + 3_600_000L)
        val notes = call.argument<String>("notes")
        val location = call.argument<String>("location")
        val isAllDay = call.argument<Boolean>("isAllDay") ?: false
        val requestedCalendarId = call.argument<String>("calendarId")?.trim()?.toLongOrNull()

        bgPool.execute {
            val payload = runCatching {
                val targetCalId = requestedCalendarId ?: resolveDefaultWritableCalendarId()
                if (targetCalId == null) {
                    return@runCatching mapOf("ok" to false, "error" to "未找到可写入的目标日历")
                }
                val values = ContentValues().apply {
                    put(CalendarContract.Events.CALENDAR_ID, targetCalId)
                    put(CalendarContract.Events.TITLE, title)
                    put(CalendarContract.Events.DTSTART, startMs)
                    put(CalendarContract.Events.DTEND, endMs)
                    put(CalendarContract.Events.ALL_DAY, if (isAllDay) 1 else 0)
                    put(CalendarContract.Events.EVENT_TIMEZONE, TimeZone.getDefault().id)
                    if (!notes.isNullOrEmpty()) put(CalendarContract.Events.DESCRIPTION, notes)
                    if (!location.isNullOrEmpty()) put(CalendarContract.Events.EVENT_LOCATION, location)
                }
                val insertedUri = appContext.contentResolver.insert(CalendarContract.Events.CONTENT_URI, values)
                val eventId = insertedUri?.lastPathSegment ?: ""
                if (eventId.isEmpty()) {
                    return@runCatching mapOf("ok" to false, "error" to "创建日历日程失败")
                }
                val eventMap = LinkedHashMap<String, Any>()
                eventMap["id"] = eventId
                eventMap["calendarId"] = targetCalId.toString()
                eventMap["title"] = title
                eventMap["startDate"] = formatIsoMillis(startMs)
                eventMap["endDate"] = formatIsoMillis(endMs)
                eventMap["startTimestampMs"] = startMs
                eventMap["endTimestampMs"] = endMs
                eventMap["isAllDay"] = isAllDay
                if (!notes.isNullOrEmpty()) eventMap["notes"] = notes
                if (!location.isNullOrEmpty()) eventMap["location"] = location
                mapOf("ok" to true, "id" to eventId, "event" to eventMap)
            }.getOrElse { err ->
                mapBridgeFailure(err, "创建日历日程失败", "日历写入权限被系统拒绝")
            }
            replySafe(result) { it.success(payload) }
        }
    }

    @SuppressLint("MissingPermission")
    private fun resolveDefaultWritableCalendarId(): Long? {
        if (!hasPermission(Manifest.permission.READ_CALENDAR)) return null
        val projection = arrayOf(
            CalendarContract.Calendars._ID,
            CalendarContract.Calendars.IS_PRIMARY,
            CalendarContract.Calendars.CALENDAR_ACCESS_LEVEL,
        )
        var fallbackId: Long? = null
        appContext.contentResolver.query(
            CalendarContract.Calendars.CONTENT_URI,
            projection,
            "${CalendarContract.Calendars.CALENDAR_ACCESS_LEVEL} >= ?",
            arrayOf(CalendarContract.Calendars.CAL_ACCESS_CONTRIBUTOR.toString()),
            null,
        )?.use { cursor ->
            val idIdx = cursor.getColumnIndex(CalendarContract.Calendars._ID)
            val primaryIdx = cursor.getColumnIndex(CalendarContract.Calendars.IS_PRIMARY)
            while (cursor.moveToNext()) {
                val id = if (idIdx >= 0) cursor.getLong(idIdx) else continue
                if (fallbackId == null) fallbackId = id
                if (primaryIdx >= 0 && cursor.getInt(primaryIdx) == 1) {
                    return id
                }
            }
        }
        return fallbackId
    }

    @SuppressLint("MissingPermission")
    private fun handleCalendarDeleteEvent(call: MethodCall, result: MethodChannel.Result) {
        if (!hasPermission(Manifest.permission.WRITE_CALENDAR)) {
            replySafe(result) {
                it.success(
                    mapOf(
                        "ok" to false,
                        "permissionDenied" to true,
                        "error" to "未授予日历写入权限",
                    )
                )
            }
            return
        }
        val eventId = (call.argument<String>("id") ?: "").trim().toLongOrNull()
        if (eventId == null) {
            replySafe(result) { it.success(mapOf("ok" to false, "error" to "无效的日程 id")) }
            return
        }
        bgPool.execute {
            val payload = runCatching {
                val uri = ContentUris.withAppendedId(CalendarContract.Events.CONTENT_URI, eventId)
                val rows = appContext.contentResolver.delete(uri, null, null)
                if (rows > 0) {
                    mapOf("ok" to true, "deleted" to true, "id" to eventId.toString())
                } else {
                    mapOf("ok" to false, "error" to "未找到对应日程")
                }
            }.getOrElse { err ->
                mapBridgeFailure(err, "删除日历日程失败", "日历写入权限被系统拒绝")
            }
            replySafe(result) { it.success(payload) }
        }
    }

    // -------------------------------------------------------------------------
    // 3. Contacts (ContactsContract)
    // -------------------------------------------------------------------------

    private class ContactAccumulator(val id: String) {
        var displayName: String = ""
        var givenName: String = ""
        var familyName: String = ""
        var organization: String = ""
        val phones = LinkedHashSet<String>()
        val emails = LinkedHashSet<String>()

        fun toMap(): Map<String, Any> = mapOf(
            "id" to id,
            "givenName" to givenName,
            "familyName" to familyName,
            "displayName" to displayName.ifEmpty {
                listOf(givenName, familyName).filter { it.isNotEmpty() }.joinToString(" ").ifEmpty { organization }
            },
            "organization" to organization,
            "phones" to phones.toList(),
            "emails" to emails.toList(),
        )
    }

    @SuppressLint("MissingPermission")
    private fun loadSafeContacts(): List<ContactAccumulator> {
        val map = LinkedHashMap<String, ContactAccumulator>()
        val resolver = appContext.contentResolver

        val projection = arrayOf(
            ContactsContract.Data.CONTACT_ID,
            ContactsContract.Data.DISPLAY_NAME_PRIMARY,
            ContactsContract.Data.MIMETYPE,
            ContactsContract.Data.DATA1,
            ContactsContract.Data.DATA2,
            ContactsContract.Data.DATA3,
        )
        val selection = "${ContactsContract.Data.MIMETYPE} IN (?, ?, ?, ?)"
        val selectionArgs = arrayOf(
            ContactsContract.CommonDataKinds.StructuredName.CONTENT_ITEM_TYPE,
            ContactsContract.CommonDataKinds.Phone.CONTENT_ITEM_TYPE,
            ContactsContract.CommonDataKinds.Email.CONTENT_ITEM_TYPE,
            ContactsContract.CommonDataKinds.Organization.CONTENT_ITEM_TYPE,
        )
        resolver.query(
            ContactsContract.Data.CONTENT_URI,
            projection,
            selection,
            selectionArgs,
            "${ContactsContract.Data.CONTACT_ID} ASC",
        )?.use { cursor ->
            val idIdx = cursor.getColumnIndex(ContactsContract.Data.CONTACT_ID)
            val displayIdx = cursor.getColumnIndex(ContactsContract.Data.DISPLAY_NAME_PRIMARY)
            val mimeIdx = cursor.getColumnIndex(ContactsContract.Data.MIMETYPE)
            val d1Idx = cursor.getColumnIndex(ContactsContract.Data.DATA1)
            val d2Idx = cursor.getColumnIndex(ContactsContract.Data.DATA2)
            val d3Idx = cursor.getColumnIndex(ContactsContract.Data.DATA3)
            while (cursor.moveToNext()) {
                val cid = if (idIdx >= 0) cursor.getString(idIdx) ?: continue else continue
                val acc = map.getOrPut(cid) { ContactAccumulator(cid) }
                if (acc.displayName.isEmpty() && displayIdx >= 0) {
                    acc.displayName = cursor.getString(displayIdx) ?: ""
                }
                val mime = if (mimeIdx >= 0) cursor.getString(mimeIdx) ?: "" else ""
                val d1 = if (d1Idx >= 0) cursor.getString(d1Idx)?.trim() ?: "" else ""
                val d2 = if (d2Idx >= 0) cursor.getString(d2Idx)?.trim() ?: "" else ""
                val d3 = if (d3Idx >= 0) cursor.getString(d3Idx)?.trim() ?: "" else ""
                when (mime) {
                    ContactsContract.CommonDataKinds.StructuredName.CONTENT_ITEM_TYPE -> {
                        if (d2.isNotEmpty() && acc.givenName.isEmpty()) acc.givenName = d2
                        if (d3.isNotEmpty() && acc.familyName.isEmpty()) acc.familyName = d3
                    }
                    ContactsContract.CommonDataKinds.Phone.CONTENT_ITEM_TYPE -> {
                        if (d1.isNotEmpty()) acc.phones.add(d1)
                    }
                    ContactsContract.CommonDataKinds.Email.CONTENT_ITEM_TYPE -> {
                        if (d1.isNotEmpty()) acc.emails.add(d1)
                    }
                    ContactsContract.CommonDataKinds.Organization.CONTENT_ITEM_TYPE -> {
                        if (d1.isNotEmpty() && acc.organization.isEmpty()) acc.organization = d1
                    }
                }
            }
        }
        return map.values.toList()
    }

    private fun handleContactsSearch(call: MethodCall, result: MethodChannel.Result) {
        if (!hasPermission(Manifest.permission.READ_CONTACTS)) {
            replySafe(result) {
                it.success(
                    mapOf(
                        "ok" to false,
                        "permissionDenied" to true,
                        "error" to "未授予通讯录读取权限",
                    )
                )
            }
            return
        }
        val query = (call.argument<String>("query") ?: "").trim().lowercase(Locale.ROOT)
        val limit = (call.argument<Number>("limit")?.toInt() ?: 50).coerceIn(1, 500)
        bgPool.execute {
            val payload = runCatching {
                val all = loadSafeContacts()
                val matched = ArrayList<Map<String, Any>>()
                for (c in all) {
                    if (query.isEmpty() ||
                        c.displayName.lowercase(Locale.ROOT).contains(query) ||
                        c.givenName.lowercase(Locale.ROOT).contains(query) ||
                        c.familyName.lowercase(Locale.ROOT).contains(query) ||
                        c.organization.lowercase(Locale.ROOT).contains(query) ||
                        c.phones.any { it.lowercase(Locale.ROOT).contains(query) } ||
                        c.emails.any { it.lowercase(Locale.ROOT).contains(query) }
                    ) {
                        matched.add(c.toMap())
                        if (matched.size >= limit) break
                    }
                }
                mapOf("ok" to true, "contacts" to matched, "total" to matched.size)
            }.getOrElse { err ->
                mapBridgeFailure(err, "搜索通讯录失败", "通讯录读取权限被系统拒绝")
            }
            replySafe(result) { it.success(payload) }
        }
    }

    private fun handleContactsGetAll(call: MethodCall, result: MethodChannel.Result) {
        if (!hasPermission(Manifest.permission.READ_CONTACTS)) {
            replySafe(result) {
                it.success(
                    mapOf(
                        "ok" to false,
                        "permissionDenied" to true,
                        "error" to "未授予通讯录读取权限",
                    )
                )
            }
            return
        }
        val limit = (call.argument<Number>("limit")?.toInt() ?: 200).coerceIn(1, 1000)
        val offset = (call.argument<Number>("offset")?.toInt() ?: 0).coerceAtLeast(0)
        bgPool.execute {
            val payload = runCatching {
                val all = loadSafeContacts()
                val slice = if (offset >= all.size) {
                    emptyList()
                } else {
                    all.subList(offset, minOf(all.size, offset + limit)).map { it.toMap() }
                }
                mapOf("ok" to true, "contacts" to slice, "total" to all.size)
            }.getOrElse { err ->
                mapBridgeFailure(err, "读取通讯录失败", "通讯录读取权限被系统拒绝")
            }
            replySafe(result) { it.success(payload) }
        }
    }

    // -------------------------------------------------------------------------
    // 5. Device Status & Brightness
    // -------------------------------------------------------------------------

    @Suppress("DEPRECATION")
    private fun handleDeviceGetStatus(result: MethodChannel.Result) {
        val batteryIntent = runCatching {
            appContext.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
        }.getOrNull()

        val batteryLevel: Double = if (batteryIntent != null) {
            val level = batteryIntent.getIntExtra(BatteryManager.EXTRA_LEVEL, -1)
            val scale = batteryIntent.getIntExtra(BatteryManager.EXTRA_SCALE, -1)
            if (level >= 0 && scale > 0) (level.toDouble() / scale.toDouble()).coerceIn(0.0, 1.0) else -1.0
        } else {
            -1.0
        }

        val batteryState: String = when (batteryIntent?.getIntExtra(BatteryManager.EXTRA_STATUS, -1)) {
            BatteryManager.BATTERY_STATUS_CHARGING -> "charging"
            BatteryManager.BATTERY_STATUS_FULL -> "full"
            BatteryManager.BATTERY_STATUS_DISCHARGING,
            BatteryManager.BATTERY_STATUS_NOT_CHARGING -> "unplugged"
            else -> "unknown"
        }

        val powerManager = appContext.getSystemService(Context.POWER_SERVICE) as? PowerManager
        val isLowPowerMode = runCatching { powerManager?.isPowerSaveMode == true }.getOrDefault(false)

        val winBrightness = runCatching { activity.window?.attributes?.screenBrightness ?: -1f }.getOrDefault(-1f)
        val brightness: Double = if (winBrightness >= 0f) {
            winBrightness.toDouble().coerceIn(0.0, 1.0)
        } else {
            val sysRaw = runCatching {
                Settings.System.getInt(appContext.contentResolver, Settings.System.SCREEN_BRIGHTNESS, -1)
            }.getOrDefault(-1)
            if (sysRaw >= 0) (sysRaw.toDouble() / 255.0).coerceIn(0.0, 1.0) else -1.0
        }

        val rotation = runCatching {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                activity.display?.rotation ?: Surface.ROTATION_0
            } else {
                activity.windowManager.defaultDisplay.rotation
            }
        }.getOrDefault(Surface.ROTATION_0)
        val configOrientation = activity.resources.configuration.orientation
        val orientation = when (configOrientation) {
            Configuration.ORIENTATION_LANDSCAPE ->
                if (rotation == Surface.ROTATION_270) "landscapeRight" else "landscapeLeft"
            Configuration.ORIENTATION_PORTRAIT ->
                if (rotation == Surface.ROTATION_180) "portraitUpsideDown" else "portrait"
            else -> "unknown"
        }

        replySafe(result) {
            it.success(
                mapOf(
                    "ok" to true,
                    "batteryLevel" to batteryLevel,
                    "batteryState" to batteryState,
                    "isLowPowerMode" to isLowPowerMode,
                    "brightness" to brightness,
                    "orientation" to orientation,
                    "platform" to "android",
                )
            )
        }
    }

    private fun handleDeviceSetBrightness(call: MethodCall, result: MethodChannel.Result) {
        val raw = call.argument<Number>("brightness")?.toDouble()
        if (raw == null || !raw.isFinite()) {
            replySafe(result) { it.success(mapOf("ok" to false, "error" to "缺少有效的 brightness 参数（0.0..1.0）")) }
            return
        }
        val clamped = raw.coerceIn(0.0, 1.0)
        if (activity.isFinishing || activity.isDestroyed) {
            replySafe(result) { it.success(mapOf("ok" to false, "error" to "Activity 不可用")) }
            return
        }
        activity.runOnUiThread {
            val ok = runCatching {
                val window = activity.window ?: return@runCatching false
                val attrs = window.attributes
                attrs.screenBrightness = clamped.toFloat()
                window.attributes = attrs
                true
            }.getOrDefault(false)
            replySafe(result) {
                if (ok) {
                    it.success(mapOf("ok" to true, "brightness" to clamped))
                } else {
                    it.success(mapOf("ok" to false, "error" to "设置窗口屏幕亮度失败"))
                }
            }
        }
    }
}
