package dev.grassbag.grassbag

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.File
import java.nio.file.Files
import java.nio.file.LinkOption

class RuntimeControllerBackupHardeningR46Test {

    private fun withTempDir(block: (File) -> Unit) {
        val dir = Files.createTempDirectory("grassbag-r46-backup-test-").toFile()
        try {
            block(dir)
        } finally {
            TarGzExtractor.deleteTreeNoFollow(dir)
        }
    }

    @Test
    fun `validateBackupRestorePlan rejects malformed and traversal entries before any disk side effects`() = withTempDir { root ->
        val homeDir = File(root, "home").apply { mkdirs() }
        val dshDir = File(homeDir, ".dsh").apply { mkdirs() }
        val existingFile = File(dshDir, "keep.txt").apply { writeText("original") }
        val aptFile = File(homeDir, ".grassbag/apt-manifest.json")

        val rejectedNames = listOf(
            "",
            "/",
            "/etc/passwd",
            "../outside.txt",
            "home/.dsh",
            "home/.dsh/",
            "home/.dsh/sub/",
            "home/.dsh/../.grassbag/pwned",
            "home/.dsh/a/../../outside.txt",
            "home/.dsh/./config.json",
            "home/.dsh//config.json",
            "home\\.dsh\\config.json",
            "home/.dsh/bad\\name.txt",
            "home/.dsh/nul\u0000file.txt",
            "home/.dsh/newline\nfile.txt",
            "home/.dsh/tab\tfile.txt",
            "home/.dsh/del\u007Ffile.txt",
        )

        for (badName in rejectedNames) {
            val entries = linkedMapOf(
                "home/.dsh/valid.txt" to "ok".toByteArray(),
                badName to "evil".toByteArray(),
            )
            try {
                RuntimeController.validateBackupRestorePlan(
                    entries = entries,
                    homeDir = homeDir,
                    aptFile = aptFile,
                )
                fail("Expected SecurityException for archive entry: '$badName'")
            } catch (_: SecurityException) {
                // expected
            }
        }

        // Pre-validation failure must leave existing .dsh completely untouched.
        assertTrue(existingFile.exists())
        assertEquals("original", existingFile.readText())
    }

    @Test
    fun `validateBackupRestorePlan rejects file and directory path conflicts inside home dsh`() = withTempDir { root ->
        val homeDir = File(root, "home").apply { mkdirs() }
        val aptFile = File(homeDir, ".grassbag/apt-manifest.json")

        val conflict1 = linkedMapOf(
            "home/.dsh/conflict" to "file".toByteArray(),
            "home/.dsh/conflict/child.txt" to "child".toByteArray(),
        )
        try {
            RuntimeController.validateBackupRestorePlan(conflict1, homeDir, aptFile)
            fail("Expected SecurityException for file-before-dir conflict")
        } catch (_: SecurityException) {
            // expected
        }

        val conflict2 = linkedMapOf(
            "home/.dsh/conflict/child.txt" to "child".toByteArray(),
            "home/.dsh/conflict" to "file".toByteArray(),
        )
        try {
            RuntimeController.validateBackupRestorePlan(conflict2, homeDir, aptFile)
            fail("Expected SecurityException for dir-before-file conflict")
        } catch (_: SecurityException) {
            // expected
        }
    }

