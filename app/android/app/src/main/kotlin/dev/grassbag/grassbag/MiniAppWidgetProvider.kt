package dev.grassbag.grassbag

import android.app.Activity
import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.util.AtomicFile
import android.widget.RemoteViews
import androidx.core.net.toUri
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.File
import java.io.RandomAccessFile

/** Runs only in :mini_cards. Framework updates render the last approved numbers;
 * they never bootstrap Flutter, DSH, a script, a timer or a network request. */
class MiniAppWidgetProvider : AppWidgetProvider() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action == MiniAppCards.PINNED) {
            MiniAppCards.accept(context, intent)
        } else {
            super.onReceive(context, intent)
        }
    }

    override fun onUpdate(context: Context, manager: AppWidgetManager, ids: IntArray) {
        MiniAppCards.redraw(context, ids)
    }

    override fun onDeleted(context: Context, ids: IntArray) {
        MiniAppCards.deleted(context, ids)
    }

    override fun onRestored(context: Context, oldIds: IntArray, newIds: IntArray) {
        MiniAppCards.restored(context, oldIds, newIds)
    }
}

internal object MiniAppCards {
    const val OPEN = "dev.grassbag.grassbag.CARD_OPEN"
    const val PINNED = "dev.grassbag.grassbag.CARD_PINNED"
    private const val ID = AppWidgetManager.EXTRA_APPWIDGET_ID
    private fun component(c: Context) = ComponentName(c, MiniAppWidgetProvider::class.java)
    private fun ours(c: Context) = AppWidgetManager.getInstance(c).getAppWidgetIds(component(c)).toSet()

    // SharedPreferences isn't multiprocess-safe. Serialize this small, bounded ledger
    // across the foreground app and the isolated receiver, including publication order.
    @Synchronized
    private fun <T> access(c: Context, block: (WidgetLedger, () -> Unit) -> T): T {
        val path = c.noBackupFilesDir
        RandomAccessFile(File(path, "progress-card.lock"), "rw").use { guard ->
            guard.channel.lock().use {
                val file = AtomicFile(File(path, "progress-card.v1"))
                val ledger = runCatching {
                    DataInputStream(file.openRead().buffered()).use(WidgetLedger::read)
                }.getOrNull() ?: WidgetLedger()
                ledger.prune(System.currentTimeMillis())
                return block(ledger) {
                    val stream = file.startWrite()
                    try {
                        ledger.write(DataOutputStream(stream.buffered()))
                        file.finishWrite(stream)
                    } catch (e: Exception) {
                        file.failWrite(stream)
                        throw e
                    }
                }
            }
        }
    }

    // Never report launcher approval on requestPinAppWidget's boolean return.
    fun pin(activity: Activity, card: ProgressCard): String {
        if (Build.VERSION.SDK_INT < 28) return "unsupported"
        if (!card.valid()) return "invalid"
        if (activity.isFinishing || activity.isDestroyed) return "unavailable"
        val m = AppWidgetManager.getInstance(activity)
        if (!m.isRequestPinAppWidgetSupported) return "unsupported"
        val nonce = access(activity) { book, save ->
            book.request(card, System.currentTimeMillis())?.also { save() }
        } ?: return "unavailable"
        // A mutable *explicit, one-shot* callback is required for the framework to
        // attach the new widget ID. The ledger seals every other field, including title.
        val callback = Intent(activity, MiniAppWidgetProvider::class.java)
            .setAction(PINNED).setData("gbcard:pin/$nonce".toUri())
            .putExtra("nonce", nonce).putExtra("key", card.key).putExtra("label", card.label)
            .putExtra("value", card.value).putExtra("goal", card.goal)
        val mutable = if (Build.VERSION.SDK_INT >= 31) PendingIntent.FLAG_MUTABLE else 0
        val pending = PendingIntent.getBroadcast(activity, 0, callback, PendingIntent.FLAG_ONE_SHOT or mutable)
        var requested = false
        try {
            val options = Bundle().apply {
                putParcelable(AppWidgetManager.EXTRA_APPWIDGET_PREVIEW, views(activity, card))
            }
            requested = m.requestPinAppWidget(component(activity), options, pending)
            return if (requested) "requested" else "unsupported"
        } finally {
            if (!requested) {
                pending.cancel()
                access(activity) { book, save -> book.cancel(nonce); save() }
            }
        }
    }

