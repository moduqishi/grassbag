package dev.grassbag.grassbag

import android.system.ErrnoException
import android.system.Os
import android.system.OsConstants
import android.system.StructStat
import java.io.BufferedInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileDescriptor
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.FilterInputStream
import java.io.FilterOutputStream
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.nio.file.Files
import java.nio.file.LinkOption
import java.nio.file.Path
import java.nio.file.Paths
import java.nio.file.StandardCopyOption
import java.nio.file.StandardOpenOption
import java.security.MessageDigest
import java.util.zip.GZIPInputStream

/**
 * Pure-Kotlin streaming USTAR / PAX / GNU tar.gz extractor tailored for Android unprivileged
 * Linux rootfs & Node/DSH bundles:
 *  - Verifies SHA-256 on the compressed stream in a single pass (zero extra disk copy!)
 *  - Enforces uncompressed byte, single-file, entry-count, and trailing-drain quotas
 *  - Preserves POSIX symlinks, hardlinks, and executable permissions via `android.system.Os`
 *  - Uses `O_NOFOLLOW` regular-file opens and strict directory segment checks against symlink/file clobbering
 *  - Stages non-fresh verified overlays in an isolated sibling directory before atomic merge
 *  - Safely skips char/block/fifo device nodes (PRoot bind-mounts Android's real `/dev`)
 *  - Reports compressed-byte extraction progress smoothly for UI onboarding bars
 */
object TarGzExtractor {

    const val DEFAULT_MAX_UNCOMPRESSED_BYTES = 1200L * 1024L * 1024L // 1200 MiB
    const val DEFAULT_MAX_ENTRIES = 100_000
    const val DEFAULT_MAX_SINGLE_FILE_BYTES = 512L * 1024L * 1024L // 512 MiB
    const val DEFAULT_MAX_TRAILING_DRAIN_BYTES = 1024L * 1024L // 1 MiB

    private class CountingDigestInputStream(
        input: InputStream,
        private val digest: MessageDigest?,
        private val totalBytes: Long,
        private val onProgress: ((Long, Long) -> Unit)?
    ) : FilterInputStream(input) {
        var bytesRead: Long = 0
            private set
        private var lastReported: Long = 0

        override fun read(): Int {
            val b = super.read()
            if (b >= 0) {
                digest?.update(b.toByte())
                bytesRead++
                maybeReport()
            }
            return b
        }

        override fun read(b: ByteArray, off: Int, len: Int): Int {
            val n = super.read(b, off, len)
            if (n > 0) {
                digest?.update(b, off, n)
                bytesRead += n
                maybeReport()
            }
            return n
        }

        private fun maybeReport() {
            if (onProgress != null && bytesRead - lastReported >= 512 * 1024) {
                lastReported = bytesRead
                onProgress.invoke(bytesRead, totalBytes)
            }
        }
    }

    fun extractStream(
        compressedStream: InputStream,
        destDir: File,
        expectedSha256: String = "",
        totalCompressedBytes: Long = 0L,
        freshDir: Boolean = false,
        maxUncompressedBytes: Long = DEFAULT_MAX_UNCOMPRESSED_BYTES,
        maxEntries: Int = DEFAULT_MAX_ENTRIES,
        maxSingleFileBytes: Long = DEFAULT_MAX_SINGLE_FILE_BYTES,
        maxTrailingDrainBytes: Long = DEFAULT_MAX_TRAILING_DRAIN_BYTES,
        onProgress: ((bytesRead: Long, totalBytes: Long) -> Unit)? = null
    ) {
        extractStreamWithOptions(
            compressedStream = compressedStream,
            destDir = destDir,
            expectedSha256 = expectedSha256,
            totalCompressedBytes = totalCompressedBytes,
            freshDir = freshDir,
            maxUncompressedBytes = maxUncompressedBytes,
            maxEntries = maxEntries,
            maxSingleFileBytes = maxSingleFileBytes,
            maxTrailingDrainBytes = maxTrailingDrainBytes,
            allowHardlinks = true,
            stageOverlay = !freshDir && expectedSha256.isNotBlank(),
            onProgress = onProgress
        )
    }

    internal fun extractStreamWithOptions(
        compressedStream: InputStream,
        destDir: File,
        expectedSha256: String = "",
        totalCompressedBytes: Long = 0L,
        freshDir: Boolean = false,
        maxUncompressedBytes: Long = DEFAULT_MAX_UNCOMPRESSED_BYTES,
        maxEntries: Int = DEFAULT_MAX_ENTRIES,
        maxSingleFileBytes: Long = DEFAULT_MAX_SINGLE_FILE_BYTES,
        maxTrailingDrainBytes: Long = DEFAULT_MAX_TRAILING_DRAIN_BYTES,
        allowHardlinks: Boolean = true,
        stageOverlay: Boolean = !freshDir && expectedSha256.isNotBlank(),
        onProgress: ((bytesRead: Long, totalBytes: Long) -> Unit)? = null
    ) {
        if (maxUncompressedBytes < 0L) {
            throw IllegalArgumentException("maxUncompressedBytes must be non-negative: $maxUncompressedBytes")
        }
        if (maxEntries < 0) {
            throw IllegalArgumentException("maxEntries must be non-negative: $maxEntries")
        }
        if (maxSingleFileBytes < 0L) {
            throw IllegalArgumentException("maxSingleFileBytes must be non-negative: $maxSingleFileBytes")
        }
        if (maxTrailingDrainBytes < 0L) {
            throw IllegalArgumentException("maxTrailingDrainBytes must be non-negative: $maxTrailingDrainBytes")
        }

        if (!freshDir && stageOverlay) {
            destDir.mkdirs()
            val canonicalDest = destDir.canonicalFile
            val stageParent = canonicalDest.parentFile?.takeIf { it.isDirectory && it.canWrite() } ?: canonicalDest
            val stageDir = Files.createTempDirectory(stageParent.toPath(), "${canonicalDest.name}.stage-").toFile()
            try {
                extractStreamCore(
                    compressedStream = compressedStream,
                    destDir = stageDir,
                    expectedSha256 = expectedSha256,
                    totalCompressedBytes = totalCompressedBytes,
                    freshDir = true,
                    maxUncompressedBytes = maxUncompressedBytes,
                    maxEntries = maxEntries,
                    maxSingleFileBytes = maxSingleFileBytes,
                    maxTrailingDrainBytes = maxTrailingDrainBytes,
                    allowHardlinks = allowHardlinks,
                    onProgress = onProgress
                )
                mergeStagedDirectoryNoFollow(stageDir, canonicalDest)
            } finally {
                runCatching { deleteTreeNoFollow(stageDir) }
            }
            return
        }

        extractStreamCore(
            compressedStream = compressedStream,
            destDir = destDir,
            expectedSha256 = expectedSha256,
            totalCompressedBytes = totalCompressedBytes,
            freshDir = freshDir,
            maxUncompressedBytes = maxUncompressedBytes,
            maxEntries = maxEntries,
            maxSingleFileBytes = maxSingleFileBytes,
            maxTrailingDrainBytes = maxTrailingDrainBytes,
            allowHardlinks = allowHardlinks,
            onProgress = onProgress
        )
    }

