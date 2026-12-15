package dev.grassbag.grassbag

/** A new seed is for an empty or incomplete install, not an implicit core update. */
internal object BootstrapEngineSeed {
    const val FRESH_ONLY = "fresh-only"

    fun needsEngine(
        hasUsableSlot: Boolean,
        policy: String,
        userUpgraded: Boolean,
        desiredVersion: String,
        storedBundledVersion: String,
        desiredHash: String,
        storedHash: String,
    ): Boolean {
        if (!hasUsableSlot) return true
        if (policy == FRESH_ONLY || userUpgraded) return false
        return (desiredVersion.isNotEmpty() && storedBundledVersion.isNotEmpty() &&
            desiredVersion != storedBundledVersion) ||
            (desiredHash.isNotEmpty() && storedHash.isNotEmpty() && desiredHash != storedHash)
    }

    fun validArtifact(bytes: Long, sha256: String) =
        bytes in 1..(512L * 1024 * 1024) && Regex("[0-9a-fA-F]{64}").matches(sha256)
}
