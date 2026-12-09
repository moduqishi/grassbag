package dev.grassbag.grassbag

import android.app.NotificationManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import androidx.core.app.RemoteInput

class GrassBagNotificationActionReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent?) {
        if (intent == null) return
        val appCtx = context.applicationContext
        AdbPrivilegeController.init(appCtx)

        when (intent.action) {
            ACTION_ADB_PAIR_INPUT -> {
                val results = RemoteInput.getResultsFromIntent(intent)
                val input = results?.getCharSequence(AdbPrivilegeController.KEY_PAIRING_REMOTE_INPUT)
                    ?.toString()
                    ?.trim()
                    .orEmpty()
                val pendingAsync = goAsync()
                AdbPrivilegeController.handleNotificationPairingInput(input) {
                    runCatching { pendingAsync?.finish() }
                }
                return
            }
            ACTION_ADB_PAIR_CANCEL -> {
                val pendingAsync = goAsync()
                Thread({
                    try {
                        AdbPrivilegeController.stopWirelessPairingModeSync(clearMessage = true)
                    } finally {
                        runCatching { pendingAsync?.finish() }
                    }
                }, "gb-adb-pair-cancel").start()
                return
            }
            ACTION_ADB_GRANT_ALL -> {
                val pendingAsync = goAsync()
                Thread({
                    try {
                        val res = AdbPrivilegeController.grantAllPermissionsSync()
                        AdbPrivilegeController.cancelPairingNotification()
                        if (res["ok"] == true) {
                            val ch = res["channelLabel"]?.toString() ?: "本机 ADB"
                            GrassBagEngineService.postAlertNotification(
                                ctx = appCtx,
                                heading = "已一键开放全部系统权限",
                                detail = "已通过 $ch 自动开启无障碍屏幕操控、悬浮窗、后台保活、文件存储与通知权限。",
                                tag = "adb_grant_all_done",
                                kind = "adb_grant_done"
                            )
                        }
                    } finally {
                        runCatching { pendingAsync?.finish() }
                    }
                }, "gb-adb-grant-all").start()
                return
            }
            ACTION_APPROVAL_DECISION -> {
                val interactionId = intent.getStringExtra(GrassBagEngineService.EXTRA_INTERACTION_ID)?.trim().orEmpty()
                val decision = intent.getStringExtra(EXTRA_DECISION)?.trim().orEmpty()
                val hostId = intent.getStringExtra(GrassBagEngineService.EXTRA_HOST_ID)?.trim().orEmpty()
                val sessionId = intent.getStringExtra(GrassBagEngineService.EXTRA_SESSION_ID)?.trim().orEmpty()
                val tag = intent.getStringExtra(EXTRA_NOTIFY_TAG)?.trim().orEmpty()
                val notifId = intent.getIntExtra(EXTRA_NOTIFY_ID, -1)

                val mgr = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
                runCatching {
                    if (tag.isNotEmpty()) {
                        mgr?.cancel(tag, GrassBagEngineService.ALERT_TAG_NOTIF_ID)
                    } else if (notifId >= 0) {
                        mgr?.cancel(notifId)
                    }
                }

                if (interactionId.isEmpty() || (decision != "allow" && decision != "deny")) return
                val pendingAsync = goAsync()
                GrassBagBridgePlugin.dispatchNotificationAction(
                    appCtx,
                    mapOf(
                        "interactionId" to interactionId,
                        "decision" to decision,
                        "hostId" to hostId,
                        "sessionId" to sessionId,
                    ),
                    onSettled = { runCatching { pendingAsync?.finish() } }
                )
            }
        }
    }

    companion object {
        const val ACTION_APPROVAL_DECISION = "dev.grassbag.grassbag.ACTION_APPROVAL_DECISION"
        const val ACTION_ADB_PAIR_INPUT = "dev.grassbag.grassbag.ACTION_ADB_PAIR_INPUT"
        const val ACTION_ADB_PAIR_CANCEL = "dev.grassbag.grassbag.ACTION_ADB_PAIR_CANCEL"
        const val ACTION_ADB_GRANT_ALL = "dev.grassbag.grassbag.ACTION_ADB_GRANT_ALL"
        const val EXTRA_DECISION = "gb_decision"
        const val EXTRA_NOTIFY_TAG = "gb_notify_tag"
        const val EXTRA_NOTIFY_ID = "gb_notify_id"
    }
}