    private fun extractStreamCore(
        compressedStream: InputStream,
        destDir: File,
        expectedSha256: String,
        totalCompressedBytes: Long,
        freshDir: Boolean,
        maxUncompressedBytes: Long,
        maxEntries: Int,
        maxSingleFileBytes: Long,
        maxTrailingDrainBytes: Long,
        allowHardlinks: Boolean,
        onProgress: ((bytesRead: Long, totalBytes: Long) -> Unit)?
    ) {
        destDir.mkdirs()
        val canonicalRoot = destDir.canonicalFile
        val rootPrefix = canonicalRoot.path + File.separator
        val digest = if (expectedSha256.isNotBlank()) MessageDigest.getInstance("SHA-256") else null
        val counting = CountingDigestInputStream(
            BufferedInputStream(compressedStream, 131072),
            digest,
            totalCompressedBytes,
            onProgress
        )

        val deferredHardlinks = ArrayList<Pair<File, File>>()
        val verifiedParents = HashSet<String>(512)
        verifiedParents.add(canonicalRoot.path)
        val createdDirs = HashSet<String>(512)
        createdDirs.add(canonicalRoot.path)
        val createdSymlinks = HashSet<String>(64)
        val createdHardlinks = HashSet<String>(64)
        val createdThisRun = if (freshDir) null else ArrayList<File>()
        val header = ByteArray(512)
        val ioBuf = ByteArray(131072)

        var totalUncompressedBytes = 0L
        var entryCount = 0
        var metaHeaderCount = 0L
        val maxMetaHeaders = maxOf(maxEntries.toLong() * 4L, 16L)

        fun isWithinRoot(canon: File): Boolean =
            canon.path == canonicalRoot.path || canon.path.startsWith(rootPrefix)

        fun recordCreatedIfNew(file: File, existedBefore: Boolean) {
            if (createdThisRun != null && !existedBefore) {
                createdThisRun.add(file)
            }
        }

        fun accountUncompressedBytes(delta: Long) {
            if (delta < 0L) {
                throw IOException("Invalid negative uncompressed byte count: $delta")
            }
            if (delta > maxUncompressedBytes - totalUncompressedBytes) {
                throw IOException(
                    "Tar archive exceeds max uncompressed size limit ($maxUncompressedBytes bytes)"
                )
            }
            totalUncompressedBytes += delta
        }

        fun invalidateDirCache(path: String, canonPath: String?) {
            val prefix = path + File.separator
            val canonPrefix = canonPath?.let { it + File.separator }
            verifiedParents.removeAll { p ->
                p != canonicalRoot.path && (
                    p == path ||
                        p.startsWith(prefix) ||
                        (canonPath != null && (p == canonPath || p.startsWith(canonPrefix!!)))
                )
            }
            createdDirs.removeAll { p ->
                p != canonicalRoot.path && (
                    p == path ||
                        p.startsWith(prefix) ||
                        (canonPath != null && (p == canonPath || p.startsWith(canonPrefix!!)))
                )
            }
        }

        fun resolveCanonicalPath(path: Path, depth: Int = 0): File {
            if (depth > 40) {
                throw IOException("Too many symbolic links while resolving tar entry: $path")
            }
            if (Files.isSymbolicLink(path)) {
                val linkTarget = Files.readSymbolicLink(path)
                val resolved = if (linkTarget.isAbsolute) {
                    linkTarget.normalize()
                } else {
                    (path.parent ?: path).resolve(linkTarget).normalize()
                }
                return resolveCanonicalPath(resolved, depth + 1)
            }
            if (Files.exists(path, LinkOption.NOFOLLOW_LINKS)) {
                return path.toFile().canonicalFile
            }
            val parent = path.parent ?: return path.toFile().canonicalFile
            val resolvedParent = resolveCanonicalPath(parent, depth)
            val fileName = path.fileName?.toString() ?: return resolvedParent
            return File(resolvedParent, fileName)
        }

        fun ensureContainedDirectory(
            dir: File,
            createIfMissing: Boolean,
            escapeMessage: String
        ) {
            val dirRawPath = dir.path
            if (verifiedParents.contains(dirRawPath) &&
                (!createIfMissing || (freshDir && createdSymlinks.isEmpty()) || isDirectoryNoFollow(dir))
            ) {
                return
            }
            if (dirRawPath != canonicalRoot.path && !dirRawPath.startsWith(rootPrefix)) {
                if (isSymbolicLinkNoFollow(dir) || !isWithinRoot(resolveCanonicalPath(dir.toPath()))) {
                    throw IOException(escapeMessage)
                }
                return
            }
            val relPath = if (dirRawPath == canonicalRoot.path) "" else dirRawPath.removePrefix(rootPrefix)
            if (relPath.isEmpty()) {
                return
            }
            var current = canonicalRoot
            for (segment in relPath.split(File.separatorChar)) {
                if (segment.isEmpty()) continue
                current = File(current, segment)
                val currentRawPath = current.path
                if (verifiedParents.contains(currentRawPath) &&
                    ((freshDir && createdSymlinks.isEmpty()) || isDirectoryNoFollow(current))
                ) {
                    continue
                }
                if (isSymbolicLinkNoFollow(current)) {
                    throw IOException("$escapeMessage (symbolic link at $currentRawPath)")
                }
                val currentPath = current.toPath()
                val existed = existsNoFollow(current)
                if (existed) {
                    if (!isDirectoryNoFollow(current)) {
                        throw IOException("Tar directory path conflicts with existing non-directory: $currentRawPath")
                    }
                    val beforeCanon = resolveCanonicalPath(currentPath)
                    if (!isWithinRoot(beforeCanon)) {
                        throw IOException(escapeMessage)
                    }
                    if (beforeCanon.path == currentRawPath) {
                        verifiedParents.add(currentRawPath)
                        createdDirs.add(currentRawPath)
                    }
                } else if (createIfMissing) {
                    val beforeCanon = resolveCanonicalPath(currentPath)
                    if (!isWithinRoot(beforeCanon)) {
                        throw IOException(escapeMessage)
                    }
                    val made = current.mkdir()
                    if (!made && !isDirectoryNoFollow(current)) {
                        if (isSymbolicLinkNoFollow(current)) {
                            throw IOException("$escapeMessage (symbolic link at $currentRawPath)")
                        }
                        throw IOException("Failed to create tar directory: $currentRawPath")
                    }
                    if (isSymbolicLinkNoFollow(current) || !isDirectoryNoFollow(current)) {
                        throw IOException("Tar directory path is not a real directory: $currentRawPath")
                    }
                    val afterCanon = resolveCanonicalPath(currentPath)
                    if (!isWithinRoot(afterCanon)) {
                        throw IOException(escapeMessage)
                    }
                    if (made) {
                        recordCreatedIfNew(current, existedBefore = false)
                    }
                    if (afterCanon.path == currentRawPath) {
                        verifiedParents.add(currentRawPath)
                        createdDirs.add(currentRawPath)
                    }
                } else {
                    val beforeCanon = resolveCanonicalPath(currentPath)
                    if (!isWithinRoot(beforeCanon)) {
                        throw IOException(escapeMessage)
                    }
                }
            }
        }

        fun recordHardlink(file: File) {
            createdHardlinks.add(file.path)
            val parentCanon = file.parentFile?.canonicalFile
            if (parentCanon != null) {
                createdHardlinks.add(File(parentCanon, file.name).path)
            }
        }

        var pendingLongName: String? = null
        var pendingLongLink: String? = null
        var paxPath: String? = null
        var paxLinkPath: String? = null
        var paxSize: Long? = null

        try {
            GZIPInputStream(counting, 131072).use { tar ->
                while (true) {
                    val readHeader = readFully(tar, header, 0, 512)
                    if (readHeader == 0) break
                    if (readHeader < 512) {
                        throw IOException("Truncated tar header")
                    }
                    if (isAllZero(header)) break

                    val typeFlag = header[156].toInt().toChar()
                    val rawName = readTarString(header, 0, 100)
                    val prefix = readTarString(header, 345, 155)
                    val baseName = if (prefix.isNotEmpty()) "$prefix/$rawName" else rawName
                    val rawLink = readTarString(header, 157, 100)
                    val mode = parseOctal(header, 100, 8).toInt()
                    val rawSize = parseOctal(header, 124, 12)

                    when (typeFlag) {
                        'L' -> {
                            metaHeaderCount++
                            if (metaHeaderCount > maxMetaHeaders) {
                                throw IOException("Tar archive exceeds max metadata header limit ($maxMetaHeaders)")
                            }
                            pendingLongName = readPayloadString(tar, rawSize)
                            skipPadding(tar, rawSize, ioBuf)
                            continue
                        }
                        'K' -> {
                            metaHeaderCount++
                            if (metaHeaderCount > maxMetaHeaders) {
                                throw IOException("Tar archive exceeds max metadata header limit ($maxMetaHeaders)")
                            }
                            pendingLongLink = readPayloadString(tar, rawSize)
                            skipPadding(tar, rawSize, ioBuf)
                            continue
                        }
                        'x', 'g' -> {
                            metaHeaderCount++
                            if (metaHeaderCount > maxMetaHeaders) {
                                throw IOException("Tar archive exceeds max metadata header limit ($maxMetaHeaders)")
                            }
                            val pax = parsePaxHeaders(readPayloadBytes(tar, rawSize))
                            skipPadding(tar, rawSize, ioBuf)
                            if (typeFlag == 'x') {
                                pax["path"]?.let { paxPath = it }
                                pax["linkpath"]?.let { paxLinkPath = it }
                                pax["size"]?.let { rawPaxSize ->
                                    val parsed = rawPaxSize.toLongOrNull()
                                        ?: throw IOException("Invalid PAX size header: $rawPaxSize")
                                    if (parsed < 0L) {
                                        throw IOException("Negative PAX entry size: $parsed")
                                    }
                                    paxSize = parsed
                                }
                            }
                            continue
                        }
                    }

                    entryCount++
                    if (entryCount > maxEntries) {
                        throw IOException("Tar archive exceeds max entry limit ($maxEntries)")
                    }

                    val size = paxSize ?: rawSize
                    if (size < 0L) {
                        throw IOException("Invalid negative tar entry size: $size")
                    }

                    val effectiveName = sanitizeRelativePath(paxPath ?: pendingLongName ?: baseName)
                    val effectiveLink = paxLinkPath ?: pendingLongLink ?: rawLink

                    pendingLongName = null
                    pendingLongLink = null
                    paxPath = null
                    paxLinkPath = null
                    paxSize = null

                    if (effectiveName == null) {
                        if (size > 0L) {
                            accountUncompressedBytes(size)
                            skipFully(tar, size, ioBuf)
                        }
                        skipPadding(tar, size, ioBuf)
                        continue
                    }

                    val targetFile = File(canonicalRoot, effectiveName)
                    fun verifyParentContained(file: File, requireDirExists: Boolean = false) {
                        val parent = file.parentFile ?: return
                        ensureContainedDirectory(
                            dir = parent,
                            createIfMissing = requireDirExists,
                            escapeMessage = "Tar entry parent escapes destination: $effectiveName"
                        )
                    }
                    verifyParentContained(targetFile)

                    when (typeFlag) {
                        '5' -> {
                            ensureContainedDirectory(
                                dir = targetFile,
                                createIfMissing = true,
                                escapeMessage = "Tar directory escapes destination: $effectiveName"
                            )
                            if (!freshDir || (mode and 0xE00) != 0) {
                                runCatching { Os.chmod(targetFile.absolutePath, (mode and 0xFFF) or 0x1C0) }
                            }
                            if (size > 0L) {
                                accountUncompressedBytes(size)
                                skipFully(tar, size, ioBuf)
                            }
                        }
                        '2' -> {
                            verifyParentContained(targetFile, requireDirExists = true)
                            val existedBefore = if (createdThisRun != null) existsNoFollow(targetFile) else false
                            removeEntry(targetFile)
                            runCatching {
                                Os.symlink(effectiveLink, targetFile.absolutePath)
                            }.getOrElse {
                                Files.createSymbolicLink(targetFile.toPath(), Paths.get(effectiveLink))
                            }
                            recordCreatedIfNew(targetFile, existedBefore)
                            val symPath = targetFile.path
                            createdSymlinks.add(symPath)
                            val symParentCanon = targetFile.parentFile?.canonicalFile
                            val symCanonPath = if (symParentCanon != null) File(symParentCanon, targetFile.name).path else null
                            if (symCanonPath != null) {
                                createdSymlinks.add(symCanonPath)
                            }
                            // Invalidate only cached parent paths equal to or descending from the new symlink
                            // instead of clearing the entire verifiedParents map on every leaf symlink!
                            invalidateDirCache(symPath, symCanonPath)
                            if (size > 0L) {
                                accountUncompressedBytes(size)
                                skipFully(tar, size, ioBuf)
                            }
                        }
                        '1' -> {
                            val linkRel = sanitizeRelativePath(effectiveLink)
                            if (linkRel != null) {
                                val linkTarget = File(canonicalRoot, linkRel)
                                verifyParentContained(targetFile, requireDirExists = true)
                                if (isSymbolicLinkNoFollow(targetFile) && !createdSymlinks.contains(targetFile.path)) {
                                    throw IOException(
                                        "Refusing to overwrite pre-existing symbolic link with hardlink: $effectiveName"
                                    )
                                }
                                val existedBefore = if (createdThisRun != null) existsNoFollow(targetFile) else false
                                if (createdDirs.contains(targetFile.path)) {
                                    val parentCanon = targetFile.parentFile?.canonicalFile
                                    invalidateDirCache(
                                        targetFile.path,
                                        parentCanon?.let { File(it, targetFile.name).path }
                                    )
                                }
                                removeEntry(targetFile)
                                if (Files.exists(linkTarget.toPath(), LinkOption.NOFOLLOW_LINKS)) {
                                    val srcIsRegular = isRegularFileNoFollow(linkTarget)
                                    val srcCanon = linkTarget.canonicalFile
                                    if (srcIsRegular && isWithinRoot(srcCanon)) {
                                        linkOrCopy(
                                            src = linkTarget,
                                            dst = targetFile,
                                            canonicalRoot = canonicalRoot,
                                            ioBuf = ioBuf,
                                            allowHardlinks = allowHardlinks,
                                            maxSingleFileBytes = maxSingleFileBytes,
                                            accountBytes = ::accountUncompressedBytes
                                        )
                                        recordCreatedIfNew(targetFile, existedBefore)
                                        recordHardlink(linkTarget)
                                        recordHardlink(targetFile)
                                    }
                                } else {
                                    if (deferredHardlinks.size >= MAX_DEFERRED_HARDLINKS) {
                                        throw IOException(
                                            "Too many deferred hardlinks in tar archive (limit: $MAX_DEFERRED_HARDLINKS)"
                                        )
                                    }
                                    deferredHardlinks.add(linkTarget to targetFile)
                                }
                            }
                            if (size > 0L) {
                                accountUncompressedBytes(size)
                                skipFully(tar, size, ioBuf)
                            }
                        }
                        '0', '\u0000' -> {
                            if (size > maxSingleFileBytes) {
                                throw IOException(
                                    "Tar entry '$effectiveName' exceeds max single file size ($size > $maxSingleFileBytes)"
                                )
                            }
                            if (size > maxUncompressedBytes - totalUncompressedBytes) {
                                throw IOException(
                                    "Tar archive exceeds max uncompressed size limit ($maxUncompressedBytes bytes)"
                                )
                            }
                            verifyParentContained(targetFile, requireDirExists = true)
                            // Never overwrite a pre-existing symlink with a regular file.
                            val targetIsSymlink = isSymbolicLinkNoFollow(targetFile)
                            if (targetIsSymlink && !createdSymlinks.contains(targetFile.path)) {
                                throw IOException(
                                    "Refusing to overwrite pre-existing symbolic link with regular file: $effectiveName"
                                )
                            }
                            val existedBefore = if (createdThisRun != null) existsNoFollow(targetFile) else false
                            // On fresh empty target dirs, skip ~60k Os.lstat ENOENT throws ONLY when
                            // the parent is a verified real (non-symlink-aliased) directory AND no
                            // symlink, hardlink, or directory was previously created at this path.
                            val parentHasSymlinkAlias = targetFile.parentFile?.let { !verifiedParents.contains(it.path) } ?: false
                            val mayCollideWithSymlink = createdSymlinks.isNotEmpty() &&
                                (parentHasSymlinkAlias || createdSymlinks.contains(targetFile.path))
                            val mayCollideWithHardlink = createdHardlinks.contains(targetFile.path) ||
                                (parentHasSymlinkAlias && createdHardlinks.isNotEmpty())
                            val mayCollideWithDir = !freshDir || createdDirs.contains(targetFile.path)
                            if (mayCollideWithHardlink) {
                                removeEntry(targetFile)
                                createdHardlinks.remove(targetFile.path)
                                targetFile.parentFile?.canonicalFile?.let {
                                    createdHardlinks.remove(File(it, targetFile.name).path)
                                }
                            } else if (targetIsSymlink || !freshDir || mayCollideWithSymlink ||
                                (mayCollideWithDir && isDirectoryNoFollow(targetFile))
                            ) {
                                if (existsNoFollow(targetFile)) {
                                    if (isDirectoryNoFollow(targetFile) || createdDirs.contains(targetFile.path)) {
                                        val parentCanon = targetFile.parentFile?.canonicalFile
                                        invalidateDirCache(
                                            targetFile.path,
                                            parentCanon?.let { File(it, targetFile.name).path }
                                        )
                                    }
                                    removeEntry(targetFile)
                                }
                            }
                            val safeMode = (mode and 0x1FF) or 0x180 // ensure owner rw
                            openRegularFileNoFollowForWrite(targetFile, canonicalRoot, safeMode).use { fos ->
                                recordCreatedIfNew(targetFile, existedBefore)
                                var remaining = size
                                var writtenForFile = 0L
                                while (remaining > 0) {
                                    val want = minOf(remaining, ioBuf.size.toLong()).toInt()
                                    val n = tar.read(ioBuf, 0, want)
                                    if (n <= 0) {
                                        throw IOException(
                                            "Unexpected EOF while extracting $effectiveName ($remaining bytes remaining)"
                                        )
                                    }
                                    writtenForFile += n
                                    if (writtenForFile > maxSingleFileBytes) {
                                        throw IOException(
                                            "Tar entry '$effectiveName' exceeds max single file size ($writtenForFile > $maxSingleFileBytes)"
                                        )
                                    }
                                    accountUncompressedBytes(n.toLong())
                                    fos.write(ioBuf, 0, n)
                                    remaining -= n
                                }
                            }
                            // On a fresh single-UID Android extraction, skip ~55k redundant chmod syscalls
                            // for ordinary non-executable regular files (already owner rw from O_CREAT).
                            if (!freshDir || (safeMode and 0x49) != 0 || (mode and 0xE00) != 0) {
                                runCatching { Os.chmod(targetFile.absolutePath, safeMode) }
                            }
                        }
                        else -> {
                            // Skip char/block devices, fifos, PAX/Apple metadata headers cleanly
                            if (size > 0L) {
                                accountUncompressedBytes(size)
                                skipFully(tar, size, ioBuf)
                            }
                        }
                    }
                    skipPadding(tar, size, ioBuf)
                }
                // Drain remaining tar stream through GZIPInputStream with a strict cap so GZIP trailer
                // CRC32/ISIZE is verified while blocking trailing Gzip bombs.
                var trailingDrained = 0L
                while (true) {
                    val want = minOf(ioBuf.size.toLong(), (maxTrailingDrainBytes - trailingDrained) + 1L)
                        .coerceAtLeast(1L)
                        .toInt()
                    val n = tar.read(ioBuf, 0, want)
                    if (n <= 0) break
                    trailingDrained += n
                    if (trailingDrained > maxTrailingDrainBytes) {
                        throw IOException(
                            "Trailing tar/gzip stream exceeds max drain limit ($maxTrailingDrainBytes bytes)"
                        )
                    }
                }
                var trailingCompressedDrained = 0L
                while (true) {
                    val want = minOf(ioBuf.size.toLong(), (maxTrailingDrainBytes - trailingCompressedDrained) + 1L)
                        .coerceAtLeast(1L)
                        .toInt()
                    val n = counting.read(ioBuf, 0, want)
                    if (n <= 0) break
                    trailingCompressedDrained += n
                    if (trailingCompressedDrained > maxTrailingDrainBytes) {
                        throw IOException(
                            "Trailing compressed stream exceeds max drain limit ($maxTrailingDrainBytes bytes)"
                        )
                    }
                }
            }

            for ((src, dst) in deferredHardlinks) {
                if (!Files.exists(src.toPath(), LinkOption.NOFOLLOW_LINKS)) continue
                if (!isRegularFileNoFollow(src)) continue
                val srcCanon = src.canonicalFile
                if (!isWithinRoot(srcCanon)) continue

                val dstParent = dst.parentFile
                if (dstParent != null) {
                    ensureContainedDirectory(
                        dir = dstParent,
                        createIfMissing = true,
                        escapeMessage = "Deferred tar hardlink parent escapes destination: ${dst.path}"
                    )
                }
                val dstParentCanon = dstParent?.canonicalFile
                if (dstParentCanon != null && !isWithinRoot(dstParentCanon)) {
                    throw IOException("Deferred tar hardlink parent escapes destination: ${dst.path}")
                }
                if (isSymbolicLinkNoFollow(dst) && !createdSymlinks.contains(dst.path)) {
                    throw IOException("Refusing to overwrite pre-existing symbolic link with deferred hardlink: ${dst.path}")
                }
                val existedBefore = if (createdThisRun != null) existsNoFollow(dst) else false
                removeEntry(dst)
                linkOrCopy(
                    src = src,
                    dst = dst,
                    canonicalRoot = canonicalRoot,
                    ioBuf = ioBuf,
                    allowHardlinks = allowHardlinks,
                    maxSingleFileBytes = maxSingleFileBytes,
                    accountBytes = ::accountUncompressedBytes
                )
                recordCreatedIfNew(dst, existedBefore)
                recordHardlink(src)
                recordHardlink(dst)
            }

            onProgress?.invoke(counting.bytesRead, totalCompressedBytes)

            if (expectedSha256.isNotBlank() && digest != null) {
                val got = digest.digest().joinToString("") { "%02x".format(it) }
                if (!got.equals(expectedSha256, ignoreCase = true)) {
                    throw IOException("SHA-256 mismatch: expected=$expectedSha256 got=$got")
                }
            }
        } catch (t: Throwable) {
            // Never leave partial/corrupted files behind on quota breach, SHA mismatch, ENOSPC, or IO failure!
            if (freshDir) {
                runCatching { deleteTreeNoFollow(destDir) }
            } else if (createdThisRun != null) {
                for (i in createdThisRun.size - 1 downTo 0) {
                    runCatching { deleteTreeNoFollow(createdThisRun[i]) }
                }
            }
            throw t
        }
    }

