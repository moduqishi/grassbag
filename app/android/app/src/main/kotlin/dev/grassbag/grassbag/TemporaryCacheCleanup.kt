package dev.grassbag.grassbag

import java.io.File
import java.io.IOException
import java.nio.file.FileVisitResult
import java.nio.file.Files
import java.nio.file.LinkOption
import java.nio.file.NoSuchFileException
import java.nio.file.Path
import java.nio.file.SimpleFileVisitor
import java.nio.file.attribute.BasicFileAttributes

/** Clears only Android's private legacy camera and temporary share cache roots. */
internal object TemporaryCacheCleanup {
    fun clear(
        cacheDir: File,
        sessionIds: List<String>,
        scrubTraces: (List<String>) -> Unit,
    ): Boolean {
        val root = try {
            cacheDir.toPath().toRealPath()
        } catch (_: IOException) {
            null
        } catch (_: SecurityException) {
            null
        }
        // Do not short-circuit: a failed scope must not skip cleanup of the others.
        val cameraClean = root?.let { clearTree(it.resolve("ephemeral_camera")) } ?: false
        val shareClean = root?.let { clearTree(it.resolve("ephemeral_share")) } ?: false
        val tracesClean = sessionIds.isEmpty() || runCatching { scrubTraces(sessionIds) }.isSuccess
        return cameraClean && shareClean && tracesClean
    }

    private fun clearTree(root: Path): Boolean {
        var succeeded = true
        return try {
            // No FOLLOW_LINKS: remove a symbolic link as an entry, never the
            // ordinary cache or external file it may point at.
            Files.walkFileTree(root, object : SimpleFileVisitor<Path>() {
                private fun deleteEntry(file: Path): FileVisitResult {
                    try {
                        Files.deleteIfExists(file)
                    } catch (_: IOException) {
                        succeeded = false
                    } catch (_: SecurityException) {
                        succeeded = false
                    }
                    return FileVisitResult.CONTINUE
                }

                override fun visitFile(file: Path, attrs: BasicFileAttributes): FileVisitResult =
                    deleteEntry(file)

                override fun visitFileFailed(file: Path, exc: IOException): FileVisitResult {
                    if (exc !is NoSuchFileException) succeeded = false
                    return FileVisitResult.CONTINUE
                }

                override fun postVisitDirectory(dir: Path, exc: IOException?): FileVisitResult {
                    if (exc != null && exc !is NoSuchFileException) succeeded = false
                    return deleteEntry(dir)
                }
            })
            // exists() may return false on I/O/permission failures. Require
            // observable absence, including for a dangling symlink.
            succeeded && try {
                Files.readAttributes(root, BasicFileAttributes::class.java, LinkOption.NOFOLLOW_LINKS)
                false
            } catch (_: NoSuchFileException) {
                true
            }
        } catch (_: IOException) {
            false
        } catch (_: SecurityException) {
            false
        }
    }
}