    @Test
    fun `validateBackupRestorePlan accepts valid entries and binds targets strictly to allowed roots`() = withTempDir { root ->
        val homeDir = File(root, "home").apply { mkdirs() }
        val aptFile = File(homeDir, ".grassbag/apt-manifest.json")

        val entries = linkedMapOf(
            "runtime-state.json" to """{"useSystemProxy":true}""".toByteArray(),
            "apt-manifest.json" to """{"packages":["curl"]}""".toByteArray(),
            "home/.dsh/config.json" to """{"ok":true}""".toByteArray(),
            "home/.dsh/nested/deep/state.txt" to "hello".toByteArray(),
            "future-metadata.json" to "ignored".toByteArray(),
        )

        val plan = RuntimeController.validateBackupRestorePlan(entries, homeDir, aptFile)
        assertTrue(plan.hasHomeEntries)
        assertEquals(4, plan.entries.size)

        val canonicalHome = homeDir.canonicalFile.toPath().normalize()
        val expectedDshRoot = canonicalHome.resolve(".dsh")
        val expectedAptRoot = canonicalHome.resolve(".grassbag")

        val fileWrites = plan.entries.filterIsInstance<RuntimeController.Companion.BackupRestoreEntry.FileWrite>()
        assertEquals(3, fileWrites.size)

        val aptWrite = fileWrites.first { it.entryName == "apt-manifest.json" }
        assertEquals(expectedAptRoot, aptWrite.allowedRoot.toPath().normalize())
        assertEquals(expectedAptRoot.resolve("apt-manifest.json"), aptWrite.targetFile.toPath().normalize())

        val dshWrites = fileWrites.filter { it.entryName.startsWith("home/.dsh/") }
        assertEquals(2, dshWrites.size)
        for (w in dshWrites) {
            assertEquals(expectedDshRoot, w.allowedRoot.toPath().normalize())
            assertTrue(w.targetFile.toPath().normalize().startsWith(expectedDshRoot))
        }
    }

    @Test
    fun `prepareDshDirForRestore unlinks symlink dshDir without touching external target`() = withTempDir { root ->
        val homeDir = File(root, "home").apply { mkdirs() }
        val externalDir = File(root, "external-secret").apply { mkdirs() }
        val externalFile = File(externalDir, "secret.txt").apply { writeText("do-not-move") }

        val dshDir = File(homeDir, ".dsh")
        val dshPreRestore = File(homeDir, ".dsh.pre-restore-1")
        Files.createSymbolicLink(dshDir.toPath(), externalDir.toPath())

        val moved = RuntimeController.prepareDshDirForRestore(dshDir, dshPreRestore)

        assertFalse("Symlink .dsh must not be renamed to pre-restore backup", moved)
        assertFalse(Files.exists(dshDir.toPath(), LinkOption.NOFOLLOW_LINKS))
        assertFalse(Files.exists(dshPreRestore.toPath(), LinkOption.NOFOLLOW_LINKS))
        assertTrue(externalDir.exists())
        assertEquals("do-not-move", externalFile.readText())
    }

    @Test
    fun `prepareDshDirForRestore unlinks dangling symlink dshDir via NOFOLLOW_LINKS`() = withTempDir { root ->
        val homeDir = File(root, "home").apply { mkdirs() }
        val missingTarget = File(root, "does-not-exist")
        val dshDir = File(homeDir, ".dsh")
        val dshPreRestore = File(homeDir, ".dsh.pre-restore-2")
        Files.createSymbolicLink(dshDir.toPath(), missingTarget.toPath())

        assertFalse("File.exists() returns false for dangling symlinks", dshDir.exists())
        assertTrue(Files.exists(dshDir.toPath(), LinkOption.NOFOLLOW_LINKS))

        val moved = RuntimeController.prepareDshDirForRestore(dshDir, dshPreRestore)

        assertFalse(moved)
        assertFalse(Files.exists(dshDir.toPath(), LinkOption.NOFOLLOW_LINKS))
        assertFalse(Files.exists(dshPreRestore.toPath(), LinkOption.NOFOLLOW_LINKS))
    }