    /**
     * Merges a fully verified staged overlay directory into `canonicalDest` without following
     * symlinks. Pre-validates all destination paths before moving any entry so symlink or
     * file-vs-directory conflicts leave `canonicalDest` completely untouched.
     */
    internal fun mergeStagedDirectoryNoFollow(stageDir: File, destDir: File) {
        val canonicalStage = stageDir.canonicalFile
        val canonicalDest = destDir.canonicalFile
        val destPrefix = canonicalDest.path + File.separator

        fun isWithinDest(canon: File): Boolean =
            canon.path == canonicalDest.path || canon.path.startsWith(destPrefix)

        fun validateTree(stageNode: File, destNode: File, relPath: String) {
            val children = stageNode.listFiles() ?: return
            for (child in children) {
                val name = child.name
                val childRel = if (relPath.isEmpty()) name else "$relPath/$name"
                val destChild = File(destNode, name)
                when {
                    isDirectoryNoFollow(child) -> {
                        if (isSymbolicLinkNoFollow(destChild)) {
                            throw IOException(
                                "Refusing to merge overlay directory through pre-existing symbolic link: $childRel"
                            )
                        }
                        if (existsNoFollow(destChild)) {
                            if (!isDirectoryNoFollow(destChild)) {
                                throw IOException(
                                    "Refusing to merge overlay directory over existing non-directory: $childRel"
                                )
                            }
                            if (!isWithinDest(destChild.canonicalFile)) {
                                throw IOException("Overlay destination directory escapes root: $childRel")
                            }
                            validateTree(child, destChild, childRel)
                        }
                    }
                    isRegularFileNoFollow(child) -> {
                        if (isSymbolicLinkNoFollow(destChild)) {
                            throw IOException(
                                "Refusing to overwrite pre-existing symbolic link with regular file: $childRel"
                            )
                        }
                    }
                    isSymbolicLinkNoFollow(child) -> {
                        // Safe to replace destination entry with staged symlink without following.
                    }
                    else -> {
                        throw IOException("Unsupported file type in staged overlay: $childRel")
                    }
                }
            }
        }

        fun applyTree(stageNode: File, destNode: File, relPath: String) {
            val children = stageNode.listFiles() ?: return
            for (child in children) {
                val name = child.name
                val childRel = if (relPath.isEmpty()) name else "$relPath/$name"
                val destChild = File(destNode, name)
                when {
                    isDirectoryNoFollow(child) -> {
                        if (!existsNoFollow(destChild)) {
                            if (!tryMoveEntryNoFollow(child, destChild)) {
                                if (!destChild.mkdir() && !isDirectoryNoFollow(destChild)) {
                                    throw IOException("Failed to create overlay directory: $childRel")
                                }
                                if (isSymbolicLinkNoFollow(destChild) || !isDirectoryNoFollow(destChild)) {
                                    throw IOException("Overlay target is not a real directory: $childRel")
                                }
                                applyTree(child, destChild, childRel)
                                val st = lstatOrNull(child).second
                                if (st != null) {
                                    runCatching { Os.chmod(destChild.absolutePath, (st.st_mode and 0xFFF) or 0x1C0) }
                                }
                            }
                        } else {
                            if (isSymbolicLinkNoFollow(destChild) || !isDirectoryNoFollow(destChild)) {
                                throw IOException("Overlay destination directory conflict: $childRel")
                            }
                            applyTree(child, destChild, childRel)
                            val st = lstatOrNull(child).second
                            if (st != null) {
                                runCatching { Os.chmod(destChild.absolutePath, (st.st_mode and 0xFFF) or 0x1C0) }
                            }
                        }
                    }
                    isRegularFileNoFollow(child) -> {
                        if (isSymbolicLinkNoFollow(destChild)) {
                            throw IOException(
                                "Refusing to overwrite pre-existing symbolic link with regular file: $childRel"
                            )
                        }
                        if (existsNoFollow(destChild)) {
                            deleteTreeNoFollow(destChild)
                        }
                        if (!tryMoveEntryNoFollow(child, destChild)) {
                            throw IOException("Failed to move staged file into destination: $childRel")
                        }
                    }
                    isSymbolicLinkNoFollow(child) -> {
                        if (existsNoFollow(destChild)) {
                            deleteTreeNoFollow(destChild)
                        }
                        if (!tryMoveEntryNoFollow(child, destChild)) {
                            throw IOException("Failed to move staged symlink into destination: $childRel")
                        }
                    }
                    else -> {
                        throw IOException("Unsupported file type in staged overlay: $childRel")
                    }
                }
            }
        }

        validateTree(canonicalStage, canonicalDest, "")
        applyTree(canonicalStage, canonicalDest, "")
    }

