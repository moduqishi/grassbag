package dev.grassbag.grassbag

/** One accessibility snapshot. IDs are top first; no WindowInfo or node survives the read. */
internal data class HandoffWindows(
    val displayId: Int,
    val virtual: List<Int>,
    val main: List<Int>,
    val virtualState: Any?
)

/** A click selects one virtual window, not whichever app happens to be on top later. */
internal class VirtualAppHandoff private constructor(
    private val before: HandoffWindows,
    private val at: Long
) {
    val sourceId = before.virtual.first()

    companion object {
        fun select(snapshot: HandoffWindows?, at: Long): VirtualAppHandoff? {
            if (snapshot == null || snapshot.displayId <= 0 || snapshot.virtual.isEmpty() ||
                snapshot.virtual.first() < 0 || snapshot.virtual.first() in snapshot.main
            ) return null
            return VirtualAppHandoff(snapshot, at)
        }
    }

    // Even the same window returning to the front after another activity is a new decision.
    fun allows(current: HandoffWindows?, now: Long): Boolean =
        now - at in 0L..3_000L && current != null && current.displayId == before.displayId &&
            current.virtual.firstOrNull() == sourceId && current.virtualState === before.virtualState &&
            current.main == before.main

    // A pre-existing destination (including a previously obscured same-package window)
    // or the old source merely being covered is not evidence that the app moved.
    fun confirms(current: HandoffWindows?, mainId: Int, packageMatches: Boolean): Boolean =
        current != null && current.displayId == before.displayId && packageMatches &&
            mainId >= 0 && current.main.firstOrNull() == mainId && mainId !in before.main &&
            sourceId !in current.virtual && mainId !in current.virtual
}