    @Test
    fun `writeBackupEntryAtomically rejects symlink ancestor and symlink targets for home dsh`() = withTempDir { root ->
        val homeDir = File(root, "home").apply { mkdirs() }
        val dshDir = File(homeDir, ".dsh").apply { mkdirs() }
        val externalDir = File(root, "outside").apply { mkdirs() }
        val externalFile = File(externalDir, "victim.txt").apply { writeText("untouched") }

        // 1) Symlink ancestor directory inside .dsh
        val linkedSubDir = File(dshDir, "sub")
        Files.createSymbolicLink(linkedSubDir.toPath(), externalDir.toPath())
        try {
            RuntimeController.writeBackupEntryAtomically(
                allowedRoot = dshDir,
                relativePath = "sub/victim.txt",
                bytes = "pwned".toByteArray(),
                ancestorCheckBase = homeDir,
            )
            fail("Expected SecurityException for symlink ancestor directory")
        } catch (_: SecurityException) {
            // expected
        }
        assertEquals("untouched", externalFile.readText())

        // 2) Live symlink target file inside .dsh
        val realSubDir = File(dshDir, "real").apply { mkdirs() }
        val linkedFile = File(realSubDir, "target.txt")
        Files.createSymbolicLink(linkedFile.toPath(), externalFile.toPath())
        try {
            RuntimeController.writeBackupEntryAtomically(
                allowedRoot = dshDir,
                relativePath = "real/target.txt",
                bytes = "pwned".toByteArray(),
                ancestorCheckBase = homeDir,
            )
            fail("Expected SecurityException for symlink target file")
        } catch (_: SecurityException) {
            // expected
        }
        assertEquals("untouched", externalFile.readText())

        // 3) Dangling symlink target file inside .dsh
        val danglingTarget = File(externalDir, "dangling-created.txt")
        val danglingLink = File(realSubDir, "dangling.txt")
        Files.createSymbolicLink(danglingLink.toPath(), danglingTarget.toPath())
        try {
            RuntimeController.writeBackupEntryAtomically(
                allowedRoot = dshDir,
                relativePath = "real/dangling.txt",
                bytes = "pwned".toByteArray(),
                ancestorCheckBase = homeDir,
            )
            fail("Expected SecurityException for dangling symlink target file")
        } catch (_: SecurityException) {
            // expected
        }
        assertFalse(danglingTarget.exists())

        // Ensure no temporary restore files were left behind.
        val leftoverTmps = realSubDir.listFiles()?.filter { it.name.startsWith(".grassbag-restore-") } ?: emptyList()
        assertTrue("Expected no leftover temp files, found $leftoverTmps", leftoverTmps.isEmpty())
    }

    @Test
    fun `writeBackupEntryAtomically rejects symlink ancestor and symlink target for apt manifest`() = withTempDir { root ->
        val homeDir = File(root, "home").apply { mkdirs() }
        val externalDir = File(root, "outside").apply { mkdirs() }
        val externalApt = File(externalDir, "apt-manifest.json").apply { writeText("external") }

        // 1) .grassbag is a symlink to outside directory
        val grassbagDir = File(homeDir, ".grassbag")
        Files.createSymbolicLink(grassbagDir.toPath(), externalDir.toPath())
        try {
            RuntimeController.writeBackupEntryAtomically(
                allowedRoot = grassbagDir,
                relativePath = "apt-manifest.json",
                bytes = """{"pwn":1}""".toByteArray(),
                ancestorCheckBase = homeDir,
            )
            fail("Expected SecurityException when .grassbag is a symlink")
        } catch (_: SecurityException) {
            // expected
        }
        assertEquals("external", externalApt.readText())

        // Replace .grassbag with a real dir, but make apt-manifest.json a symlink
        Files.delete(grassbagDir.toPath())
        grassbagDir.mkdirs()
        val aptSymlink = File(grassbagDir, "apt-manifest.json")
        Files.createSymbolicLink(aptSymlink.toPath(), externalApt.toPath())
        try {
            RuntimeController.writeBackupEntryAtomically(
                allowedRoot = grassbagDir,
                relativePath = "apt-manifest.json",
                bytes = """{"pwn":2}""".toByteArray(),
                ancestorCheckBase = homeDir,
            )
            fail("Expected SecurityException when apt-manifest.json is a symlink")
        } catch (_: SecurityException) {
            // expected
        }
        assertEquals("external", externalApt.readText())
    }