    private fun tryMoveEntryNoFollow(src: File, dst: File): Boolean {
        val osRenamed = try {
            Os.rename(src.absolutePath, dst.absolutePath)
            true
        } catch (_: Throwable) {
            false
        }
        if (osRenamed) return true
        val nioMoved = runCatching {
            Files.move(src.toPath(), dst.toPath(), StandardCopyOption.REPLACE_EXISTING)
            true
        }.getOrDefault(false)
        if (nioMoved) return true
        return src.renameTo(dst)
    }

    /**
     * Symlink-safe recursive delete using `Os.lstat()` + `Os.remove()` so removing
     * Linux rootfs trees never follows symlinks outside the container directory.
     */
    fun deleteTreeNoFollow(target: File) {
        val st = runCatching { Os.lstat(target.absolutePath) }.getOrNull()
        if (st == null) {
            val path = target.toPath()
            if (!Files.exists(path, LinkOption.NOFOLLOW_LINKS)) return
            if (!Files.isSymbolicLink(path) && Files.isDirectory(path, LinkOption.NOFOLLOW_LINKS)) {
                target.listFiles()?.forEach { deleteTreeNoFollow(it) }
            }
            runCatching { Files.deleteIfExists(path) }.onFailure {
                runCatching { target.delete() }
            }
            return
        }
        val isDir = OsConstants.S_ISDIR(st.st_mode)
        if (isDir) {
            if ((st.st_mode and 0x1C0) != 0x1C0) {
                runCatching { Os.chmod(target.absolutePath, (st.st_mode and 0xFFF) or 0x1C0) }
            }
            val children = target.listFiles()
            if (children != null) {
                for (child in children) {
                    deleteTreeNoFollow(child)
                }
            }
        }
        runCatching { Os.remove(target.absolutePath) }.onFailure {
            runCatching { target.delete() }
        }
    }

