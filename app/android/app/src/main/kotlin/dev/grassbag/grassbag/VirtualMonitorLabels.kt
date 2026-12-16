package dev.grassbag.grassbag

internal enum class MonitorFramePhase { WAITING, MISSING, VERIFIED }

internal data class VirtualMonitorLabels(val status: String, val app: String, val takingOver: Boolean)

internal fun virtualMonitorLabels(
    displayId: Int,
    phase: MonitorFramePhase,
    app: String,
    steps: Int,
    stopped: Boolean,
    paused: Boolean,
    interactive: Boolean
): VirtualMonitorLabels {
    val ready = displayId > 0 && phase == MonitorFramePhase.VERIFIED
    val takingOver = interactive && ready && !stopped
    val status = when {
        stopped -> "已急停"
        displayId <= 0 || phase == MonitorFramePhase.MISSING -> "无画面"
        !ready -> "连接中"
        paused && takingOver -> "暂停 · 接管中"
        paused -> "已暂停"
        takingOver -> "接管中"
        else -> "监看"
    }
    val appTitle = when {
        !ready -> ""
        app.isNotBlank() && app != "虚拟屏" -> app
        steps > 0 -> "步骤 " + steps.toString().padStart(2, '0')
        else -> ""
    }
    val screen = if (displayId > 0) "虚拟屏 $displayId" else "虚拟屏"
    return VirtualMonitorLabels("$screen · $status", appTitle, takingOver)
}

// A docked window has no live preview. Never advertise an app or an unverified frame here.
internal fun virtualDockLabel(displayId: Int, steps: Int, stopped: Boolean, paused: Boolean, interactive: Boolean): String {
    val state = when {
        stopped -> "已急停"
        displayId <= 0 -> return "虚拟屏 · 不可用"
        paused -> "已暂停"
        interactive -> "接管中"
        steps > 0 -> "$steps 步"
        else -> "已收起"
    }
    return if (displayId > 0) "虚拟屏 $displayId · $state" else "虚拟屏 · $state"
}

/** A lost picture never blocks a human from giving back an already-held screen. */
internal fun canToggleVirtualTakeover(
    displayId: Int, phase: MonitorFramePhase, hasFrameTicket: Boolean, stopped: Boolean, interactive: Boolean
): Boolean = interactive || (displayId > 0 && phase == MonitorFramePhase.VERIFIED && hasFrameTicket && !stopped)
