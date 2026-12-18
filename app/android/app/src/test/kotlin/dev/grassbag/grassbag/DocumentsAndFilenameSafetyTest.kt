package dev.grassbag.grassbag

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.nio.file.Files

class DocumentsAndFilenameSafetyTest {

    @get:Rule
    val tempFolder = TemporaryFolder()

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
            try {
                GrassBagDocumentsProvider.resolveDocRelativePath(bad)
                fail("Expected SecurityException for docId=$bad")
            } catch (_: SecurityException) {
                // expected
            }
        }
    }

    @Test
    fun `buildDocIdForFile blocks symlink escaping home and isProtectedRoot guards home and workspace`() {
        val root = tempFolder.newFolder("sandbox")
        val home = File(root, "volumes/home").apply { mkdirs() }
        val workspace = File(home, "workspace").apply { mkdirs() }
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

        try {
            GrassBagDocumentsProvider.buildDocIdForFile(home, escapeLink)
            fail("Expected SecurityException when building docId for symlink escaping home")
        } catch (_: SecurityException) {
            // expected
        }

        assertTrue(GrassBagDocumentsProvider.isProtectedRoot(home, workspace, home))
        assertTrue(GrassBagDocumentsProvider.isProtectedRoot(home, workspace, workspace))
        assertFalse(GrassBagDocumentsProvider.isProtectedRoot(home, workspace, insideFile))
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