    private fun lstatOrNull(file: File): Pair<Boolean, StructStat?> {
        return try {
            true to Os.lstat(file.absolutePath)
        } catch (e: ErrnoException) {
            if (e.errno == OsConstants.ENOENT || e.errno == OsConstants.ENOTDIR) {
                true to null
            } else {
                false to null
            }
        } catch (_: Throwable) {
            false to null
        }
    }

    private fun existsNoFollow(file: File): Boolean {
        val (handled, st) = lstatOrNull(file)
        if (handled) return st != null
        return runCatching {
            Files.exists(file.toPath(), LinkOption.NOFOLLOW_LINKS)
        }.getOrDefault(false)
    }

    private fun isSymbolicLinkNoFollow(file: File): Boolean {
        val (handled, st) = lstatOrNull(file)
        if (handled) return st != null && OsConstants.S_ISLNK(st.st_mode)
        return runCatching {
            Files.isSymbolicLink(file.toPath())
        }.getOrDefault(false)
    }

    private fun isDirectoryNoFollow(file: File): Boolean {
        val (handled, st) = lstatOrNull(file)
        if (handled) return st != null && OsConstants.S_ISDIR(st.st_mode)
        return runCatching {
            Files.isDirectory(file.toPath(), LinkOption.NOFOLLOW_LINKS)
        }.getOrDefault(false)
    }

