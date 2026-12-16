package dev.grassbag.grassbag

// Run beside PhoneDisplayTurns.kt with kotlinc. Production has the same callbacks
// for an accepted action, its result, and an independently arriving first frame.
fun main() {
    val ledger = PhoneDisplayTurns()
    var count = 0
    fun expect(value: Boolean) {
        check(value) { "automatic monitor ownership check #${count + 1} failed" }
        count++
    }
    fun approved(s: String, t: String, display: Int = 5): PhoneDisplayTurns.Step {
        ledger.begin(s, t, virtual = true)
        return checkNotNull(ledger.approve(s, t, display))
    }
    expect(ledger.pending(5) == null)
    expect(ledger.approve("unowned", "t1", 5) == null)
    ledger.begin("a", "t1", virtual = true) // display start/status alone
    expect(ledger.pending(5) == null)
    expect(ledger.approve("a", "t1", 0) == null)
    expect(ledger.approve("a", "t1", -1) == null)
    expect(ledger.approve("a", "expired", 5) == null)
    val a = approved("a", "t1")
    expect(ledger.pending(5) == null) // no opening on approval alone or failed action
    expect(ledger.succeed(a))
    expect(ledger.pending(5) === a)
    expect(ledger.pending(6) == null)
    ledger.end("text-only", null)
    expect(ledger.pending(5) === a)
    expect(ledger.virtualOnly("a", "t1"))
    ledger.begin("main", "t2", virtual = false)
    expect(!ledger.virtualOnly(null, null))
    expect(!ledger.virtualOnly("main", "t2"))
    expect(ledger.virtualOnly("a", null))
    ledger.end("main", null)
    expect(ledger.virtualOnly(null, null))
    val next = approved("a", "t3")
    expect(!ledger.owns(a.turn))
    expect(!ledger.succeed(a))
    expect(ledger.pending(5) == null)
    ledger.end("a", "t1")
    expect(ledger.owns(next.turn))
    val b = approved("b", "t4", 6)
    expect(!ledger.succeed(next))
    expect(ledger.succeed(b))
    ledger.end("a", "t3")
    expect(ledger.pending(6) === b)
    ledger.end("b", null) // bridge's session-only completion / cancellation
    expect(!ledger.owns(b.turn))
    expect(ledger.pending(6) == null)
    expect(!ledger.succeed(b))
    val reconnected = approved("b", "t4", 6)
    expect(!ledger.succeed(b)) // even same IDs cannot restore an earlier ticket
    expect(ledger.succeed(reconnected))
    ledger.retain(emptySet()) // teardown / watchdog
    expect(ledger.pending(6) == null)
    expect(!ledger.owns(reconnected.turn))
    val c = approved("c", "t5")
    ledger.begin("c", "t5", virtual = false)
    expect(!ledger.virtualOnly("c", "t5"))
    ledger.end(null, "t5")
    expect(!ledger.owns(c.turn))
    ledger.begin(null, null, virtual = true)
    expect(ledger.approve(null, null, 7) == null)
    val d = approved("d", "t6")
    expect(ledger.succeed(d))
    val explicit = checkNotNull(ledger.approve("d", "t6", 5, expand = true))
    expect(ledger.pending(5) == null)
    expect(ledger.succeed(explicit) && ledger.pending(5)?.expand == true)
    ledger.end(null, null)
    expect(!ledger.succeed(d))
    expect(ledger.pending(5) == null)
    expect(!ledger.virtualOnly(null, null))
    // Affinity follows the owning turn, not whatever session selected the last monitor.
    ledger.begin("a", "t7", virtual = true)
    ledger.bindVirtual("a", "t7", 9)
    expect(ledger.virtualTarget("a", "t7") == 9)
    expect(ledger.virtualTarget("a", "old") == null)
    expect(ledger.virtualTarget("b", "t7") == null)
    ledger.bindVirtual("a", "old", 10)
    ledger.begin("a", "t7", virtual = false)
    expect(ledger.virtualTarget("a", "t7") == 9)
    ledger.bindVirtual("a", "t7", -1)
    expect(ledger.virtualTarget("a", "t7") == -1)
    ledger.begin("a", "t8", virtual = true)
    expect(ledger.virtualTarget("a", "t8") == null)
    ledger.bindVirtual("a", "t8", 11)
    ledger.end("a", null)
    expect(ledger.virtualTarget("a", "t8") == null)
    ledger.begin(null, "t9", virtual = true)
    ledger.bindVirtual(null, "t9", 12)
    expect(ledger.virtualTarget(null, "t9") == 12)
    ledger.retain(emptySet())
    expect(ledger.virtualTarget(null, "t9") == null)
    println("$count virtual monitor ownership checks passed")
}