    @Test
    fun `executeBackupRestorePlan replaces symlink dshDir and atomically writes all files without temp leftovers`() = withTempDir { root ->
        val homeDir = File(root, "home").apply { mkdirs() }
        val externalDir = File(root, "external").apply { mkdirs() }
        val externalMarker = File(externalDir, "marker.txt").apply { writeText("safe") }

        val dshDir = File(homeDir, ".dsh")
        val dshPreRestore = File(homeDir, ".dsh.pre-restore-100")
        Files.createSymbolicLink(dshDir.toPath(), externalDir.toPath())

        val aptFile = File(homeDir, ".grassbag/apt-manifest.json")
        aptFile.parentFile!!.mkdirs()
        aptFile.writeText("""{"old":true}""")

        val entries = linkedMapOf(
            "runtime-state.json" to """{"useSystemProxy":true}""".toByteArray(),
            "apt-manifest.json" to """{"packages":["git"]}""".toByteArray(),
            "home/.dsh/a.txt" to "alpha".toByteArray(),
            "home/.dsh/sub/b.bin" to byteArrayOf(1, 2, 3, 4),
        )
        val plan = RuntimeController.validateBackupRestorePlan(entries, homeDir, aptFile)

        var capturedMeta: String? = null
        val restoredCount = RuntimeController.executeBackupRestorePlan(
            plan = plan,
            dshDir = dshDir,
            dshPreRestore = dshPreRestore,
            onRuntimeState = { bytes -> capturedMeta = String(bytes, Charsets.UTF_8) },
        )

        assertEquals(4, restoredCount)
        assertEquals("""{"useSystemProxy":true}""", capturedMeta)
        assertFalse(Files.isSymbolicLink(dshDir.toPath()))
        assertTrue(Files.isDirectory(dshDir.toPath(), LinkOption.NOFOLLOW_LINKS))
        assertEquals("alpha", File(dshDir, "a.txt").readText())
        assertArrayEquals(byteArrayOf(1, 2, 3, 4), File(dshDir, "sub/b.bin").readBytes())
        assertEquals("""{"packages":["git"]}""", aptFile.readText())
        assertEquals("safe", externalMarker.readText())
        assertFalse(Files.exists(dshPreRestore.toPath(), LinkOption.NOFOLLOW_LINKS))

        val leftovers = listOf(dshDir, File(dshDir, "sub"), aptFile.parentFile!!)
            .flatMap { dir -> dir.listFiles()?.toList() ?: emptyList() }
            .filter { it.name.startsWith(".grassbag-restore-") }
        assertTrue("Expected no temp files left after atomic move, found $leftovers", leftovers.isEmpty())
    }

    @Test
    fun `executeBackupRestorePlan rolls back real dshDir when apt-manifest write fails on symlink`() = withTempDir { root ->
        val homeDir = File(root, "home").apply { mkdirs() }
        val dshDir = File(homeDir, ".dsh").apply { mkdirs() }
        File(dshDir, "old.txt").writeText("original-data")
        val dshPreRestore = File(homeDir, ".dsh.pre-restore-200")

        val externalTarget = File(root, "outside-apt.json").apply { writeText("external-untouched") }
        val aptFile = File(homeDir, ".grassbag/apt-manifest.json")
        aptFile.parentFile!!.mkdirs()
        Files.createSymbolicLink(aptFile.toPath(), externalTarget.toPath())

        val entries = linkedMapOf(
            "home/.dsh/new.txt" to "new-data".toByteArray(),
            "apt-manifest.json" to """{"packages":["vim"]}""".toByteArray(),
        )
        val plan = RuntimeController.validateBackupRestorePlan(entries, homeDir, aptFile)

        try {
            RuntimeController.executeBackupRestorePlan(
                plan = plan,
                dshDir = dshDir,
                dshPreRestore = dshPreRestore,
                onRuntimeState = {},
            )
            fail("Expected SecurityException when apt-manifest.json is a symlink")
        } catch (_: SecurityException) {
            // expected
        }

        // External target untouched, and .dsh rolled back to original state
        assertEquals("external-untouched", externalTarget.readText())
        assertTrue(File(dshDir, "old.txt").exists())
        assertEquals("original-data", File(dshDir, "old.txt").readText())
        assertFalse(File(dshDir, "new.txt").exists())
        assertFalse(Files.exists(dshPreRestore.toPath(), LinkOption.NOFOLLOW_LINKS))
    }
}
