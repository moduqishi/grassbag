package dev.grassbag.grassbag

// Local JVM contract, without requiring a launcher, account or Android runtime.
fun main() {
    var time = 10L
    val gate = MiniAppHomeGate { time }
    val prefix = "gbm-" + "1".repeat(32) + "-"
    val first = prefix + "a".repeat(32)
    val second = prefix + "b".repeat(32)
    check(gate.take() == null)
    check(!gate.stage("scripting://run/Clock") { error("must not query") })
    check(!gate.stage("user-project") { true })
    check(!gate.stage(first) { false })
    check(gate.take() == null)
    check(gate.stage(first) { true })
    check(gate.take() == first && gate.take() == null)
    check(gate.stage(first) { true } && gate.stage(second) { true })
    check(gate.take() == second)
    check(gate.stage(first) { true })
    gate.retire(prefix)
    check(gate.take() == null)
    check(gate.stage(first) { true })
    time += 60_001
    check(gate.take() == null)
    check(gate.stage(first) { true })
    check(!gate.stage(second) { false })
    check(gate.take() == null)
    println("MiniAppHomeGate: OK")
}