    private fun isRegularFileNoFollow(file: File): Boolean {
        val (handled, st) = lstatOrNull(file)
        if (handled) return st != null && OsConstants.S_ISREG(st.st_mode)
        return runCatching {
            Files.isRegularFile(file.toPath(), LinkOption.NOFOLLOW_LINKS)
        }.getOrDefault(false)
    }

    private fun openRegularFileNoFollowForWrite(
        file: File,
        canonicalRoot: File,
        mode: Int
    ): OutputStream {
        val rootPrefix = canonicalRoot.path + File.separator
        fun isWithinRoot(canon: File): Boolean =
            canon.path == canonicalRoot.path || canon.path.startsWith(rootPrefix)

        val targetPath = file.toPath()
        if (isSymbolicLinkNoFollow(file)) {
            throw IOException("Refusing to write regular file through symbolic link: ${file.path}")
        }
        val parentCanon = file.parentFile?.canonicalFile
            ?: throw IOException("Tar file parent is missing: ${file.path}")
        if (!isWithinRoot(parentCanon) || !isWithinRoot(File(parentCanon, file.name))) {
            throw IOException("Tar file target escapes destination: ${file.path}")
        }

        val flags = try {
            OsConstants.O_WRONLY or OsConstants.O_CREAT or OsConstants.O_TRUNC or OsConstants.O_NOFOLLOW
        } catch (_: Throwable) {
            null
        }
        if (flags != null) {
            var fd: FileDescriptor? = null
            var useJvmFallback = false
            try {
                fd = Os.open(file.absolutePath, flags, mode)
            } catch (e: ErrnoException) {
                throw IOException("Refusing unsafe regular file open (${file.path}): ${e.message}", e)
            } catch (_: Throwable) {
                useJvmFallback = true
            }
            if (!useJvmFallback) {
                if (fd == null || !fd.valid()) {
                    useJvmFallback = true
                } else {
                    try {
                        val rawFos = FileOutputStream(fd)
                        return object : FilterOutputStream(rawFos) {
                            private var closed = false
                            override fun write(b: ByteArray, off: Int, len: Int) {
                                out.write(b, off, len)
                            }

                            override fun close() {
                                if (closed) return
                                closed = true
                                var firstErr: Throwable? = null
                                try {
                                    out.close()
                                } catch (t: Throwable) {
                                    firstErr = t
                                }
                                try {
                                    Os.close(fd)
                                } catch (t: Throwable) {
                                    if (firstErr == null) firstErr = t
                                }
                                if (firstErr != null) throw firstErr
                            }
                        }
                    } catch (t: Throwable) {
                        runCatching { Os.close(fd) }
                        throw t
                    }
                }
            }
        }

        // JVM fallback: double-check symlink + canonical containment before and after opening.
        if (Files.isSymbolicLink(targetPath)) {
            throw IOException("Refusing to write regular file through symbolic link: ${file.path}")
        }
        if (Files.exists(targetPath, LinkOption.NOFOLLOW_LINKS) &&
            !Files.isRegularFile(targetPath, LinkOption.NOFOLLOW_LINKS)
        ) {
            throw IOException("Tar file target is not a regular file: ${file.path}")
        }
        val stream = try {
            Files.newOutputStream(
                targetPath,
                StandardOpenOption.WRITE,
                StandardOpenOption.CREATE,
                StandardOpenOption.TRUNCATE_EXISTING,
                LinkOption.NOFOLLOW_LINKS
            )
        } catch (_: UnsupportedOperationException) {
            if (Files.isSymbolicLink(targetPath)) {
                throw IOException("Refusing to write regular file through symbolic link: ${file.path}")
            }
            FileOutputStream(file)
        }
        val postValid = try {
            !Files.isSymbolicLink(targetPath) &&
                Files.isRegularFile(targetPath, LinkOption.NOFOLLOW_LINKS) &&
                isWithinRoot(file.canonicalFile)
        } catch (_: Throwable) {
            false
        }
        if (!postValid) {
            runCatching { stream.close() }
            throw IOException("Post-open verification failed for regular file: ${file.path}")
        }
        return stream
    }

