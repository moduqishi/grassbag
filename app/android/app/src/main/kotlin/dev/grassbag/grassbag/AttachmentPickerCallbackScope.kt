package dev.grassbag.grassbag

/** An Activity result belongs only to its pending in-memory picker callback. */
internal class AttachmentPickerCallbackScope<T : Any> {
    private var pending: Pair<Int, T>? = null

    fun begin(requestCode: Int, callback: T): Boolean {
        if (pending != null) return false
        pending = requestCode to callback
        return true
    }

    fun take(requestCode: Int): T? {
        val match = pending ?: return null
        if (match.first != requestCode) return null
        pending = null
        return match.second
    }

    fun clear(): T? = pending?.second.also { pending = null }
}
