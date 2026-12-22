package dev.grassbag.grassbag

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.nio.file.Files

class IncomingUriSecurityR49Test {

    @get:Rule
    val tempFolder = TemporaryFolder()

    private val pkg = "dev.grassbag.grassbag"

    private val ownAuthorities = setOf(
        pkg,
        "$pkg.fileprovider",
        "$pkg.documents",
        "$pkg.shizuku",
        "$pkg.vdisp.bridge",
    )

    // -------------------------------------------------------------------------
    // 1. Confused-deputy own-app ContentProvider authority blocking
    // -------------------------------------------------------------------------

    @Test
    fun `untrusted external entry blocks own-app content authorities including userId prefixes and case variants`() {
        val blockedUris = listOf(
            "content://$pkg.fileprovider/gb_home/secret.txt",
            "content://$pkg.fileprovider/gb_share/backup.gbag.enc",
            "content://$pkg.documents/document/home:workspace/secret.env",
            "content://$pkg.shizuku/binder",
            "content://$pkg.vdisp.bridge/control",
            "content://$pkg/private",
            "content://$pkg.future_provider/item",
            "content://0@$pkg.fileprovider/gb_home/secret.txt",
            "content://10@$pkg.fileprovider/gb_camera/photo.jpg",
            "content://0@${pkg.uppercase()}.FILEPROVIDER/gb_home/secret.txt",
            "content://${pkg.uppercase()}.DOCUMENTS/document/home:secret",
            "content://0%40$pkg.fileprovider/gb_home/secret.txt",
            "content://$pkg%2efileprovider/gb_home/secret.txt",
            "content://0@$pkg.documents/document/home:workspace/secret.env",
            "content://$pkg.fileprovider./gb_home/secret.txt",
        )

        for (uri in blockedUris) {
            val res = GrassBagBridgePlugin.validateIncomingContentUri(
                rawUri = uri,
                packageName = pkg,
                ownAuthorities = ownAuthorities,
                allowOwnDocumentsProvider = false,
            )
            assertFalse("Expected untrusted own-app URI to be blocked: $uri", res.allowed)
            assertEquals("Expected blocked_own_app_provider for $uri", "blocked_own_app_provider", res.reason)
        }
    }

    @Test
    fun `custom dynamically registered provider authority owned by app is blocked`() {
        val customAuthorities = ownAuthorities + setOf("com.custom.internal.provider;com.custom.secondary.provider")
        val res1 = GrassBagBridgePlugin.validateIncomingContentUri(
            rawUri = "content://com.custom.internal.provider/secret",
            packageName = pkg,
            ownAuthorities = customAuthorities,
            allowOwnDocumentsProvider = false,
        )
        val res2 = GrassBagBridgePlugin.validateIncomingContentUri(
            rawUri = "content://0@COM.CUSTOM.SECONDARY.PROVIDER/secret",
            packageName = pkg,
            ownAuthorities = customAuthorities,
            allowOwnDocumentsProvider = false,
        )
        assertFalse(res1.allowed)
        assertEquals("blocked_own_app_provider", res1.reason)
        assertFalse(res2.allowed)
        assertEquals("blocked_own_app_provider", res2.reason)
    }

    @Test
    fun `malformed content authorities and disallowed schemes are rejected`() {
        val rejected = listOf(
            null,
            "",
            "   ",
            "content://",
            "content:///no_authority",
            "content:no_slashes",
            "content://evil@com.android.providers.downloads.documents/document/1",
            "content://0@1@com.android.providers.downloads.documents/document/1",
            "content://$pkg.fileprovider:80/gb_home/secret",
            "content://com.example.provider:443/doc/1",
            "content://com.example.provider%ZZ/doc/1",
            "content://com.example.provider\u0000/doc/1",
            "android.resource://$pkg/raw/secret",
            "data:text/plain;base64,SGVsbG8=",
            "javascript:alert(1)",
            "http://127.0.0.1:3080/api/tokens",
            "https://example.com/demo.scripting",
            "asset:///flutter_assets/config.json",
        )

        for (uri in rejected) {
            val res = GrassBagBridgePlugin.validateIncomingContentUri(
                rawUri = uri,
                packageName = pkg,
                ownAuthorities = ownAuthorities,
                allowOwnDocumentsProvider = false,
            )
            assertFalse("Expected malformed/disallowed URI to be rejected: $uri", res.allowed)
        }
    }

