package dev.grassbag.grassbag

import android.os.ParcelFileDescriptor
import android.provider.DocumentsContract.Document
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.io.FileNotFoundException
import java.nio.file.Files

class DocumentsAndFilenameSafetyTest {

    @get:Rule
    val tempFolder = TemporaryFolder()

    private fun assertThrowsSecurity(label: String, block: () -> Unit) {
        try {
            block()
            fail("Expected SecurityException for $label")
        } catch (_: SecurityException) {
            // expected
        }
    }

    private fun assertThrowsFileNotFound(label: String, block: () -> Unit) {
        try {
            block()
            fail("Expected FileNotFoundException for $label")
        } catch (_: FileNotFoundException) {
            // expected
        }
    }

    private fun tryCreateFifo(target: File): Boolean {
        return runCatching {
            val proc = ProcessBuilder("mkfifo", target.absolutePath)
                .redirectErrorStream(true)
                .start()
            proc.waitFor() == 0 && Files.exists(target.toPath())
        }.getOrDefault(false)
    }

    @Test
    fun `sanitizeDocumentName rejects traversal dots control chars and NUL`() {
        assertNull(GrassBagDocumentsProvider.sanitizeDocumentName(null))
        assertNull(GrassBagDocumentsProvider.sanitizeDocumentName(""))
        assertNull(GrassBagDocumentsProvider.sanitizeDocumentName("   "))
        assertNull(GrassBagDocumentsProvider.sanitizeDocumentName("."))
        assertNull(GrassBagDocumentsProvider.sanitizeDocumentName(".."))
        assertNull(GrassBagDocumentsProvider.sanitizeDocumentName("..."))
        assertNull(GrassBagDocumentsProvider.sanitizeDocumentName("foo\u0000bar.txt"))
        assertNull(GrassBagDocumentsProvider.sanitizeDocumentName("\r\n\t"))

        assertEquals("a_b_c.txt", GrassBagDocumentsProvider.sanitizeDocumentName("a/b\\c.txt"))
        assertEquals("笔记-2026.md", GrassBagDocumentsProvider.sanitizeDocumentName("  笔记-2026.md\n "))
        assertEquals("abc", GrassBagDocumentsProvider.sanitizeDocumentName("a\u0007b\u007Fc"))
        assertEquals(255, GrassBagDocumentsProvider.sanitizeDocumentName("x".repeat(400))?.length)
    }

    @Test
    fun `resolveDocRelativePath rejects invalid prefix null bytes and traversal segments`() {
        assertEquals("", GrassBagDocumentsProvider.resolveDocRelativePath("home:"))
        assertEquals("workspace/notes.md", GrassBagDocumentsProvider.resolveDocRelativePath("home:workspace/notes.md"))
        assertEquals("workspace/notes.md", GrassBagDocumentsProvider.resolveDocRelativePath("home:///workspace/notes.md"))

        val invalidIds = listOf(
            "other:workspace",
            "home:../secrets",
            "home:workspace/../../etc/passwd",
            "home:workspace/./a",
            "home:workspace//a",
            "home:workspace\\a",
            "home:workspace/a\u0000.txt"
        )
        for (bad in invalidIds) {
            assertThrowsSecurity("docId=$bad") {
                GrassBagDocumentsProvider.resolveDocRelativePath(bad)
            }
        }
    }