    fun accept(c: Context, intent: Intent) {
        runCatching {
            val id = intent.getIntExtra(ID, 0)
            val nonce = intent.getStringExtra("nonce") ?: return
            if (intent.dataString != "gbcard:pin/$nonce") return
            val card = ProgressCard(intent.getStringExtra("key").orEmpty(),
                intent.getStringExtra("label").orEmpty(), intent.getIntExtra("value", -1),
                intent.getIntExtra("goal", -1))
            access(c) { book, save ->
                if (book.accept(nonce, card, id, ours(c), System.currentTimeMillis())) {
                    save()
                    render(c, book, id)
                }
            }
        }
    }

    fun active(c: Context, key: String) =
        Build.VERSION.SDK_INT >= 28 && MiniAppHomeGate.valid(key) &&
            access(c) { book, _ -> book.active(key) }

    fun publish(c: Context, key: String, value: Int, goal: Int) {
        access(c) { book, save ->
            val ids = book.publish(key, value, goal)
            if (ids.isNotEmpty()) {
                save()
                ids.forEach { render(c, book, it) }
            }
        }
    }

    fun retire(c: Context, prefix: String) {
        if (Build.VERSION.SDK_INT < 28 || !MiniAppHomeGate.validPrefix(prefix)) return
        access(c) { book, save ->
            val ids = book.retire(prefix)
            save()
            ids.forEach { render(c, book, it) }
        }
    }

    fun deleted(c: Context, ids: IntArray) {
        runCatching { access(c) { book, save -> book.delete(ids); save() } }
    }

    fun restored(c: Context, old: IntArray, fresh: IntArray) {
        runCatching {
            access(c) { book, save ->
                val bound = ours(c)
                book.restore(old, fresh, bound)
                save()
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) for (id in fresh) {
                    if (id !in bound) continue
                    val opts = Bundle().apply {
                        putBoolean(AppWidgetManager.OPTION_APPWIDGET_RESTORE_COMPLETED, true)
                    }
                    AppWidgetManager.getInstance(c).updateAppWidgetOptions(id, opts)
                }
            }
        }
    }

    fun redraw(c: Context, ids: IntArray) {
        runCatching { access(c) { book, _ -> ids.forEach { render(c, book, it) } } }
    }

    // Clicks carry an instance ID and nonce, not a package, executable URI or project code.
    fun resolve(c: Context, intent: Intent): String? {
        val id = intent.getIntExtra(ID, 0)
        if (id <= 0 || id !in ours(c)) return null
        return access(c) { book, _ ->
            book.slot(id)?.takeIf { intent.dataString == "gbcard:open/$id/${it.nonce}" }?.card?.key
        }
    }

    private fun views(c: Context, card: ProgressCard) = RemoteViews(c.packageName, R.layout.progress_card).apply {
        setTextViewText(R.id.card_label, card.label)
        setTextViewText(R.id.card_progress, "${card.value} / ${card.goal}")
        setProgressBar(R.id.card_meter, card.goal, card.value, false)
        setContentDescription(R.id.card_root, "${card.label}，${card.value} / ${card.goal}，打开小程序")
    }

    private fun render(c: Context, book: WidgetLedger, id: Int) {
        val slot = book.slot(id)
        val next = if (slot == null) {
            RemoteViews(c.packageName, R.layout.progress_card_empty)
        } else {
            val intent = Intent(c, MiniAppHomeActivity::class.java)
                .setAction(OPEN).setData("gbcard:open/$id/${slot.nonce}".toUri())
                .putExtra(ID, id)
            val tap = PendingIntent.getActivity(
                c,
                id,
                intent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )
            views(c, slot.card).apply { setOnClickPendingIntent(R.id.card_root, tap) }
        }
        AppWidgetManager.getInstance(c).updateAppWidget(id, next)
    }
}