    // -------------------------------------------------------------------------
    // 2. Private file:// path, symlink escape, traversal, and sensitive OS paths
    // -------------------------------------------------------------------------

    @Test
    fun `file URIs targeting app private directories traversal or sensitive OS paths are blocked`() {
        val blockedFileUris = listOf(
            "file:///data/data/$pkg/files/run/.local-tokens",
            "file:///data/user/0/$pkg/shared_prefs/gb_vault_v1.xml",
            "file:///data/user_de/0/$pkg/files/keystore.json",
            "file:///data/user/10/$pkg/no_backup/secret",
            "file:///data/data/$pkg/cache/share/backup.gbag.enc",
            "file:///data/data/$pkg/code_cache/dex",
            "file:///mnt/expand/vol-123/user/0/$pkg/files/run/.local-tokens",
            "file:///storage/emulated/0/Android/data/$pkg/files/Download/secret.txt",
            "file:///sdcard/Android/obb/$pkg/main.obb",
            "file:///sdcard/Download/../../../data/data/$pkg/files/run/.local-tokens",
            "file:///sdcard/Download/%2e%2e/%2e%2e/data/data/$pkg/files/run/.local-tokens",
            "file:///sdcard/Download/foo%2f..%2f..%2fetc/hosts",
            "file:///sdcard/Download/demo%00.scripting",
            "file:///proc/self/environ",
            "file:///proc/self/fd/3",
            "file:///sys/kernel/notes",
            "file:///etc/hosts",
            "file:///dev/zero",
            "file://evil.example/sdcard/Download/demo.scripting",
            "file:///data/data/$pkg/files/run/.local-tokens#/sdcard/Download/ok.scripting",
            "file:///sdcard/Download/demo.scripting?foo=bar",
        )

        for (uri in blockedFileUris) {
            val res = GrassBagBridgePlugin.validateIncomingContentUri(
                rawUri = uri,
                packageName = pkg,
                ownAuthorities = ownAuthorities,
                allowOwnDocumentsProvider = false,
            )
            assertFalse("Expected dangerous file URI to be blocked: $uri", res.allowed)
        }

        // Direct isAppPrivateFilePath checks
        assertTrue(GrassBagBridgePlugin.isAppPrivateFilePath("/data/data/$pkg/files/run/.local-tokens", pkg))
        assertTrue(GrassBagBridgePlugin.isAppPrivateFilePath("/data/user/0/$pkg/shared_prefs/gb_vault_v1.xml", pkg))
        assertTrue(GrassBagBridgePlugin.isAppPrivateFilePath("/data/user_de/0/$pkg/cache/a", pkg))
        assertTrue(
            GrassBagBridgePlugin.isAppPrivateFilePath(
                "/sdcard/Download/../../../data/data/$pkg/files/run/.local-tokens",
                pkg
            )
        )
        assertFalse(GrassBagBridgePlugin.isAppPrivateFilePath("/storage/emulated/0/Download/demo.scripting", pkg))
    }

