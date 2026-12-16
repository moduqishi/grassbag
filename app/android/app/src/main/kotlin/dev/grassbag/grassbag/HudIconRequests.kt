package dev.grassbag.grassbag

/** Only select on the UI thread; the icon worker can check its ticket before loading. */
internal class HudIconRequests {
    class Ticket(val packageName: String?)

    @Volatile private var current = Ticket(null)

    /** A null result means the same app is already selected. A null package clears the badge. */
    fun select(target: String?, host: String): Ticket? {
        val pkg = target?.trim()?.takeIf { '.' in it && it != host && '/' !in it }
        if (pkg == current.packageName) return null
        return Ticket(pkg).also { current = it }
    }

    fun isCurrent(request: Ticket) = current === request
}
