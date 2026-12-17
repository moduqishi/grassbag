package dev.grassbag.grassbag

import java.nio.file.Files
import java.nio.file.LinkOption
import java.nio.file.Path
import java.nio.file.attribute.PosixFilePermissions

// Standalone JVM test: compile this and TemporaryCacheCleanup.kt with Kotlin
// (JVM target 17), run Temporary_cache_cleanup_testKt as an unprivileged POSIX user.
fun main() {
    fun checkCleanup(name: String, test: (Path) -> Unit) {
        val root = Files.createTempDirectory("grassbag-cleanup-test")
        try {
            test(root)
            println("PASS: $name")
        } finally {
            // Fixture root is isolated and all its ordinary and temporary data is synthetic.
            Files.walk(root).use { paths ->
                paths.sorted(Comparator.reverseOrder()).forEach { Files.deleteIfExists(it) }
            }
        }
    }

    fun Path.file(dir: String, name: String, text: String): Path =
        Files.write(Files.createDirectories(resolve(dir)).resolve(name), text.toByteArray())

    fun Path.text(): String = String(Files.readAllBytes(this), Charsets.UTF_8)

    val sid = listOf("synthetic-temp-id")
    checkCleanup("no private cache is an idempotent success") { root ->
        check(TemporaryCacheCleanup.clear(root.toFile(), emptyList()) { error("unexpected scrub") })
        check(TemporaryCacheCleanup.clear(root.toFile(), emptyList()) { error("unexpected scrub") })
    }
    checkCleanup("clean actual private artifacts and retain ordinary camera, share and PDF") { root ->
        val ordinary = listOf("camera", "share", "pdf_preview", "ephemeral_share_ordinary")
            .map { root.file(it, "ordinary.txt", it) }
        val legacy = root.file("ephemeral_camera", "temp.jpg", "synthetic")
        val share = root.file("ephemeral_share/subdir", "temp.txt", "synthetic")
        var calls = 0
        check(TemporaryCacheCleanup.clear(root.toFile(), sid) {
            check(it == sid)
            calls++
        })
        check(!Files.exists(legacy) && !Files.exists(share) && calls == 1)
        ordinary.forEach { check(it.text() == it.parent.fileName.toString()) }
    }
    checkCleanup("permission denial returns false and still clears the other scope and audit") { root ->
        val blocked = root.file("ephemeral_camera", "temp.jpg", "synthetic")
        val open = root.file("ephemeral_share", "temp.txt", "synthetic")
        val ordinary = root.file("camera", "ordinary.jpg", "keep")
        var scrubbed = false
        Files.setPosixFilePermissions(blocked.parent, PosixFilePermissions.fromString("r-x------"))
        try {
            check(!TemporaryCacheCleanup.clear(root.toFile(), sid) { scrubbed = true })
            check(blocked.text() == "synthetic" && !Files.exists(open))
            check(ordinary.text() == "keep" && scrubbed)
        } finally {
            Files.setPosixFilePermissions(blocked.parent, PosixFilePermissions.fromString("rwx------"))
        }
        check(TemporaryCacheCleanup.clear(root.toFile(), sid) {})
        check(!Files.exists(blocked))
    }
    checkCleanup("audit failure does not undo disk cleanup or claim success") { root ->
        val temp = root.file("ephemeral_share", "temp.txt", "synthetic")
        check(!TemporaryCacheCleanup.clear(root.toFile(), sid) { error("synthetic audit failure") })
        check(!Files.exists(temp))
    }
    checkCleanup("unavailable cache root remains unconfirmed but audit still runs") { root ->
        var scrubbed = false
        check(!TemporaryCacheCleanup.clear(root.resolve("missing").toFile(), sid) { scrubbed = true })
        check(scrubbed)
    }
    checkCleanup("link roots and child links do not remove ordinary cache contents") { root ->
        val ordinary = root.file("camera", "ordinary.jpg", "keep original")
        val rootLink = Files.createSymbolicLink(root.resolve("ephemeral_camera"), ordinary.parent)
        val share = Files.createDirectories(root.resolve("ephemeral_share"))
        val childLink = Files.createSymbolicLink(share.resolve("linked"), ordinary.parent)
        check(TemporaryCacheCleanup.clear(root.toFile(), sid) {})
        check(!Files.exists(rootLink, LinkOption.NOFOLLOW_LINKS))
        check(!Files.exists(childLink, LinkOption.NOFOLLOW_LINKS))
        check(ordinary.text() == "keep original")
    }
    checkCleanup("dangling link is removed and the result is idempotent") { root ->
        val link = Files.createSymbolicLink(root.resolve("ephemeral_camera"), root.resolve("missing"))
        check(TemporaryCacheCleanup.clear(root.toFile(), emptyList()) {})
        check(!Files.exists(link, LinkOption.NOFOLLOW_LINKS))
        check(TemporaryCacheCleanup.clear(root.toFile(), emptyList()) {})
    }
}