    @Test
    fun `file URIs using symlinks to escape into app private directories are blocked`() {
        val sandbox = tempFolder.newFolder("uri_symlink_sandbox")
        val dataDir = File(sandbox, "app_data").apply { mkdirs() }
        val filesDir = File(dataDir, "files").apply { mkdirs() }
        val cacheDir = File(dataDir, "cache").apply { mkdirs() }
        val noBackupDir = File(dataDir, "no_backup").apply { mkdirs() }
        val codeCacheDir = File(dataDir, "code_cache").apply { mkdirs() }
        val runDir = File(filesDir, "run").apply { mkdirs() }
        val secretTokens = File(runDir, ".local-tokens").apply { writeText("""{"bridge":"top-secret"}""") }

        val publicDir = File(sandbox, "public_sdcard").apply { mkdirs() }
        val legitimateFile = File(publicDir, "demo.scripting").apply { writeText("console.log('hi')") }
        val outsideNonPublicDir = File(sandbox, "other_unlisted").apply { mkdirs() }
        val outsideNonPublicFile = File(outsideNonPublicDir, "other.scripting").apply { writeText("ok") }

        val leafSymlink = File(publicDir, "leaf_leak.scripting")
        Files.createSymbolicLink(leafSymlink.toPath(), secretTokens.toPath())

        val dirSymlink = File(publicDir, "dir_leak")
        Files.createSymbolicLink(dirSymlink.toPath(), filesDir.toPath())

        val relDirSymlink = File(publicDir, "rel_dir_leak")
        Files.createSymbolicLink(relDirSymlink.toPath(), File("../app_data/files").toPath())

        val danglingPrivateSymlink = File(publicDir, "dangling_leak.scripting")
        Files.createSymbolicLink(
            danglingPrivateSymlink.toPath(),
            File("/data/data/$pkg/files/run/.local-tokens").toPath()
        )

        val danglingDirSymlink = File(publicDir, "dangling_dir_leak")
        Files.createSymbolicLink(
            danglingDirSymlink.toPath(),
            File("/data/data/$pkg/files").toPath()
        )

        val privateDirs = listOf(dataDir, filesDir, cacheDir, noBackupDir, codeCacheDir)
        val publicRoots = listOf(publicDir)

        // Direct private file blocked
        val directPrivate = GrassBagBridgePlugin.validateIncomingContentUri(
            rawUri = "file://${secretTokens.absolutePath}",
            packageName = pkg,
            appPrivateDirs = privateDirs,
            allowedPublicFileRoots = publicRoots,
        )
        assertFalse(directPrivate.allowed)
        assertEquals("blocked_app_private_path", directPrivate.reason)

        // Leaf symlink to private file blocked
        val leafRes = GrassBagBridgePlugin.validateIncomingContentUri(
            rawUri = "file://${leafSymlink.absolutePath}",
            packageName = pkg,
            appPrivateDirs = privateDirs,
            allowedPublicFileRoots = publicRoots,
        )
        assertFalse(leafRes.allowed)
        assertEquals("symlink_file_blocked", leafRes.reason)
        assertTrue(GrassBagBridgePlugin.isAppPrivateFilePath(leafSymlink.absolutePath, pkg, privateDirs))

        // Directory symlink escaping into private filesDir blocked
        val dirEscapeRes = GrassBagBridgePlugin.validateIncomingContentUri(
            rawUri = "file://${File(dirSymlink, "run/.local-tokens").absolutePath}",
            packageName = pkg,
            appPrivateDirs = privateDirs,
            allowedPublicFileRoots = publicRoots,
        )
        assertFalse(dirEscapeRes.allowed)
        assertEquals("blocked_app_private_path", dirEscapeRes.reason)

        // Relative directory symlink escaping into private filesDir blocked
        val relEscapeRes = GrassBagBridgePlugin.validateIncomingContentUri(
            rawUri = "file://${File(relDirSymlink, "run/.local-tokens").absolutePath}",
            packageName = pkg,
            appPrivateDirs = privateDirs,
            allowedPublicFileRoots = publicRoots,
        )
        assertFalse(relEscapeRes.allowed)
        assertEquals("blocked_app_private_path", relEscapeRes.reason)

        // Dangling leaf symlink to /data/data/<pkg>/... blocked
        val danglingLeafRes = GrassBagBridgePlugin.validateIncomingContentUri(
            rawUri = "file://${danglingPrivateSymlink.absolutePath}",
            packageName = pkg,
            appPrivateDirs = privateDirs,
            allowedPublicFileRoots = publicRoots,
        )
        assertFalse(danglingLeafRes.allowed)
        assertEquals("symlink_file_blocked", danglingLeafRes.reason)

        // Dangling directory symlink to /data/data/<pkg>/files blocked
        val danglingDirRes = GrassBagBridgePlugin.validateIncomingContentUri(
            rawUri = "file://${File(danglingDirSymlink, "run/.local-tokens").absolutePath}",
            packageName = pkg,
            appPrivateDirs = privateDirs,
            allowedPublicFileRoots = publicRoots,
        )
        assertFalse(danglingDirRes.allowed)
        assertEquals("blocked_app_private_path", danglingDirRes.reason)

        // File outside configured public roots blocked
        val outsidePublicRes = GrassBagBridgePlugin.validateIncomingContentUri(
            rawUri = "file://${outsideNonPublicFile.absolutePath}",
            packageName = pkg,
            appPrivateDirs = privateDirs,
            allowedPublicFileRoots = publicRoots,
        )
        assertFalse(outsidePublicRes.allowed)
        assertEquals("outside_public_storage", outsidePublicRes.reason)

        // Directory path itself blocked
        val dirItselfRes = GrassBagBridgePlugin.validateIncomingContentUri(
            rawUri = "file://${publicDir.absolutePath}",
            packageName = pkg,
            appPrivateDirs = privateDirs,
            allowedPublicFileRoots = publicRoots,
        )
        assertFalse(dirItselfRes.allowed)

        // Legitimate regular file inside public external storage allowed
        val legitRes = GrassBagBridgePlugin.validateIncomingContentUri(
            rawUri = "file://${legitimateFile.absolutePath}",
            packageName = pkg,
            appPrivateDirs = privateDirs,
            allowedPublicFileRoots = publicRoots,
        )
        assertTrue("Expected legitimate public file to be allowed, got reason=${legitRes.reason}", legitRes.allowed)
    }

