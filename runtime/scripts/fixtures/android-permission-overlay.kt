package dev.grassbag.grassbag

import java.io.StringReader

fun main() {
    for (legacy in listOf("0.2.2-rc.5", "0.2.2", "0.2.8")) {
        check(AndroidBridgePatch.usesLegacyPermissionOverlay(legacy))
    }
    for (modern in listOf("0.3.0-rc.1", "0.3.0-rc.2", "0.4.0", "1.0.0", "", "unknown")) {
        check(!AndroidBridgePatch.usesLegacyPermissionOverlay(modern))
    }
    for (web in listOf(false, true)) {
        val header = AndroidBridgePatch.header(web)
        val current = AndroidBridgePatch.prefix(header, "slot-a")
        check(AndroidBridgePatch.matches(StringReader(current).buffered(), header, "slot-a"))
        check(!AndroidBridgePatch.matches(StringReader(current.replace("v8-", "v7-")).buffered(), header, "slot-a"))
        check(!AndroidBridgePatch.matches(StringReader(current).buffered(), header, "slot-b"))
    }
    println("Android permission overlay: 15 passed")
}
