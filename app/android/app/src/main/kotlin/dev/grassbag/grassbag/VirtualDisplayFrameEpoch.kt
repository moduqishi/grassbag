package dev.grassbag.grassbag

/**
 * Tracks producer evidence for exactly one attached Surface generation.
 * Callers serialize it with the actual Surface, display and frame buffer.
 */
internal class VirtualDisplayFrameEpoch {
    var generation: Long = 0L
        private set
    var ready: Boolean = false
        private set
    private var paused = false
    private var timestamp = 0L

    fun publish(timestampNanos: Long): Boolean {
        // Android Surface timestamps are source-local, not a wall-clock timer.
        if (paused || timestampNanos <= timestamp) return false
        timestamp = timestampNanos
        ready = true
        return true
    }

    fun setPaused(value: Boolean) {
        if (value && !paused) invalidate()
        paused = value
    }

    fun newSurface() {
        invalidate()
        timestamp = 0L
    }

    fun matches(sourceGeneration: Long): Boolean = ready && generation == sourceGeneration

    private fun invalidate() {
        generation++
        ready = false
    }
}
