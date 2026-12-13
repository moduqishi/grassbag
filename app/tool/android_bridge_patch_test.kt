package dev.grassbag.grassbag

// Standalone JVM test: compile with AndroidBridgePatch.kt, then run the jar.
fun main() {
    for (web in listOf(false, true)) {
        for (slot in listOf("slot-a", "slot-b")) {
            val header = AndroidBridgePatch.header(web)
            val path = "/opt/dsh-slots/$slot/dsh-gbridge/lib/index.js"
            val prefix = AndroidBridgePatch.prefix(header, slot)
            check(prefix == "$header\n- insert:\n  - id: grassbag-android-gbridge\n    name: $path\n")
            fun matches(text: String) = text.reader().buffered().use {
                AndroidBridgePatch.matches(it, header, slot)
            }
            check(matches(prefix + "- id: permission\n"))
            check(!matches(prefix.replace("patch-v7", "patch-v6")))
            check(!matches("$header\n- insert:\n  - name: $path\n"))
            check(!matches(prefix.replace("grassbag-android-gbridge", "unrelated")))
            check(!matches(AndroidBridgePatch.prefix(AndroidBridgePatch.header(!web), slot)))
            check(!matches(AndroidBridgePatch.prefix(header, if (slot == "slot-a") "slot-b" else "slot-a")))
            check(!matches(prefix.substringBefore("name:")))
        }
    }
    println("AndroidBridgePatch: slim/full, both slots and legacy migration OK")
}
