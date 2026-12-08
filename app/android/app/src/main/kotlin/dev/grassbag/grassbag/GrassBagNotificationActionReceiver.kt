package dev.grassbag.grassbag

import android.app.NotificationManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

class GrassBagNotificationActionReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent?) {
        if (intent == null || intent.action != ACTION_APPROVAL_DECISION) return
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
            context.applicationContext,
            mapOf(
                "interactionId" to interactionId,
                "decision" to decision,
                "hostId" to hostId,
                "sessionId" to sessionId,
            ),
            onSettled = { runCatching { pendingAsync?.finish() } }
        )
    }

    companion object {
        const val ACTION_APPROVAL_DECISION = "dev.grassbag.grassbag.ACTION_APPROVAL_DECISION"
        const val EXTRA_DECISION = "gb_decision"
        const val EXTRA_NOTIFY_TAG = "gb_notify_tag"
        const val EXTRA_NOTIFY_ID = "gb_notify_id"
    }
}