    @Test
    fun `isBlockedHomeRelativePath and resolveDocRelativePath block top-level secret dirs and allow normal paths`() {
        assertEquals(
            setOf(".dsh", ".android", ".ssh", ".gnupg"),
            GrassBagDocumentsProvider.BLOCKED_HOME_SECRET_DIRS
        )

        val blockedRelativePaths = listOf(
            ".dsh",
            ".dsh/",
            ".dsh/auth.json",
            ".dsh/sessions/a.db",
            ".DSH/auth.json",
            "///.dsh///auth.json",
            "./.dsh/auth.json",
            "workspace/../.dsh/auth.json",
            ".dsh\\auth.json",
            ".ssh",
            ".ssh/id_rsa",
            ".SSH/authorized_keys",
            ".gnupg",
            ".gnupg/secring.gpg",
            ".GnuPG/private-keys-v1.d/key.key",
            ".android",
            ".android/adbkey",
            ".Android/adbkey.pub",
            "../.ssh/id_rsa",
            "workspace/a\u0000.txt"
        )
        for (rel in blockedRelativePaths) {
            assertTrue("Expected blocked rel=$rel", GrassBagDocumentsProvider.isBlockedHomeRelativePath(rel))
        }

        val allowedRelativePaths = listOf(
            "",
            "/",
            ".",
            "workspace",
            "workspace/app.txt",
            "workspace/sub/../app.txt",
            ".bashrc",
            ".dsh_notes/readme.md",
            ".ssh_backup/config",
            ".gnupg_notes/doc.md",
            ".android_sdk/README.md",
            "workspace/.dsh/notes.txt",
            "workspace/.ssh/config"
        )
        for (rel in allowedRelativePaths) {
            assertFalse("Expected allowed rel=$rel", GrassBagDocumentsProvider.isBlockedHomeRelativePath(rel))
        }

        val blockedDocIds = listOf(
            "home:.dsh",
            "home:.dsh/auth.json",
            "home:.dsh/sessions/a.db",
            "home:///.dsh/auth.json",
            "home:.DSH/auth.json",
            "home:.ssh",
            "home:.ssh/id_rsa",
            "home:.SSH/id_rsa",
            "home:.gnupg",
            "home:.gnupg/secring.gpg",
            "home:.android",
            "home:.android/adbkey"
        )
        for (docId in blockedDocIds) {
            assertThrowsSecurity("blocked docId=$docId") {
                GrassBagDocumentsProvider.resolveDocRelativePath(docId)
            }
        }

        assertEquals("workspace/app.txt", GrassBagDocumentsProvider.resolveDocRelativePath("home:workspace/app.txt"))
        assertEquals(".bashrc", GrassBagDocumentsProvider.resolveDocRelativePath("home:.bashrc"))
        assertEquals(".dsh_notes/readme.md", GrassBagDocumentsProvider.resolveDocRelativePath("home:.dsh_notes/readme.md"))
        assertEquals("workspace/.ssh/config", GrassBagDocumentsProvider.resolveDocRelativePath("home:workspace/.ssh/config"))
    }

    @Test
    fun `buildDocIdForFile blocks symlink escaping home and secret dirs while isProtectedRoot guards roots`() {
        val root = tempFolder.newFolder("sandbox")
        val home = File(root, "volumes/home").apply { mkdirs() }
        val workspace = File(home, "workspace").apply { mkdirs() }
        val secretFile = File(home, ".dsh/auth.json").apply {
            parentFile?.mkdirs()
            writeText("""{"token":"secret"}""")
        }
        val sshKey = File(home, ".ssh/id_rsa").apply {
            parentFile?.mkdirs()
            writeText("PRIVATE KEY")
        }
        val outside = File(root, "shared_prefs/secret.xml").apply {
            parentFile?.mkdirs()
            writeText("secret")
        }
        val insideFile = File(workspace, "hello.txt").apply { writeText("ok") }
        val escapeLink = File(workspace, "leak_link")
        Files.createSymbolicLink(escapeLink.toPath(), outside.toPath())

        assertTrue(GrassBagDocumentsProvider.isWithinDir(home, home))
        assertTrue(GrassBagDocumentsProvider.isWithinDir(home, insideFile))
        assertFalse(GrassBagDocumentsProvider.isWithinDir(home, outside))
        assertFalse(GrassBagDocumentsProvider.isWithinDir(home, escapeLink))

        assertEquals("home:", GrassBagDocumentsProvider.buildDocIdForFile(home, home))
        assertEquals("home:workspace/hello.txt", GrassBagDocumentsProvider.buildDocIdForFile(home, insideFile))

        assertThrowsSecurity("escaping symlink") {
            GrassBagDocumentsProvider.buildDocIdForFile(home, escapeLink)
        }
        assertThrowsSecurity("secret .dsh file") {
            GrassBagDocumentsProvider.buildDocIdForFile(home, secretFile)
        }
        assertThrowsSecurity("secret .ssh file") {
            GrassBagDocumentsProvider.buildDocIdForFile(home, sshKey)
        }

        assertTrue(GrassBagDocumentsProvider.isProtectedRoot(home, workspace, home))
        assertTrue(GrassBagDocumentsProvider.isProtectedRoot(home, workspace, workspace))
        assertFalse(GrassBagDocumentsProvider.isProtectedRoot(home, workspace, insideFile))
    }

