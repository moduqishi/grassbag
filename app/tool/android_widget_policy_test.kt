package dev.grassbag.grassbag

import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream

private fun key(app:Char, revision:Char) = "gbm-" + app.toString().repeat(32) + "-" + revision.toString().repeat(32)
private fun persist(l: WidgetLedger) = ByteArrayOutputStream().apply { l.write(DataOutputStream(this)) }.toByteArray()
private fun recreate(l: WidgetLedger) = WidgetLedger.read(DataInputStream(ByteArrayInputStream(persist(l))))

fun main() {
    val a = ProgressCard(key('a','b'), "Focus", 2, 4)
    val b = ProgressCard(key('c','d'), "Stretch", 10, 20)
    check(a.valid() && b.valid())
    for (bad in arrayOf(a.copy(key="app"), a.copy(label="A\nB"), a.copy(value=5),
            a.copy(goal=1000), a.copy(value=-1), a.copy(label="https://example.invalid"))) {
        check(!bad.valid())
    }
    var book = WidgetLedger()
    val time = 1_800_000L
    val ours = setOf(5,6,7)
    fun request(card:ProgressCard) = checkNotNull(book.request(card, time))
    // No system confirmation, no readable display data, even after a restart.
    val waiting = request(a)
    check(!String(persist(book)).contains("Focus"))
    book = recreate(book)
    check(!book.active(a.key) && book.slot(5) == null)
    check(!book.accept(waiting, a, 12, ours, time))
    check(!book.accept(request(a), a.copy(value=3), 5, ours, time))
    check(!book.accept(request(a), a, 5, ours, time + 300001))
    check(!book.accept(request(a), a, 5, ours, time - 1))
    val once = request(a)
    check(book.accept(once, a, 5, ours, time))
    check(!book.accept(once, a, 6, ours, time))
    check(!book.accept(request(b), b, 5, ours, time))
    check(book.accept(request(a), a, 6, ours, time))
    check(book.accept(request(b), b, 7, ours, time))
    book = recreate(book)
    check(book.active(a.key) && book.active(b.key))
    check(book.publish(a.key, 3, 4) == listOf(5,6))
    check(book.publish(a.key, 3, 4).isEmpty())
    check(book.publish(a.key, 5, 4).isEmpty())
    check(book.publish(key('a','d'), 1, 4).isEmpty())
    check(book.slot(7)?.card == b)
    check(book.slot(5)?.card == a.copy(value=3))
    book.delete(intArrayOf(6))
    check(book.slot(6) == null && book.active(a.key))
    book.restore(intArrayOf(5, 7), intArrayOf(7, 5), setOf(5,7))
    check(book.slot(5)?.card == b && book.slot(7)?.card == a.copy(value=3))
    check(book.slot(7)?.nonce != once)
    val stale = request(a)
    check(book.retire("gbm-").isEmpty())
    check(book.retire(a.key.take(37)) == listOf(7))
    book = recreate(book)
    check(!book.active(a.key) && book.active(b.key))
    check(!book.accept(stale, a, 6, ours, time))
    book.restore(intArrayOf(100), intArrayOf(10), setOf(10))
    check(book.slot(10) == null)
    book.delete(intArrayOf(5))
    check(!book.active(b.key))
    println("WidgetLedger: approved-only binding, bounded refresh, restart, deletion, restore and revocation OK")
}
