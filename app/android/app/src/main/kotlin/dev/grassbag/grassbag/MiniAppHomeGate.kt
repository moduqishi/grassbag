package dev.grassbag.grassbag

/** Only the private shortcut target can put a ticket here. The exported
 * launcher is a wake signal, never a transport for IDs, code or arguments.
 * Cold and warm delivery share the same single-consumer, latest-tap slot. */
internal class MiniAppHomeGate(private val now: () -> Long) {
    companion object {
        private val key = Regex("gbm-[0-9a-f]{32}-[0-9a-f]{32}")
        private val prefix = Regex("gbm-[0-9a-f]{32}-")
        fun valid(ticket: String) = key.matches(ticket)
        fun validPrefix(value: String) = prefix.matches(value)
    }

    private var pending: String? = null
    private var received = 0L

    @Synchronized
    fun stage(ticket: String, isPinnedAndEnabled: (String) -> Boolean): Boolean {
        pending = null
        if (!valid(ticket) || !isPinnedAndEnabled(ticket)) return false
        received = now()
        pending = ticket
        return true
    }

    @Synchronized
    fun retire(prefix: String) {
        if (validPrefix(prefix) && pending?.startsWith(prefix) == true) pending = null
    }

    @Synchronized
    fun take(): String? {
        val ticket = pending
        pending = null
        return ticket?.takeIf { now() - received in 0L..60_000L }
    }
}