    @Test
    fun `queryChildDocuments visibility filter hides secret dirs symlinks and non-regular files`() {
        val root = tempFolder.newFolder("visibility")
        val home = File(root, "volumes/home").apply { mkdirs() }
        val workspace = File(home, "workspace").apply { mkdirs() }
        val bashrc = File(home, ".bashrc").apply { writeText("export FOO=1") }
        val dshNotes = File(home, ".dsh_notes").apply { mkdirs() }
        val secretDirs = listOf(".dsh", ".android", ".ssh", ".gnupg").map { name ->
            File(home, name).apply { mkdirs() }
        }
        val outside = File(root, "outside.txt").apply { writeText("outside") }
        val outsideLink = File(home, "outside_link")
        Files.createSymbolicLink(outsideLink.toPath(), outside.toPath())
        val insideLink = File(workspace, "bashrc_link")
        Files.createSymbolicLink(insideLink.toPath(), bashrc.toPath())
        val danglingLink = File(workspace, "dangling_link")
        Files.createSymbolicLink(danglingLink.toPath(), File(workspace, "missing.txt").toPath())

        assertTrue(GrassBagDocumentsProvider.isVisibleChildDocument(home, home, workspace))
        assertTrue(GrassBagDocumentsProvider.isVisibleChildDocument(home, home, bashrc))
        assertTrue(GrassBagDocumentsProvider.isVisibleChildDocument(home, home, dshNotes))

        for (secretDir in secretDirs) {
            assertFalse(
                "Expected secret dir ${secretDir.name} hidden",
                GrassBagDocumentsProvider.isVisibleChildDocument(home, home, secretDir)
            )
            val nested = File(secretDir, "token.txt").apply { writeText("secret") }
            assertFalse(
                "Expected nested secret file hidden",
                GrassBagDocumentsProvider.isVisibleChildDocument(home, secretDir, nested)
            )
        }

        assertFalse(GrassBagDocumentsProvider.isVisibleChildDocument(home, home, outsideLink))
        assertFalse(GrassBagDocumentsProvider.isVisibleChildDocument(home, workspace, insideLink))
        assertFalse(GrassBagDocumentsProvider.isVisibleChildDocument(home, workspace, danglingLink))

        val fifo = File(workspace, "pipe.fifo")
        if (tryCreateFifo(fifo)) {
            assertFalse(GrassBagDocumentsProvider.isVisibleChildDocument(home, workspace, fifo))
        }
    }

