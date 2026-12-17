package dev.grassbag.grassbag

import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

fun main() {
    var checked = 0
    fun expect(pass: Boolean) {
        check(pass) { "handoff case ${checked + 1}" }
        checked++
    }
    val at = 100L
    val visible = HandoffWindows(7, listOf(21, 20), listOf(11, 10), Any())
    fun select(snapshot: HandoffWindows?) = VirtualAppHandoff.select(snapshot, at)
    expect(select(null) == null)
    expect(select(visible.copy(displayId = 0)) == null)
    expect(select(visible.copy(virtual = emptyList())) == null)
    expect(select(visible.copy(virtual = listOf(-1))) == null)
    expect(select(visible.copy(main = listOf(21))) == null)
    val ticket = checkNotNull(select(visible))
    expect(ticket.sourceId == 21)
    expect(ticket.allows(visible, at))
    expect(ticket.allows(visible, at + 3_000))
    expect(!ticket.allows(visible, at + 3_001))
    expect(!ticket.allows(visible, at - 1))
    expect(!ticket.allows(null, at))
    expect(!ticket.allows(visible.copy(displayId = 8), at))
    expect(!ticket.allows(visible.copy(main = listOf(10, 11)), at))
    expect(!ticket.allows(visible.copy(virtualState = Any()), at))

    // Touch executor held by a previous gesture. Select at click, then let a different
    // application take the same display, or cover and return to the same window.
    val worker = Executors.newSingleThreadExecutor()
    try {
        for (after in listOf(visible.copy(virtual = listOf(22)), visible.copy(virtualState = Any()), visible)) {
            val release = CountDownLatch(1)
            worker.submit { release.await(2, TimeUnit.SECONDS) }
            var observed = visible
            val click = checkNotNull(select(observed))
            val submitted = worker.submit<Int?> {
                if (click.allows(observed, at + 10)) click.sourceId else null
            }
            observed = after
            release.countDown()
            expect(submitted.get(2, TimeUnit.SECONDS) == if (after === visible) 21 else null)
        }
    } finally {
        worker.shutdownNow()
    }

    val moved = visible.copy(virtual = listOf(20), main = listOf(21, 11), virtualState = Any())
    expect(ticket.confirms(moved, 21, true))
    expect(!ticket.confirms(moved, 21, false))
    expect(!ticket.confirms(moved, 22, true))
    expect(!ticket.confirms(moved.copy(displayId = 8), 21, true))
    expect(!ticket.confirms(null, 21, true))
    expect(!ticket.confirms(moved.copy(main = listOf(11)), 11, true))
    expect(!ticket.confirms(moved.copy(main = listOf(10)), 10, true))
    val recreated = moved.copy(main = listOf(23, 11))
    expect(ticket.confirms(recreated, 23, true))
    expect(!ticket.confirms(recreated.copy(virtual = listOf(20, 21)), 23, true))
    expect(!ticket.confirms(recreated.copy(virtual = listOf(20, 23)), 23, true))
    println("$checked virtual handoff checks passed, including three queued clicks")
}
