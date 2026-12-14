package dev.grassbag.grassbag

/** Routing policy kept independent of Android side effects. Only an explicit request selects main when isolated. */
internal object PhoneDisplayRouting {
    private const val MAIN = 0 // Display.DEFAULT_DISPLAY
    sealed interface Target {
        data class Existing(val id: Int) : Target
        data object StartVirtual : Target
        enum class Reject : Target { INVALID_TARGET, BATCH_MISMATCH, INACTIVE, STALE_NODE }
    }

    /** Android system shortcuts are global; they are not a virtual-display transport. */
    fun permitsMainOnlySystemIntent(
        requested: String,
        fixedDisplayId: Int?,
        assignedVirtualDisplayId: Int,
        virtualModeEnabled: Boolean
    ): Boolean {
        if (virtualModeEnabled || assignedVirtualDisplayId > MAIN) return false
        return decide(
            requested = requested,
            fixedDisplayId = fixedDisplayId,
            currentVirtualDisplayId = assignedVirtualDisplayId,
            virtualModeEnabled = false,
            allowStartingVirtual = false,
            cachedNodeDisplayId = null
        ) == Target.Existing(MAIN)
    }

    fun decide(
        requested: String,
        fixedDisplayId: Int?,
        currentVirtualDisplayId: Int,
        virtualModeEnabled: Boolean,
        allowStartingVirtual: Boolean,
        cachedNodeDisplayId: Int?
    ): Target {
        val mode = requested.trim().lowercase()
        val explicitMain = when (mode) {
            "main", "primary", "0" -> true
            "virtual", "v", "background", "auto" -> false
            else -> return Target.Reject.INVALID_TARGET
        }
        val explicitVirtual = !explicitMain && mode != "auto"
        val id = when {
            fixedDisplayId != null -> {
                if ((explicitMain && fixedDisplayId != MAIN) || (explicitVirtual && fixedDisplayId == MAIN)) {
                    return Target.Reject.BATCH_MISMATCH
                }
                fixedDisplayId
            }
            explicitMain -> MAIN
            currentVirtualDisplayId > MAIN -> currentVirtualDisplayId
            explicitVirtual || virtualModeEnabled -> when {
                cachedNodeDisplayId != null -> return Target.Reject.STALE_NODE
                allowStartingVirtual -> return Target.StartVirtual
                else -> return Target.Reject.INACTIVE
            }
            else -> MAIN
        }
        if (id != MAIN && (id <= MAIN || id != currentVirtualDisplayId)) return Target.Reject.INACTIVE
        if (cachedNodeDisplayId != null && cachedNodeDisplayId != id) return Target.Reject.STALE_NODE
        return Target.Existing(id)
    }
}
