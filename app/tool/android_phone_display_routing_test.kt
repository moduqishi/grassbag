package dev.grassbag.grassbag

import dev.grassbag.grassbag.PhoneDisplayRouting.Target

fun main() {
    var checked = 0
    fun expect(
        target: Target, request: String, current: Int = -1, enabled: Boolean = false,
        mayStart: Boolean = false, fixed: Int? = null, node: Int? = null
    ) {
        val actual = PhoneDisplayRouting.decide(request, fixed, current, enabled, mayStart, node)
        check(target == actual) { "requested=$request current=$current fixed=$fixed node=$node wanted=$target got=$actual" }
        checked++
    }
    expect(Target.Existing(0), "auto")
    expect(Target.Existing(0), "main", current = 7, enabled = true)
    expect(Target.Existing(0), "primary", current = 7, enabled = true)
    expect(Target.Existing(0), "0", current = 7, enabled = true)
    expect(Target.Existing(7), " AUTO ", current = 7)
    expect(Target.Existing(7), "virtual", current = 7)
    expect(Target.StartVirtual, "virtual", mayStart = true)
    expect(Target.StartVirtual, "background", mayStart = true)
    expect(Target.StartVirtual, "auto", enabled = true, mayStart = true)
    expect(Target.Reject.INACTIVE, "virtual")
    expect(Target.Reject.INACTIVE, "auto", enabled = true)
    expect(Target.Reject.INVALID_TARGET, "invalid", mayStart = true)
    expect(Target.Reject.BATCH_MISMATCH, "main", current = 7, fixed = 7)
    expect(Target.Reject.BATCH_MISMATCH, "virtual", current = 7, fixed = 0)
    expect(Target.Existing(0), "auto", current = 7, fixed = 0)
    expect(Target.Existing(7), "auto", current = 7, fixed = 7)
    expect(Target.Reject.INACTIVE, "auto", current = 8, fixed = 7, mayStart = true)
    expect(Target.Reject.INACTIVE, "virtual", fixed = 7, mayStart = true)
    expect(Target.Reject.STALE_NODE, "main", node = 7)
    expect(Target.Reject.STALE_NODE, "virtual", current = 7, node = 0)
    expect(Target.Reject.STALE_NODE, "virtual", mayStart = true, node = 7)
    expect(Target.Reject.STALE_NODE, "auto", current = 7, node = 0)
    expect(Target.Existing(7), "virtual", current = 7, node = 7)
    fun systemIntent(
        allowed: Boolean,
        request: String = "auto",
        assigned: Int = -1,
        enabled: Boolean = false,
        fixed: Int? = null
    ) {
        check(PhoneDisplayRouting.permitsMainOnlySystemIntent(request, fixed, assigned, enabled) == allowed) {
            "global intent requested=$request assigned=$assigned enabled=$enabled fixed=$fixed wanted=$allowed"
        }
        checked++
    }
    systemIntent(true)
    systemIntent(true, request = " main ")
    systemIntent(true, fixed = 0)
    systemIntent(false, enabled = true)
    systemIntent(false, enabled = true, request = "main")
    systemIntent(false, assigned = 7)
    systemIntent(false, assigned = 7, enabled = true)
    systemIntent(false, assigned = 7, request = "main", fixed = 0)
    systemIntent(false, request = "virtual")
    systemIntent(false, request = "background")
    systemIntent(false, request = "invalid")
    systemIntent(false, fixed = 7)
    println("$checked isolated phone display routing cases passed")
}
