package dev.grassbag.grassbag

/** Routing policy kept independent of Android side effects. Only an explicit request selects main when isolated. */
internal object PhoneDisplayRouting {
    private const val MAIN = 0 // Display.DEFAULT_DISPLAY
    sealed interface Target {
        data class Existing(val id: Int) : Target
        data object StartVirtual : Target
        enum class Reject : Target { INVALID_TARGET, BATCH_MISMATCH, INACTIVE, STALE_NODE, MAIN_HANDOFF_REQUIRED }
    }

    /** A model-supplied target is not authorization to abandon the selected virtual screen. */
    fun requiresUserMainHandoff(
        enabled: Boolean, assignedDisplayId: Int, turnVirtualDisplayId: Int? = null
    ): Boolean = enabled || assignedDisplayId > MAIN || turnVirtualDisplayId != null

    /** Android system shortcuts are global; they are not a virtual-display transport. */
    fun permitsMainOnlySystemIntent(
        requested: String,
        fixedDisplayId: Int?,
        assignedVirtualDisplayId: Int,
        virtualModeEnabled: Boolean
    ): Boolean {
        if (requiresUserMainHandoff(virtualModeEnabled, assignedVirtualDisplayId)) return false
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
        cachedNodeDisplayId: Int?,
        turnVirtualDisplayId: Int? = null,
        assignedVirtualDisplayId: Int = currentVirtualDisplayId
    ): Target {
        val mode = requested.trim().lowercase()
        val explicitMain = when (mode) {
            "main", "primary", "0" -> true
            "virtual", "v", "background", "auto" -> false
            else -> return Target.Reject.INVALID_TARGET
        }
        val explicitVirtual = !explicitMain && mode != "auto"
        if (fixedDisplayId != null &&
            ((explicitMain && fixedDisplayId != MAIN) || (explicitVirtual && fixedDisplayId == MAIN))
        ) return Target.Reject.BATCH_MISMATCH
        if ((explicitMain || fixedDisplayId == MAIN) &&
            requiresUserMainHandoff(virtualModeEnabled, maxOf(currentVirtualDisplayId, assignedVirtualDisplayId),
                turnVirtualDisplayId)
        ) return Target.Reject.MAIN_HANDOFF_REQUIRED
        // A turn can span several independent requests. Once bound to an isolated display,
        // auto must not follow a preference change, removal, or another task's replacement.
        // Explicitly starting/opening a virtual display is the recovery path.
        if (!explicitMain && fixedDisplayId == null) {
            val recovering = explicitVirtual && allowStartingVirtual
            if (!recovering && turnVirtualDisplayId != null &&
                (turnVirtualDisplayId <= MAIN || turnVirtualDisplayId != currentVirtualDisplayId)
            ) return Target.Reject.INACTIVE
            if (!recovering && assignedVirtualDisplayId > MAIN && assignedVirtualDisplayId != currentVirtualDisplayId) {
                return Target.Reject.INACTIVE
            }
        }
        val id = when {
            fixedDisplayId != null -> fixedDisplayId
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
