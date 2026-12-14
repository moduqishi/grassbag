package dev.grassbag.grassbag

fun main() {
    var checked = 0
    fun expect(condition: Boolean) {
        check(condition) { "virtual frame lifecycle check failed after " + checked + " assertions" }
        checked++
    }

    val producer = VirtualDisplayFrameEpoch()
    val first = producer.generation
    expect(!producer.matches(first))
    expect(!producer.publish(0))
    expect(producer.publish(100))
    expect(producer.matches(first))
    expect(!producer.publish(100))
    expect(!producer.publish(99))
    // An unchanged static frame remains usable, without a wall-clock expiry.
    expect(producer.matches(first))

    producer.setPaused(true)
    val paused = producer.generation
    expect(paused != first)
    expect(!producer.ready)
    expect(!producer.publish(101))
    producer.setPaused(true)
    expect(producer.generation == paused)
    producer.setPaused(false)
    expect(!producer.ready)
    expect(!producer.publish(100))
    expect(producer.publish(101))
    expect(!producer.matches(first))
    expect(producer.matches(paused))

    producer.newSurface()
    val changed = producer.generation
    expect(!producer.ready)
    expect(producer.publish(1)) // A different consumer may use a different clock.
    expect(producer.matches(changed))
    expect(!producer.matches(paused))

    producer.setPaused(true)
    producer.newSurface()
    expect(!producer.publish(200))
    producer.setPaused(false)
    expect(producer.publish(1))
    expect(!producer.matches(changed))

    println(checked.toString() + " virtual display frame lifecycle cases passed")
}