    // -------------------------------------------------------------------------
    // 3. Legitimate external content providers & user-initiated SAF flow
    // -------------------------------------------------------------------------

    @Test
    fun `legitimate external content providers and user SAF picker flows remain allowed`() {
        val allowedExternalUris = listOf(
            "content://com.android.providers.downloads.documents/document/msf%3A10000042",
            "content://com.google.android.apps.photos.contentprovider/-1/1/content%3A%2F%2Fmedia%2Fexternal%2Fimages%2Fmedia%2F42/ORIGINAL/NONE/image%2Fjpeg/12345",
            "content://com.android.externalstorage.documents/document/primary%3ADownload%2Fdemo.scripting",
            "content://com.tencent.mm.external.fileprovider/attachment/测试文件 (1).pdf",
            "content://0@com.android.providers.media.documents/document/image%3A42",
            "content://media/external/images/media/99?foo=bar",
        )

        for (uri in allowedExternalUris) {
            val untrustedRes = GrassBagBridgePlugin.validateIncomingContentUri(
                rawUri = uri,
                packageName = pkg,
                ownAuthorities = ownAuthorities,
                allowOwnDocumentsProvider = false,
            )
            assertTrue("Expected external URI to be allowed: $uri (reason=${untrustedRes.reason})", untrustedRes.allowed)

            val safRes = GrassBagBridgePlugin.validateIncomingContentUri(
                rawUri = uri,
                packageName = pkg,
                ownAuthorities = ownAuthorities,
                allowOwnDocumentsProvider = true,
            )
            assertTrue("Expected SAF external URI to be allowed: $uri (reason=${safRes.reason})", safRes.allowed)
        }

        // User-initiated SAF picker allows GrassBag's own DocumentsProvider (without userId@ prefix)
        val safOwnDocs = GrassBagBridgePlugin.validateIncomingContentUri(
            rawUri = "content://$pkg.documents/document/home:workspace/notes.md",
            packageName = pkg,
            ownAuthorities = ownAuthorities,
            allowOwnDocumentsProvider = true,
        )
        assertTrue("User SAF selection from own DocumentsProvider should remain allowed", safOwnDocs.allowed)

        // Defense-in-depth: even in SAF mode, own FileProvider, Shizuku, vdisp, userId@ownDocs, and private file:// stay blocked
        val safStillBlocked = listOf(
            "content://$pkg.fileprovider/gb_home/secret.txt",
            "content://0@$pkg.fileprovider/gb_home/secret.txt",
            "content://0@$pkg.documents/document/home:workspace/notes.md",
            "content://$pkg.shizuku/binder",
            "content://$pkg.vdisp.bridge/cmd",
            "file:///data/data/$pkg/files/run/.local-tokens",
        )
        for (uri in safStillBlocked) {
            val res = GrassBagBridgePlugin.validateIncomingContentUri(
                rawUri = uri,
                packageName = pkg,
                ownAuthorities = ownAuthorities,
                allowOwnDocumentsProvider = true,
            )
            assertFalse("Defense-in-depth must still block $uri in SAF mode", res.allowed)
        }
    }