    private fun openRegularFileNoFollowForRead(
        file: File,
        canonicalRoot: File
    ): InputStream {
        val rootPrefix = canonicalRoot.path + File.separator
        fun isWithinRoot(canon: File): Boolean =
            canon.path == canonicalRoot.path || canon.path.startsWith(rootPrefix)

        val targetPath = file.toPath()
        if (isSymbolicLinkNoFollow(file) || !isRegularFileNoFollow(file)) {
            throw IOException("Refusing to read non-regular file or symbolic link: ${file.path}")
        }
        if (!isWithinRoot(file.canonicalFile)) {
            throw IOException("Source file escapes destination: ${file.path}")
        }

        val flags = try {
            OsConstants.O_RDONLY or OsConstants.O_NOFOLLOW
        } catch (_: Throwable) {
            null
        }
        if (flags != null) {
            var fd: FileDescriptor? = null
            var useJvmFallback = false
            try {
                fd = Os.open(file.absolutePath, flags, 0)
            } catch (e: ErrnoException) {
                throw IOException("Refusing unsafe regular file read (${file.path}): ${e.message}", e)
            } catch (_: Throwable) {
                useJvmFallback = true
            }
            if (!useJvmFallback) {
                if (fd == null || !fd.valid()) {
                    useJvmFallback = true
                } else {
                    try {
                        val rawFis = FileInputStream(fd)
                        return object : FilterInputStream(rawFis) {
                            private var closed = false
                            override fun close() {
                                if (closed) return
                                closed = true
                                var firstErr: Throwable? = null
                                try {
                                    super.close()
                                } catch (t: Throwable) {
                                    firstErr = t
                                }
                                try {
                                    Os.close(fd)
                                } catch (t: Throwable) {
                                    if (firstErr == null) firstErr = t
                                }
                                if (firstErr != null) throw firstErr
                            }
                        }
                    } catch (t: Throwable) {
                        runCatching { Os.close(fd) }
                        throw t
                    }
                }
            }
        }

        val stream = try {
            Files.newInputStream(targetPath, StandardOpenOption.READ, LinkOption.NOFOLLOW_LINKS)
        } catch (_: UnsupportedOperationException) {
            if (Files.isSymbolicLink(targetPath)) {
                throw IOException("Refusing to read symbolic link: ${file.path}")
            }
            FileInputStream(file)
        }
        val postValid = try {
            !Files.isSymbolicLink(targetPath) &&
                Files.isRegularFile(targetPath, LinkOption.NOFOLLOW_LINKS) &&
                isWithinRoot(file.canonicalFile)
        } catch (_: Throwable) {
            false
        }
        if (!postValid) {
            runCatching { stream.close() }
            throw IOException("Post-open read verification failed for file: ${file.path}")
        }
        return stream
    }

    private fun linkOrCopy(
        src: File,
        dst: File,
        canonicalRoot: File,
        ioBuf: ByteArray,
        allowHardlinks: Boolean,
        maxSingleFileBytes: Long,
        accountBytes: (Long) -> Unit
    ) {
        val linked = if (allowHardlinks) {
            runCatching {
                Os.link(src.absolutePath, dst.absolutePath)
                true
            }.recoverCatching {
                Files.createLink(dst.toPath(), src.toPath())
                true
            }.getOrDefault(false)
        } else {
            false
        }
        if (!linked) {
            if (!isRegularFileNoFollow(src)) {
                throw IOException("Hardlink fallback copy source is not a regular file: ${src.path}")
            }
            val srcSize = src.length()
            if (srcSize > maxSingleFileBytes) {
                throw IOException(
                    "Hardlink fallback copy exceeds max single file size ($srcSize > $maxSingleFileBytes): ${dst.name}"
                )
            }
            val st = lstatOrNull(src).second
            val safeMode = ((st?.st_mode ?: 0x1A4) and 0x1FF) or 0x180
            var copiedForFile = 0L
            try {
                openRegularFileNoFollowForRead(src, canonicalRoot).use { ins ->
                    openRegularFileNoFollowForWrite(dst, canonicalRoot, safeMode).use { out ->
                        while (true) {
                            val n = ins.read(ioBuf)
                            if (n <= 0) break
                            copiedForFile += n
                            if (copiedForFile > maxSingleFileBytes) {
                                throw IOException(
                                    "Hardlink fallback copy exceeds max single file size ($copiedForFile > $maxSingleFileBytes): ${dst.name}"
                                )
                            }
                            accountBytes(n.toLong())
                            out.write(ioBuf, 0, n)
                        }
                    }
                }
            } catch (t: Throwable) {
                runCatching { removeEntry(dst) }
                throw t
            }
            runCatching { Os.chmod(dst.absolutePath, safeMode) }
        }
    }