    @Test
    fun `symlink ancestor chain and non-regular file checks block query and open bypasses`() {
        val root = tempFolder.newFolder("symlink-open")
        val home = File(root, "volumes/home").apply { mkdirs() }
        val workspace = File(home, "workspace").apply { mkdirs() }
        val subDir = File(workspace, "docs").apply { mkdirs() }
        val normalFile = File(subDir, "readme.md").apply { writeText("# hi") }
        val secretDir = File(home, ".dsh").apply { mkdirs() }
        File(secretDir, "auth.json").writeText("secret")

        val outsideDir = File(root, "outside_dir").apply { mkdirs() }
        val outsideFile = File(outsideDir, "passwd").apply { writeText("root:x:0:0") }

        val linkToOutsideDir = File(workspace, "ext_dir")
        Files.createSymbolicLink(linkToOutsideDir.toPath(), outsideDir.toPath())

        val linkToSecretDir = File(workspace, "dsh_alias")
        Files.createSymbolicLink(linkToSecretDir.toPath(), secretDir.toPath())

        val linkToInsideDir = File(workspace, "docs_alias")
        Files.createSymbolicLink(linkToInsideDir.toPath(), subDir.toPath())

        val linkToNormalFile = File(workspace, "readme_link.md")
        Files.createSymbolicLink(linkToNormalFile.toPath(), normalFile.toPath())

        val linkToOutsideFile = File(workspace, "passwd_link")
        Files.createSymbolicLink(linkToOutsideFile.toPath(), outsideFile.toPath())

        val danglingLink = File(workspace, "broken_link")
        Files.createSymbolicLink(danglingLink.toPath(), File(workspace, "does_not_exist").toPath())

        assertFalse(GrassBagDocumentsProvider.hasSymlinkInRelativeChain(home, ""))
        assertFalse(GrassBagDocumentsProvider.hasSymlinkInRelativeChain(home, "workspace/docs/readme.md"))
        assertFalse(GrassBagDocumentsProvider.hasSymlinkInRelativeChain(home, "workspace/docs/new_file.txt"))
        assertTrue(GrassBagDocumentsProvider.hasSymlinkInRelativeChain(home, "workspace/ext_dir/passwd"))
        assertTrue(GrassBagDocumentsProvider.hasSymlinkInRelativeChain(home, "workspace/dsh_alias/auth.json"))
        assertTrue(GrassBagDocumentsProvider.hasSymlinkInRelativeChain(home, "workspace/docs_alias/readme.md"))
        assertTrue(GrassBagDocumentsProvider.hasSymlinkInRelativeChain(home, "workspace/readme_link.md"))
        assertTrue(GrassBagDocumentsProvider.hasSymlinkInRelativeChain(home, "workspace/broken_link"))

        assertEquals(
            normalFile.canonicalFile,
            GrassBagDocumentsProvider.resolveSafeQueryTarget(home, "home:workspace/docs/readme.md")
        )
        assertEquals(
            subDir.canonicalFile,
            GrassBagDocumentsProvider.resolveSafeQueryTarget(home, "home:workspace/docs")
        )
        assertEquals(
            normalFile.canonicalFile,
            GrassBagDocumentsProvider.resolveSafeRegularFileForOpen(home, "home:workspace/docs/readme.md")
        )

        val rejectedDocIds = listOf(
            "home:.dsh",
            "home:.dsh/auth.json",
            "home:workspace/ext_dir/passwd",
            "home:workspace/dsh_alias/auth.json",
            "home:workspace/docs_alias/readme.md",
            "home:workspace/readme_link.md",
            "home:workspace/passwd_link",
            "home:workspace/broken_link"
        )
        for (docId in rejectedDocIds) {
            assertThrowsSecurity("query $docId") {
                GrassBagDocumentsProvider.resolveSafeQueryTarget(home, docId)
            }
            assertThrowsSecurity("open $docId") {
                GrassBagDocumentsProvider.resolveSafeRegularFileForOpen(home, docId)
            }
        }

        // openDocument must reject directories (non-regular files)
        assertThrowsSecurity("open home root dir") {
            GrassBagDocumentsProvider.resolveSafeRegularFileForOpen(home, "home:")
        }
        assertThrowsSecurity("open workspace dir") {
            GrassBagDocumentsProvider.resolveSafeRegularFileForOpen(home, "home:workspace")
        }
        assertThrowsSecurity("open subdir") {
            GrassBagDocumentsProvider.resolveSafeRegularFileForOpen(home, "home:workspace/docs")
        }

        // Missing file throws FileNotFoundException
        assertThrowsFileNotFound("query missing") {
            GrassBagDocumentsProvider.resolveSafeQueryTarget(home, "home:workspace/missing.txt")
        }
        assertThrowsFileNotFound("open missing") {
            GrassBagDocumentsProvider.resolveSafeRegularFileForOpen(home, "home:workspace/missing.txt")
        }

        // FIFO / named pipe must be rejected for both query and open
        val fifo = File(workspace, "ipc.fifo")
        if (tryCreateFifo(fifo)) {
            assertThrowsSecurity("query fifo") {
                GrassBagDocumentsProvider.resolveSafeQueryTarget(home, "home:workspace/ipc.fifo")
            }
            assertThrowsSecurity("open fifo") {
                GrassBagDocumentsProvider.resolveSafeRegularFileForOpen(home, "home:workspace/ipc.fifo")
            }
        }
    }

