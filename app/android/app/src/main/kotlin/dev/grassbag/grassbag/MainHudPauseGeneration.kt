package dev.grassbag.grassbag

import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

/** Fence main-screen actions planned before the user took the main HUD controls. */
internal class MainHudPauseGeneration {
    data class Ticket(val generation: Long, val arrivedPaused: Boolean)

    private val generation = AtomicLong()
    private val transitionLock = Any()

    fun sample(isPaused: () -> Boolean): Ticket {
        val before = generation.get()
        val paused = isPaused()
        val after = generation.get()
        return Ticket(after, paused || before != after || after % 2L != 0L)
    }

    fun transition(change: () -> Unit) = synchronized(transitionLock) {
        generation.incrementAndGet() // odd while the native pause latch changes
        try {
            change()
        } finally {
            generation.incrementAndGet()
        }
    }

    // All native pause entry points, and Emergency Stop, publish to the same main-only fence.
    // A redundant write does not invalidate an otherwise legitimate pending request.
    fun setLatch(state: AtomicBoolean, value: Boolean): Boolean = synchronized(transitionLock) {
        val before = state.get()
        if (before != value) transition { state.set(value) }
        before
    }

    fun blocksWrite(ticket: Ticket?, displayId: Int, tool: String, currentlyPaused: Boolean): Boolean {
        if (displayId != MAIN || tool !in targetedWrites) return false
        val current = generation.get()
        return currentlyPaused || current % 2L != 0L || ticket == null ||
            ticket.arrivedPaused || ticket.generation != current
    }

    // Captures the daemon-ingress identity even if Android bounces execution to its UI/IME thread.
    fun guard(ticket: Ticket?, displayId: Int, tool: String, isPaused: () -> Boolean): () -> Boolean =
        { !blocksWrite(ticket, displayId, tool, isPaused()) }

    class TransportRevoked : IllegalStateException(FENCED_TRANSPORT_ERROR)

    companion object {
        val shared = MainHudPauseGeneration()
        const val FENCED_TRANSPORT_ERROR = "main_action_invalidated_by_pause_or_stop"
        const val FENCED_TRANSPORT_EXIT = -32019

        // Runs on the actual submitting thread, not the thread that queued the work.
        fun requireTransportAllowed(beforeDispatch: (() -> Boolean)?) {
            if (beforeDispatch?.invoke() == false) throw TransportRevoked()
        }

        fun <T> dispatch(beforeDispatch: (() -> Boolean)?, submit: () -> T): T {
            requireTransportAllowed(beforeDispatch)
            return submit()
        }

        private const val MAIN = 0 // Android Display.DEFAULT_DISPLAY, after actual route selection.
        private val targetedWrites = setOf(
            "phone_open", "phone_tap", "phone_long_press", "phone_scroll",
            "phone_swipe", "phone_key", "phone_type", "phone_intent"
        )
    }
}