    // -------------------------------------------------------------------------
    // 4. scripting.fun deep-link domain validation tightening
    // -------------------------------------------------------------------------

    @Test
    fun `isTrustedScriptingImportDeepLink accepts legitimate scripting links and rejects spoofs`() {
        // Accepted cases
        assertTrue(GrassBagBridgePlugin.isTrustedScriptingImportDeepLink("scripting", "import_scripts", ""))
        assertTrue(GrassBagBridgePlugin.isTrustedScriptingImportDeepLink("SCRIPTING", "open", "/demo"))
        assertTrue(GrassBagBridgePlugin.isTrustedScriptingImportDeepLink("https", "scripting.fun", "/import_scripts"))
        assertTrue(GrassBagBridgePlugin.isTrustedScriptingImportDeepLink("HTTPS", "SCRIPTING.FUN", "/IMPORT_SCRIPTS"))
        assertTrue(GrassBagBridgePlugin.isTrustedScriptingImportDeepLink("http", "scripting.fun", "/v1/import_scripts"))
        assertTrue(GrassBagBridgePlugin.isTrustedScriptingImportDeepLink("https", "app.scripting.fun", "/import_scripts"))
        assertTrue(GrassBagBridgePlugin.isTrustedScriptingImportDeepLink("https", "cdn.sub.scripting.fun", "/import_scripts"))

        // Rejected domain spoofs, wrong schemes, missing path, malformed hosts
        assertFalse(GrassBagBridgePlugin.isTrustedScriptingImportDeepLink("https", "scripting.fun.evil.com", "/import_scripts"))
        assertFalse(GrassBagBridgePlugin.isTrustedScriptingImportDeepLink("https", "scripting.fun.example.org", "/import_scripts"))
        assertFalse(GrassBagBridgePlugin.isTrustedScriptingImportDeepLink("https", "evilscripting.fun", "/import_scripts"))
        assertFalse(GrassBagBridgePlugin.isTrustedScriptingImportDeepLink("https", "evil-scripting.fun", "/import_scripts"))
        assertFalse(GrassBagBridgePlugin.isTrustedScriptingImportDeepLink("ftp", "scripting.fun", "/import_scripts"))
        assertFalse(GrassBagBridgePlugin.isTrustedScriptingImportDeepLink("javascript", "scripting.fun", "/import_scripts"))
        assertFalse(GrassBagBridgePlugin.isTrustedScriptingImportDeepLink("file", "scripting.fun", "/import_scripts"))
        assertFalse(GrassBagBridgePlugin.isTrustedScriptingImportDeepLink("https", "scripting.fun", "/other_page"))
        assertFalse(GrassBagBridgePlugin.isTrustedScriptingImportDeepLink("https", ".scripting.fun", "/import_scripts"))
        assertFalse(GrassBagBridgePlugin.isTrustedScriptingImportDeepLink("https", "a..scripting.fun", "/import_scripts"))
        assertFalse(GrassBagBridgePlugin.isTrustedScriptingImportDeepLink("https", "scripting.fun@evil.com", "/import_scripts"))
        assertFalse(GrassBagBridgePlugin.isTrustedScriptingImportDeepLink("https", "scripting.fun:443", "/import_scripts"))
        assertFalse(GrassBagBridgePlugin.isTrustedScriptingImportDeepLink(null, "scripting.fun", "/import_scripts"))
        assertFalse(GrassBagBridgePlugin.isTrustedScriptingImportDeepLink("https", null, "/import_scripts"))
        assertFalse(GrassBagBridgePlugin.isTrustedScriptingImportDeepLink("https", "scripting.fun", null))
        assertFalse(GrassBagBridgePlugin.isTrustedScriptingImportDeepLink("https", "scripting.fun\n", "/import_scripts"))
    }
}