    @Test
    fun `createDocument renameDocument and deleteDocument block secret dirs and symlinks`() {
        val root = tempFolder.newFolder("mutations")
        val home = File(root, "volumes/home").apply { mkdirs() }
        val workspace = File(home, "workspace").apply { mkdirs() }
        val dshDir = File(home, ".dsh").apply { mkdirs() }
        val dshAuth = File(dshDir, "auth.json").apply { writeText("secret") }
        val outsideDir = File(root, "outside").apply { mkdirs() }
        val outsideVictim = File(outsideDir, "victim.txt").apply { writeText("keep") }

        val symlinkDir = File(workspace, "ext_dir")
        Files.createSymbolicLink(symlinkDir.toPath(), outsideDir.toPath())
        val symlinkFile = File(workspace, "ext_file")
        Files.createSymbolicLink(symlinkFile.toPath(), outsideVictim.toPath())
        val danglingDest = File(workspace, "dangling_dest")
        Files.createSymbolicLink(danglingDest.toPath(), File(outsideDir, "new_target").toPath())

        // createDocument at home: root must reject blocked secret directory names (file or directory)
        for (blockedName in listOf(".dsh", ".DSH", ".ssh", ".SSH", ".android", ".gnupg", "  .dsh\n")) {
            assertThrowsSecurity("create dir $blockedName at home:") {
                GrassBagDocumentsProvider.createSafeDocument(home, "home:", Document.MIME_TYPE_DIR, blockedName)
            }
            assertThrowsSecurity("create file $blockedName at home:") {
                GrassBagDocumentsProvider.createSafeDocument(home, "home:", "text/plain", blockedName)
            }
        }
        assertThrowsSecurity("create inside .dsh") {
            GrassBagDocumentsProvider.createSafeDocument(home, "home:.dsh", "text/plain", "evil.txt")
        }
        assertThrowsSecurity("create inside symlinked parent") {
            GrassBagDocumentsProvider.createSafeDocument(home, "home:workspace/ext_dir", "text/plain", "evil.txt")
        }

        // Legitimate create succeeds
        val createdHomeNote = GrassBagDocumentsProvider.createSafeDocument(home, "home:", "text/plain", "draft.txt")
        assertEquals("home:draft.txt", createdHomeNote)
        val createdWsDoc = GrassBagDocumentsProvider.createSafeDocument(home, "home:workspace", "text/plain", "app.txt")
        assertEquals("home:workspace/app.txt", createdWsDoc)
        val createdNonBlockedDotDir = GrassBagDocumentsProvider.createSafeDocument(
            home,
            "home:",
            Document.MIME_TYPE_DIR,
            ".dsh_notes"
        )
        assertEquals("home:.dsh_notes", createdNonBlockedDotDir)

        // renameDocument at home: root must reject renaming to blocked top-level secret dirs
        for (blockedName in listOf(".dsh", ".DSH", ".ssh", ".android", ".gnupg", " .ssh ")) {
            assertThrowsSecurity("rename draft.txt -> $blockedName") {
                GrassBagDocumentsProvider.renameSafeDocument(home, workspace, "home:draft.txt", blockedName)
            }
        }
        assertThrowsSecurity("rename inside .dsh") {
            GrassBagDocumentsProvider.renameSafeDocument(home, workspace, "home:.dsh/auth.json", "stolen.json")
        }
        assertThrowsSecurity("rename symlink target") {
            GrassBagDocumentsProvider.renameSafeDocument(home, workspace, "home:workspace/ext_file", "moved.txt")
        }
        assertThrowsSecurity("rename through ancestor symlink") {
            GrassBagDocumentsProvider.renameSafeDocument(home, workspace, "home:workspace/ext_dir/victim.txt", "moved.txt")
        }
        assertThrowsSecurity("rename overwriting dangling symlink") {
            GrassBagDocumentsProvider.renameSafeDocument(home, workspace, "home:workspace/app.txt", "dangling_dest")
        }
        assertThrowsSecurity("rename protected home root") {
            GrassBagDocumentsProvider.renameSafeDocument(home, workspace, "home:", "renamed_home")
        }
        assertThrowsSecurity("rename protected workspace root") {
            GrassBagDocumentsProvider.renameSafeDocument(home, workspace, "home:workspace", "renamed_ws")
        }

        // Legitimate rename succeeds
        val renamedDoc = GrassBagDocumentsProvider.renameSafeDocument(home, workspace, "home:workspace/app.txt", "renamed.txt")
        assertEquals("home:workspace/renamed.txt", renamedDoc)
        assertTrue(File(workspace, "renamed.txt").exists())

        // deleteDocument must reject secret dirs, symlinks, ancestor symlinks, and protected roots
        assertThrowsSecurity("delete .dsh") {
            GrassBagDocumentsProvider.deleteSafeDocument(home, workspace, "home:.dsh")
        }
        assertThrowsSecurity("delete .dsh/auth.json") {
            GrassBagDocumentsProvider.deleteSafeDocument(home, workspace, "home:.dsh/auth.json")
        }
        assertThrowsSecurity("delete symlink") {
            GrassBagDocumentsProvider.deleteSafeDocument(home, workspace, "home:workspace/ext_file")
        }
        assertThrowsSecurity("delete through ancestor symlink") {
            GrassBagDocumentsProvider.deleteSafeDocument(home, workspace, "home:workspace/ext_dir/victim.txt")
        }
        assertThrowsSecurity("delete protected workspace") {
            GrassBagDocumentsProvider.deleteSafeDocument(home, workspace, "home:workspace")
        }
        assertTrue(dshAuth.exists())
        assertTrue(outsideVictim.exists())

        // Legitimate delete succeeds
        GrassBagDocumentsProvider.deleteSafeDocument(home, workspace, "home:workspace/renamed.txt")
        assertFalse(File(workspace, "renamed.txt").exists())
    }

