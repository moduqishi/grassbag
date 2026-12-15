package dev.grassbag.grassbag

import java.util.concurrent.atomic.AtomicReference

internal class CoreUpgradeCancelled : RuntimeException("已取消 DSH 更新，保留当前核心")

/** Cancellation can win only while staging. Once activation starts, finish or roll back. */
internal class CoreUpgradeControl {
    private enum class Phase { STAGING, CANCELLED, ACTIVATING }
    private val phase = AtomicReference(Phase.STAGING)

    fun cancel(): Boolean =
        phase.compareAndSet(Phase.STAGING, Phase.CANCELLED) || phase.get() == Phase.CANCELLED

    fun isCancelled(): Boolean = phase.get() == Phase.CANCELLED

    fun requireStaging() {
        if (isCancelled()) throw CoreUpgradeCancelled()
    }

    fun beginActivation() {
        if (!phase.compareAndSet(Phase.STAGING, Phase.ACTIVATING)) throw CoreUpgradeCancelled()
    }
}

internal enum class CoreInstallWait { EXITED, CANCELLED, DEADLINE }

/**
 * Installation has no reliable percentage. Report elapsed time on a monotonic
 * clock, and impose an overall, never a no-output, deadline.
 */
internal fun awaitCoreInstall(
    waitForExit: (Long) -> Boolean,
    isCancelled: () -> Boolean,
    onWaiting: (Long) -> Unit,
    timeoutMs: Long = 5 * 60 * 1000L,
    heartbeatMs: Long = 5_000L,
    pollMs: Long = 250L,
    monotonicMillis: () -> Long = { System.nanoTime() / 1_000_000L },
): CoreInstallWait {
    val start = monotonicMillis()
    var nextHeartbeat = heartbeatMs
    while (true) {
        if (isCancelled()) return CoreInstallWait.CANCELLED
        val elapsed = (monotonicMillis() - start).coerceAtLeast(0L)
        if (elapsed >= timeoutMs) return CoreInstallWait.DEADLINE
        if (elapsed >= nextHeartbeat) {
            onWaiting(elapsed)
            nextHeartbeat = elapsed + heartbeatMs
        }
        if (waitForExit(minOf(pollMs, timeoutMs - elapsed))) {
            return if (isCancelled()) CoreInstallWait.CANCELLED else CoreInstallWait.EXITED
        }
    }
}

internal fun <T> installCoreWithSourceFallback(
    sources: List<T>,
    control: CoreUpgradeControl,
    trySource: (Int, T) -> String?,
) {
    var lastError = "未找到可用的 npm 下载源"
    for ((index, source) in sources.withIndex()) {
        control.requireStaging()
        val failure = trySource(index, source)
        control.requireStaging()
        if (failure == null) return
        lastError = failure
    }
    error(lastError)
}

/** Keep the existing rollback slot until the new slot passes its startup health check. */
internal class CoreUpgradeFiles(
    private val candidate: java.io.File,
    private val standby: java.io.File,
    private val backup: java.io.File,
    private val removeTree: (java.io.File) -> Unit,
) {
    private var ownsStandby = false
    private var hasBackup = false

    fun promote() {
        if (standby.exists()) {
            check(!backup.exists() && standby.renameTo(backup)) { "无法保留原回滚槽，未切换当前核心" }
            hasBackup = true
        }
        ownsStandby = true
        check(candidate.renameTo(standby)) { "无法激活已验证的更新目录" }
    }

    fun discard(activeSlot: String) {
        if (candidate.exists()) removeTree(candidate)
        // Never remove the candidate if metadata still considers it active.
        if (!ownsStandby || activeSlot == standby.name) return
        if (standby.exists()) removeTree(standby)
        if (hasBackup) {
            check(backup.renameTo(standby)) { "上一备用槽仍保存在隔离备份中" }
            hasBackup = false
        }
        ownsStandby = false
    }

    fun accept() {
        ownsStandby = false
        if (hasBackup) {
            removeTree(backup)
            hasBackup = false
        }
    }
}
