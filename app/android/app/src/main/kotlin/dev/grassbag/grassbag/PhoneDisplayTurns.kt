package dev.grassbag.grassbag

/**
 * Per-turn display affinity and presentation ownership, not input authorization. An action must finish successfully
 * AND the selected producer must supply a frame before a task can open a monitor.
 * A settings preview is never entered here.
 */
internal class PhoneDisplayTurns {
    class Turn(val session: String?, val id: String?) {
        var usedMain = false
        var usedVirtual = false
        // A non-positive value means this turn lost its virtual target. Never map it to 0.
        var virtualTarget: Int? = null
        val virtualOnly get() = usedVirtual && !usedMain
    }

    class Step(val turn: Turn, val displayId: Int, val expand: Boolean)
    private val active = mutableMapOf<String, Turn>()
    private var latest: Step? = null
    private var ready: Step? = null

    private fun key(session: String?, id: String?) = session ?: id ?: "default"

    @Synchronized fun begin(session: String?, id: String?, virtual: Boolean) {
        val key = key(session, id)
        val previous = active[key]
        val turn = if (previous == null || (id != null && previous.id != null && id != previous.id)) {
            if (previous != null) forget(previous)
            Turn(session, id).also { active[key] = it }
        } else previous
        if (virtual) turn.usedVirtual = true else turn.usedMain = true
    }

    @Synchronized fun bindVirtual(session: String?, id: String?, displayId: Int) {
        val turn = active[key(session, id)] ?: return
        if (matches(turn, session, id) && turn.usedVirtual) turn.virtualTarget = displayId
    }

    @Synchronized fun virtualTarget(session: String?, id: String?): Int? =
        active[key(session, id)]?.takeIf { matches(it, session, id) }?.virtualTarget

    @Synchronized fun virtualTargetOwner(session: String?, id: String?, displayId: Int): Turn? =
        active[key(session, id)]?.takeIf {
            displayId > 0 && it.usedVirtual && it.virtualTarget == displayId && matches(it, session, id)
        }

    @Synchronized fun virtualOnly(session: String?, id: String?): Boolean {
        if (session == null && id == null) return active.isNotEmpty() && active.values.all { it.virtualOnly }
        return active.values.any { matches(it, session, id) && it.virtualOnly }
    }

    @Synchronized fun approve(session: String?, id: String?, displayId: Int, expand: Boolean = false): Step? {
        if (displayId <= 0 || (session == null && id == null)) return null
        val turn = active[key(session, id)] ?: return null
        if (!turn.usedVirtual || !matches(turn, session, id)) return null
        return Step(turn, displayId, expand).also { latest = it; ready = null }
    }

    @Synchronized fun succeed(step: Step): Boolean {
        if (latest !== step) return false
        ready = step
        return true
    }

    @Synchronized fun pending(displayId: Int): Step? =
        ready?.takeIf { it.displayId == displayId }

    @Synchronized fun owns(turn: Turn) = active[key(turn.session, turn.id)] === turn

    @Synchronized fun end(session: String?, id: String?) {
        active.values.filter { matches(it, session, id) }.forEach { forget(it) }
    }

    @Synchronized fun retain(keys: Set<String>) {
        active.filterKeys { it !in keys }.values.forEach { forget(it) }
    }

    private fun matches(turn: Turn, session: String?, id: String?) = when {
        session != null -> session == turn.session && (id == null || turn.id == null || id == turn.id)
        id != null -> id == turn.id
        else -> true
    }

    private fun forget(turn: Turn) {
        active.remove(key(turn.session, turn.id))
        if (latest?.turn === turn) latest = null
        if (ready?.turn === turn) ready = null
    }
}