    @Test
    fun `translatePfdMode preserves semantics for r w wt wa rw rwt and rejects invalid combinations`() {
        assertEquals(
            GrassBagDocumentsProvider.OpenModeSpec(
                accessMode = GrassBagDocumentsProvider.OpenAccessMode.READ_ONLY,
                append = false,
                truncate = false
            ),
            GrassBagDocumentsProvider.translatePfdMode(ParcelFileDescriptor.MODE_READ_ONLY)
        )
        assertEquals(
            GrassBagDocumentsProvider.OpenModeSpec(
                accessMode = GrassBagDocumentsProvider.OpenAccessMode.WRITE_ONLY,
                append = false,
                truncate = false
            ),
            GrassBagDocumentsProvider.translatePfdMode(
                ParcelFileDescriptor.MODE_WRITE_ONLY or ParcelFileDescriptor.MODE_CREATE
            )
        )
        assertEquals(
            GrassBagDocumentsProvider.OpenModeSpec(
                accessMode = GrassBagDocumentsProvider.OpenAccessMode.WRITE_ONLY,
                append = false,
                truncate = true
            ),
            GrassBagDocumentsProvider.translatePfdMode(
                ParcelFileDescriptor.MODE_WRITE_ONLY or
                    ParcelFileDescriptor.MODE_CREATE or
                    ParcelFileDescriptor.MODE_TRUNCATE
            )
        )
        assertEquals(
            GrassBagDocumentsProvider.OpenModeSpec(
                accessMode = GrassBagDocumentsProvider.OpenAccessMode.WRITE_ONLY,
                append = true,
                truncate = false
            ),
            GrassBagDocumentsProvider.translatePfdMode(
                ParcelFileDescriptor.MODE_WRITE_ONLY or
                    ParcelFileDescriptor.MODE_CREATE or
                    ParcelFileDescriptor.MODE_APPEND
            )
        )
        assertEquals(
            GrassBagDocumentsProvider.OpenModeSpec(
                accessMode = GrassBagDocumentsProvider.OpenAccessMode.READ_WRITE,
                append = false,
                truncate = false
            ),
            GrassBagDocumentsProvider.translatePfdMode(
                ParcelFileDescriptor.MODE_READ_WRITE or ParcelFileDescriptor.MODE_CREATE
            )
        )
        assertEquals(
            GrassBagDocumentsProvider.OpenModeSpec(
                accessMode = GrassBagDocumentsProvider.OpenAccessMode.READ_WRITE,
                append = false,
                truncate = true
            ),
            GrassBagDocumentsProvider.translatePfdMode(
                ParcelFileDescriptor.MODE_READ_WRITE or
                    ParcelFileDescriptor.MODE_CREATE or
                    ParcelFileDescriptor.MODE_TRUNCATE
            )
        )

        val invalidModes = listOf(
            0,
            ParcelFileDescriptor.MODE_CREATE,
            ParcelFileDescriptor.MODE_READ_ONLY or ParcelFileDescriptor.MODE_TRUNCATE,
            ParcelFileDescriptor.MODE_READ_ONLY or ParcelFileDescriptor.MODE_APPEND
        )
        for (badMode in invalidModes) {
            try {
                GrassBagDocumentsProvider.translatePfdMode(badMode)
                fail("Expected IllegalArgumentException for mode=$badMode")
            } catch (_: IllegalArgumentException) {
                // expected
            }
        }
    }

