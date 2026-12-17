#!/usr/bin/env python3
"""Emit a Kotlin/JVM regression using production relay methods and a fake GL queue."""
import sys
from pathlib import Path
from textwrap import dedent

src = Path(sys.argv[1]).read_text()
apply_epoch = src[src.index("    fun setProducerEpoch("):src.index("    fun attach(")]
if "    private fun acceptSourceFrame(" in src:
    frame = src[src.index("    private fun acceptSourceFrame("):src.index("    private fun draw(w:")]
else:
    start = src.index("                val epoch = onSourceFrame(this, timestamp)")
    end = src.index("            }.onFailure", start)
    frame = dedent(src[start:end]).replace("return@runCatching", "return")
    frame = "private fun acceptSourceFrame(timestamp: Long) {\n" + frame + "\n}"

print("""
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference

private const val NO_EPOCH = -1L
private object Looper {
    var current: Any? = null
    fun myLooper(): Any? = current
}
private class Fixture {
    private class Preview(val confirmedEpoch: AtomicLong)
    private data class ProducerFrame(val epoch: Long, val timestamp: Long)
    private val work = ArrayDeque<Runnable>()
    private val handler = object {
        val looper = Any()
        fun post(task: Runnable) { work.addLast(task) }
    }
    private val wantedEpoch = AtomicLong(7L)
    private val closed = AtomicBoolean(false)
    private val selected = AtomicReference(Preview(AtomicLong(7L)))
    private var enabledEpoch = 7L
    private var publishedEpoch: Long? = 7L
    private var frame: ProducerFrame? = ProducerFrame(7L, 10L)
    var swaps = 0
        private set
    val presentedEpoch get() = frame?.epoch
    val lastBuffer get() = frame?.timestamp
    private fun onSourceFrame(relay: Fixture, timestamp: Long): Long? = publishedEpoch
    private fun drawPreview() { swaps++ }
    private fun releaseOutput() = Unit

    fun queueSourceFrame(timestamp: Long, controllerEpoch: Long?) {
        work.addLast(Runnable {
            publishedEpoch = controllerEpoch
            acceptSourceFrame(timestamp)
        })
    }
    fun drain() {
        Looper.current = handler.looper
        try { while (work.isNotEmpty()) work.removeFirst().run() }
        finally { Looper.current = null }
    }
""")
print(apply_epoch)
print(frame)
print("""
}
fun main() {
    val paused = Fixture()
    paused.queueSourceFrame(11L, 7L)
    paused.setProducerEpoch(null)
    paused.drain()
    check(paused.swaps == 0 && paused.presentedEpoch == null)

    val lateOld = Fixture()
    lateOld.queueSourceFrame(11L, 7L)
    lateOld.setProducerEpoch(null)
    lateOld.setProducerEpoch(8L)
    lateOld.drain()
    check(lateOld.swaps == 0 && lateOld.presentedEpoch == null)

    val noCallback = Fixture()
    noCallback.setProducerEpoch(null)
    noCallback.setProducerEpoch(8L)
    noCallback.drain()
    check(noCallback.swaps == 0 && noCallback.presentedEpoch == null)

    val resume = Fixture()
    // Real frame notification queued before the off-thread apply for its epoch.
    resume.queueSourceFrame(11L, 8L)
    resume.setProducerEpoch(null)
    resume.setProducerEpoch(8L)
    resume.drain()
    check(resume.swaps == 1 && resume.presentedEpoch == 8L && resume.lastBuffer == 11L) {
        "the only resumed frame was dropped or cleared"
    }

    val ordered = Fixture()
    ordered.setProducerEpoch(null)
    ordered.setProducerEpoch(8L)
    ordered.queueSourceFrame(11L, 8L)
    ordered.drain()
    check(ordered.swaps == 1 && ordered.presentedEpoch == 8L)
    println("5 relay resume scheduler checks passed, no EGL or device")
}
""")
