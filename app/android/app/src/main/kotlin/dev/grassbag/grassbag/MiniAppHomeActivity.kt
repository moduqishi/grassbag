package dev.grassbag.grassbag

import android.app.Activity
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.ShortcutInfo
import android.content.pm.ShortcutManager
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.LinearGradient
import android.graphics.Paint
import android.graphics.Shader
import android.graphics.Typeface
import android.graphics.drawable.Icon
import android.os.Bundle
import android.os.SystemClock
import android.widget.Toast
import androidx.core.graphics.createBitmap

/** ShortcutManager launches a pinned shortcut as its publisher. A launcher
 * cannot turn an exported VIEW / SEND intent into a stored-project launch. */
class MiniAppHomeActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        try {
            if (savedInstanceState != null) return
            val ok = when (intent.action) {
                MiniAppHome.OPEN -> {
                    val key = intent.getStringExtra(MiniAppHome.EXTRA) ?: return
                    MiniAppHome.inbox.stage(key) { id ->
                        getSystemService(ShortcutManager::class.java)?.pinnedShortcuts?.any {
                            it.id == id && it.isEnabled && it.isPinned && it.isCreatedByApp()
                        } == true
                    }
                }
                MiniAppCards.OPEN -> {
                    val verified = MiniAppCards.resolve(this, intent)
                    MiniAppHome.inbox.stage(verified.orEmpty()) { it == verified }
                }
                else -> return
            }
            if (ok) {
                // Only this process knows the pending ticket. There is no
                // ticket on MainActivity's exported intent, even on recreation.
                startActivity(Intent(this, MainActivity::class.java)
                    .setAction(MiniAppHome.WAKE)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP))
            } else {
                Toast.makeText(this, "桌面入口已失效，请从工坊重新添加", Toast.LENGTH_SHORT).show()
            }
        } catch (_: RuntimeException) {
            MiniAppHome.inbox.take()
            Toast.makeText(this, "暂时无法打开此快捷方式", Toast.LENGTH_SHORT).show()
        } finally {
            finish()
        }
    }

    private fun ShortcutInfo.isCreatedByApp() =
        activity == ComponentName(this@MiniAppHomeActivity, MainActivity::class.java)
}

internal object MiniAppHome {
    const val OPEN = "dev.grassbag.grassbag.HOME_PROJECT"
    const val WAKE = "dev.grassbag.grassbag.HOME_WAKE"
    const val EXTRA = "shortcut"
    val inbox = MiniAppHomeGate(SystemClock::elapsedRealtime)

    fun pin(activity: Activity, key: String, label: String): String {
        if (!MiniAppHomeGate.valid(key) || label.isBlank() || label.length > 128) return "invalid"
        if (activity.isFinishing || activity.isDestroyed) return "unavailable"
        return try {
            val manager = activity.getSystemService(ShortcutManager::class.java)
                ?: return "unsupported"
            if (!manager.isRequestPinShortcutSupported) return "unsupported"
            val existing = manager.pinnedShortcuts.firstOrNull { it.id == key }
            if (existing != null) return if (existing.isEnabled) "pinned" else "retired"
            val shortcut = ShortcutInfo.Builder(activity, key)
                .setActivity(ComponentName(activity, MainActivity::class.java))
                .setShortLabel(label)
                .setLongLabel(label)
                .setIcon(monogram(label, key, manager.iconMaxWidth))
                .setIntent(Intent(activity, MiniAppHomeActivity::class.java)
                    .setAction(OPEN).putExtra(EXTRA, key))
                .build()
            // True means the launcher received a request, NOT user approval.
            if (manager.requestPinShortcut(shortcut, null)) "requested" else "unsupported"
        } catch (_: RuntimeException) {
            "unavailable"
        }
    }

    fun retire(context: Context, prefix: String) {
        if (!MiniAppHomeGate.validPrefix(prefix)) return
        inbox.retire(prefix)
        runCatching { MiniAppCards.retire(context, prefix) }
        runCatching {
            val manager = context.getSystemService(ShortcutManager::class.java) ?: return
            val keys = manager.pinnedShortcuts.filter { it.isEnabled && it.id.startsWith(prefix) }
                .map { it.id }
            if (keys.isNotEmpty()) {
                manager.disableShortcuts(keys, "项目已删除或更新，请从工坊重新添加")
            }
        }
        // A stale OS icon can never substitute a package: Dart revalidates
        // the exact installed revision as well, even after a process restart.
    }

    private fun monogram(label: String, key: String, maxWidth: Int): Icon {
        val size = maxWidth.coerceIn(96, 240)
        val bitmap = createBitmap(size, size)
        val canvas = Canvas(bitmap)
        val paint = Paint(Paint.ANTI_ALIAS_FLAG)
        val edge = size.toFloat()
        val hue = 168f + key.substring(4, 6).toInt(16) % 91
        paint.shader = LinearGradient(
            0f, 0f, edge, edge,
            Color.HSVToColor(floatArrayOf(hue, .58f, .71f)),
            Color.HSVToColor(floatArrayOf(hue + 14f, .82f, .39f)), Shader.TileMode.CLAMP
        )
        canvas.drawRect(0f, 0f, edge, edge, paint)
        paint.shader = null
        paint.color = Color.WHITE
        paint.typeface = Typeface.DEFAULT_BOLD
        paint.textSize = edge * .36f
        paint.textAlign = Paint.Align.CENTER
        val glyph = label.substring(0, label.offsetByCodePoints(0, 1))
        canvas.drawText(glyph, edge / 2, edge / 2 - (paint.ascent() + paint.descent()) / 2, paint)
        return Icon.createWithAdaptiveBitmap(bitmap)
    }
}