    @Test
    fun `bridge plugin filename and cache name sanitizers block traversal`() {
        assertEquals("fallback.bin", GrassBagBridgePlugin.sanitizeSafeFileName(null, "fallback.bin"))
        assertEquals("fallback.bin", GrassBagBridgePlugin.sanitizeSafeFileName("..", "fallback.bin"))
        assertEquals("fallback.bin", GrassBagBridgePlugin.sanitizeSafeFileName(".", "fallback.bin"))
        assertEquals("fallback.bin", GrassBagBridgePlugin.sanitizeSafeFileName("../..", "fallback.bin"))
        assertEquals("fallback.bin", GrassBagBridgePlugin.sanitizeSafeFileName("a\u0000b.png", "fallback.bin"))
        assertEquals("a_b_c.png", GrassBagBridgePlugin.sanitizeSafeFileName("../a/b:c.png", "fallback.bin"))
        assertEquals("report.pdf", GrassBagBridgePlugin.sanitizeSafeFileName("...report.pdf", "fallback.bin"))

        assertEquals("snapshot_v1.json", GrassBagBridgePlugin.sanitizeCacheFileName("snapshot_v1.json"))
        assertNull(GrassBagBridgePlugin.sanitizeCacheFileName("..json"))
        assertNull(GrassBagBridgePlugin.sanitizeCacheFileName("../evil.json"))
        assertNull(GrassBagBridgePlugin.sanitizeCacheFileName("a..b.json"))
        assertNull(GrassBagBridgePlugin.sanitizeCacheFileName("foo.txt"))
        assertNull(GrassBagBridgePlugin.sanitizeCacheFileName("a".repeat(65) + ".json"))
    }
}