    private fun removeEntry(file: File) {
        deleteTreeNoFollow(file)
    }

    internal fun sanitizeRelativePath(raw: String): String? {
        if (raw.indexOf('\u0000') >= 0) return null
        if (raw.indexOf('\\') >= 0) return null
        var s = raw
        while (s.startsWith("./")) s = s.substring(2)
        while (s.startsWith("/")) s = s.substring(1)
        if (s.isEmpty() || s == ".") return null
        val parts = s.split('/').filter { it.isNotEmpty() && it != "." }
        if (parts.isEmpty() || parts.any { it == ".." }) return null
        return parts.joinToString("/")
    }

    internal fun parsePaxHeaders(bytes: ByteArray): Map<String, String> {
        val map = HashMap<String, String>()
        var idx = 0
        while (idx < bytes.size) {
            var sp = idx
            while (sp < bytes.size && bytes[sp] != ' '.code.toByte()) sp++
            if (sp >= bytes.size) break
            val recLen = String(bytes, idx, sp - idx, Charsets.UTF_8).toIntOrNull() ?: break
            val bodyLen = (idx + recLen) - (sp + 1)
            if (recLen <= 0 || bodyLen <= 0 || idx + recLen > bytes.size) break
            val body = String(bytes, sp + 1, bodyLen, Charsets.UTF_8).trimEnd('\n')
            val eq = body.indexOf('=')
            if (eq > 0) {
                map[body.substring(0, eq)] = body.substring(eq + 1)
            }
            idx += recLen
        }
        return map
    }

    private const val MAX_METADATA_PAYLOAD_BYTES = 1024L * 1024L // 1 MiB safety cap for PAX/GNU headers
    internal const val MAX_DEFERRED_HARDLINKS = 4096

    internal fun readPayloadBytes(ins: InputStream, size: Long): ByteArray {
        if (size < 0 || size > MAX_METADATA_PAYLOAD_BYTES) {
            throw IOException("Tar metadata payload size out of bounds: $size")
        }
        val out = ByteArrayOutputStream(size.toInt().coerceIn(0, 65536))
        val buf = ByteArray(4096)
        var rem = size
        while (rem > 0) {
            val n = ins.read(buf, 0, minOf(rem, buf.size.toLong()).toInt())
            if (n <= 0) {
                throw IOException("Unexpected EOF while reading tar metadata payload ($rem bytes remaining)")
            }
            out.write(buf, 0, n)
            rem -= n
        }
        return out.toByteArray()
    }

    private fun readPayloadString(ins: InputStream, size: Long): String {
        val raw = readPayloadBytes(ins, size)
        var len = raw.size
        while (len > 0 && raw[len - 1].toInt() == 0) len--
        return String(raw, 0, len, Charsets.UTF_8)
    }

    private fun readTarString(buf: ByteArray, off: Int, len: Int): String {
        var end = off
        val max = off + len
        while (end < max && buf[end].toInt() != 0) end++
        return String(buf, off, end - off, Charsets.UTF_8)
    }

    internal fun parseOctal(buf: ByteArray, off: Int, len: Int): Long {
        if (len <= 0) return 0L
        if (off < 0 || off + len > buf.size) {
            throw IOException("Tar header field out of bounds (off=$off, len=$len, size=${buf.size})")
        }
        // Handle GNU base-256 binary size encoding (reject negative 0xFF two's complement sizes)
        if ((buf[off].toInt() and 0x80) != 0) {
            val lead = buf[off].toInt() and 0xFF
            if (lead != 0x80) {
                throw IOException("Unsupported or negative base-256 tar header value (0x${lead.toString(16)})")
            }
            var v = 0L
            for (i in 1 until len) {
                if (v > (Long.MAX_VALUE ushr 8)) {
                    throw IOException("Base-256 tar header value overflow")
                }
                v = (v shl 8) or (buf[off + i].toLong() and 0xFF)
            }
            if (v < 0L) {
                throw IOException("Negative base-256 tar header value")
            }
            return v
        }
        var result = 0L
        val max = off + len
        var i = off
        while (i < max && buf[i] == ' '.code.toByte()) i++
        if (i < max && buf[i].toInt() == 0) {
            return 0L
        }
        while (i < max && buf[i] in '0'.code.toByte()..'7'.code.toByte()) {
            val digit = (buf[i] - '0'.code.toByte()).toLong()
            if (result > (Long.MAX_VALUE - digit) ushr 3) {
                throw IOException("Octal tar header value overflow")
            }
            result = (result shl 3) + digit
            i++
        }
        while (i < max) {
            val b = buf[i]
            if (b.toInt() == 0) break
            if (b == ' '.code.toByte()) {
                i++
                continue
            }
            throw IOException(
                "Invalid octal character in tar header: 0x${(b.toInt() and 0xFF).toString(16)}"
            )
        }
        return result
    }

    private fun readFully(ins: InputStream, buf: ByteArray, off: Int, len: Int): Int {
        var total = 0
        while (total < len) {
            val n = ins.read(buf, off + total, len - total)
            if (n <= 0) break
            total += n
        }
        return total
    }

    internal fun skipFully(ins: InputStream, count: Long, scratch: ByteArray? = null) {
        if (count < 0L) {
            throw IOException("Negative skip count in tar archive: $count")
        }
        var rem = count
        val buf = scratch ?: ByteArray(8192)
        while (rem > 0) {
            val n = ins.read(buf, 0, minOf(rem, buf.size.toLong()).toInt())
            if (n <= 0) {
                throw IOException("Unexpected EOF while skipping tar bytes ($rem bytes remaining)")
            }
            rem -= n
        }
    }

    private fun skipPadding(ins: InputStream, size: Long, scratch: ByteArray? = null) {
        val mod = (size % 512L)
        if (mod != 0L) skipFully(ins, 512L - mod, scratch)
    }

    private fun isAllZero(buf: ByteArray): Boolean {
        for (b in buf) if (b.toInt() != 0) return false
        return true
    }
}
