package dev.grassbag.grassbag

import java.io.BufferedReader

/**
 * A Cordis row with only a path is anonymous. Reloading the profile creates
 * another bridge, invalidating the exact tool handles DSH pinned to an active
 * model step. Keep this ID stable across sessions, slots and UI mode changes.
 */
internal object AndroidBridgePatch {
    const val ID = "grassbag-android-gbridge"
    private const val VERSION = "# grassbag-patch-v8-"

    // Only the reviewed legacy 0.2 container profile uses the Android
    // compatibility mapping. Modern DSH infers its initial sandbox and
    // permission from the composed profile; a legacy rewrite disables it.
    fun usesLegacyPermissionOverlay(dshVersion: String): Boolean =
        Regex("""^0[.]2[.][0-9]+(?:-[A-Za-z0-9.-]+)?$""").matches(dshVersion)

    fun header(web: Boolean): String = VERSION + if (web) "full" else "slim"

    fun prefix(header: String, slot: String): String {
        require(slot == "slot-a" || slot == "slot-b" || slot == "current")
        return "$header\n- insert:\n  - id: $ID\n    name: /opt/dsh-slots/$slot/dsh-gbridge/lib/index.js\n"
    }

    // Reject the old anonymous patch even when the bundle SHA did not
    // change. The overlay updater refreshes it before adopting an old host.
    fun matches(reader: BufferedReader, header: String, slot: String): Boolean =
        prefix(header, slot).trimEnd().lineSequence().all { reader.readLine() == it }
}
