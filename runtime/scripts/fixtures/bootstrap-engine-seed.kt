package dev.grassbag.grassbag

/** Run with Kotlin JVM together with BootstrapEngineSeed.kt; no Android or network needed. */
fun main() {
    val p = BootstrapEngineSeed
    val old = "0.2.2-rc.5"
    val fresh = "0.3.0-rc.2"
    val oldHash = "a".repeat(64)
    val newHash = "b".repeat(64)
    fun needs(usable: Boolean, policy: String, manual: Boolean, stored: String = old,
              storedHash: String = oldHash) =
        p.needsEngine(usable, policy, manual, fresh, stored, newHash, storedHash)
    check(needs(false, p.FRESH_ONLY, false, "", ""))
    check(needs(false, p.FRESH_ONLY, true)) // Incomplete/missing active slot is not a usable install.
    check(!needs(true, p.FRESH_ONLY, false)) // Existing bundled rc.5 never becomes an implicit upgrade.
    check(!needs(true, p.FRESH_ONLY, true, "0.4.0")) // Existing manual installs never downgrade.
    check(!needs(true, p.FRESH_ONLY, false, "", "")) // Even legacy metadata cannot override a usable slot.
    check(needs(true, "", false)) // Existing pre-policy APK behavior is not silently changed.
    check(!needs(true, "", true))
    check(!needs(true, "", false, fresh, newHash))
    check(p.validArtifact(123, newHash))
    check(!p.validArtifact(0, newHash))
    check(!p.validArtifact(536870913L, newHash))
    check(!p.validArtifact(123, "z".repeat(64)))
    println("Bootstrap engine seed: 12 passed")
}
