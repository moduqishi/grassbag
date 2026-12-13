package dev.grassbag.grassbag

import java.io.DataInputStream
import java.io.DataOutputStream
import java.security.MessageDigest
import java.util.UUID

/** The whole launcher data contract. No URI, JS, source file, chat or arbitrary text payload. */
internal data class ProgressCard(val key: String, val label: String, val value: Int, val goal: Int) {
    fun valid() = MiniAppHomeGate.valid(key) && title.matches(label) &&
        label.isNotBlank() && goal in 1..999 && value in 0..goal

    // A one-shot system callback must correspond to the exact preview the user approved.
    fun seal(nonce: String) = MessageDigest.getInstance("SHA-256")
        .digest("$nonce|$key|$label|$value|$goal".toByteArray())
        .joinToString("") { "%02x".format(it) }

    private companion object {
        val title = Regex("[\\p{L}\\p{N} _·()（）-]{1,24}")
    }
}

internal class WidgetLedger {
    data class Slot(val nonce: String, val card: ProgressCard)
    private data class Pending(val key: String, val whenMs: Long, val seal: String)
    private val pending = linkedMapOf<String, Pending>()
    private val slots = linkedMapOf<Int, Slot>()

    fun request(card: ProgressCard, now: Long): String? {
        if (!card.valid()) return null
        prune(now)
        if (pending.size >= 16 || slots.size >= 128) return null
        val nonce = UUID.randomUUID().toString()
        pending[nonce] = Pending(card.key, now, card.seal(nonce))
        return nonce
    }

    fun cancel(nonce: String) { pending.remove(nonce) }

    fun accept(nonce: String, card: ProgressCard, id: Int, ours: Set<Int>, now: Long): Boolean {
        val p = pending.remove(nonce) ?: return false
        if (id <= 0 || id !in ours || id in slots || slots.size >= 128 ||
            now - p.whenMs !in 0L..TTL || !card.valid() ||
            p.key != card.key || p.seal != card.seal(nonce)) return false
        slots[id] = Slot(nonce, card)
        return true
    }

    fun prune(now: Long) { pending.entries.removeAll { now - it.value.whenMs !in 0L..TTL } }
    fun slot(id: Int) = slots[id]
    fun active(key: String) = slots.values.any { it.card.key == key }
    fun delete(ids: IntArray) = ids.forEach { slots.remove(it) }

    fun retire(prefix: String): List<Int> {
        if (!MiniAppHomeGate.validPrefix(prefix)) return emptyList()
        pending.entries.removeAll { it.value.key.startsWith(prefix) }
        val ids = slots.filterValues { it.card.key.startsWith(prefix) }.keys.toList()
        ids.forEach { slots.remove(it) }
        return ids
    }

    fun publish(key: String, value: Int, goal: Int): List<Int> {
        if (!MiniAppHomeGate.valid(key) || goal !in 1..999 || value !in 0..goal) return emptyList()
        val changed = mutableListOf<Int>()
        for ((id, slot) in slots) if (slot.card.key == key) {
            val next = slot.card.copy(value = value, goal = goal)
            if (slot.card != next) {
                slots[id] = slot.copy(card = next)
                changed.add(id)
            }
        }
        return changed
    }

    // A restore may permute IDs. Never pick a project from a name or an unknown old ID.
    fun restore(old: IntArray, fresh: IntArray, ours: Set<Int>) {
        val previous = old.map { slots[it] }
        delete(old)
        delete(fresh)
        if (old.size != fresh.size || old.toSet().size != old.size ||
            fresh.toSet().size != fresh.size) return
        for ((i, id) in fresh.withIndex()) {
            val saved = previous[i] ?: continue
            if (id > 0 && id in ours) {
                slots[id] = saved.copy(nonce = UUID.randomUUID().toString())
            }
        }
    }

    fun write(out: DataOutputStream) {
        out.writeInt(1)
        out.writeInt(pending.size)
        for ((nonce, p) in pending) {
            out.writeUTF(nonce); out.writeUTF(p.key); out.writeLong(p.whenMs); out.writeUTF(p.seal)
        }
        out.writeInt(slots.size)
        for ((id, slot) in slots) {
            out.writeInt(id); out.writeUTF(slot.nonce)
            with(slot.card) {
                out.writeUTF(key); out.writeUTF(label); out.writeInt(value); out.writeInt(goal)
            }
        }
        out.flush()
    }

    companion object {
        private const val TTL = 5 * 60 * 1000L
        fun read(input: DataInputStream) = WidgetLedger().apply {
            require(input.readInt() == 1)
            repeat(input.readInt().also { require(it in 0..16) }) {
                val nonce = input.readUTF()
                pending[nonce] = Pending(input.readUTF(), input.readLong(), input.readUTF())
            }
            repeat(input.readInt().also { require(it in 0..128) }) {
                val id = input.readInt()
                val nonce = input.readUTF()
                val card = ProgressCard(input.readUTF(), input.readUTF(), input.readInt(), input.readInt())
                require(id > 0 && id !in slots && nonce.length == 36 && card.valid())
                slots[id] = Slot(nonce, card)
            }
        }
    }
}
