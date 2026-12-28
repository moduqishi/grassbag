package dev.grassbag.grassbag

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

class AuthWebBrowserBridgeTest {

    @Test
    fun `validateAuthBrowserUrl allows only clean http and https URLs`() {
        assertEquals(
            "https://hermes.example.com/auth/native/authorize?client_id=grassbag",
            GrassBagBridgePlugin.validateAuthBrowserUrl(
                "  https://hermes.example.com/auth/native/authorize?client_id=grassbag  ",
            ),
        )
        assertEquals(
            "http://192.168.1.20:9120/auth/native/authorize",
            GrassBagBridgePlugin.validateAuthBrowserUrl(
                "http://192.168.1.20:9120/auth/native/authorize",
            ),
        )
        assertEquals(
            "HTTPS://PORTAL.NOUSRESEARCH.COM/oauth",
            GrassBagBridgePlugin.validateAuthBrowserUrl(
                "HTTPS://PORTAL.NOUSRESEARCH.COM/oauth",
            ),
        )
    }

    @Test
    fun `validateAuthBrowserUrl blocks dangerous schemes control chars and malformed inputs`() {
        val blocked = listOf(
            "",
            "   ",
            "javascript:alert(1)",
            "file:///etc/passwd",
            "content://com.android.providers/secrets",
            "intent://scan/#Intent;scheme=zxing;end",
            "data:text/html,<script>alert(1)</script>",
            "grassbag://auth?code=123",
            "https://hermes.example.com/path with spaces",
            "https://hermes.example.com/path\r\nInjected: 1",
            "https://hermes.example.com/\u0000null",
            "https://",
            "http:///only-path",
        )
        for (raw in blocked) {
            assertNull("Expected URL to be blocked: $raw", GrassBagBridgePlugin.validateAuthBrowserUrl(raw))
        }
    }

    @Test
    fun `AndroidManifest registers grassbag auth deep link alongside pair scheme`() {
        val manifest = listOf(
            File("src/main/AndroidManifest.xml"),
            File("app/src/main/AndroidManifest.xml"),
            File("app/android/app/src/main/AndroidManifest.xml"),
        ).firstOrNull { it.isFile }
        assertNotNull("Expected AndroidManifest.xml to be present for JVM contract test", manifest)
        val xml = manifest!!.readText()
        assertTrue(
            "Expected grassbag://pair deep link in AndroidManifest.xml",
            xml.contains("""android:scheme="grassbag"""") && xml.contains("""android:host="pair""""),
        )
        assertTrue(
            "Expected grassbag://auth deep link in AndroidManifest.xml",
            xml.contains("""android:scheme="grassbag"""") && xml.contains("""android:host="auth""""),
        )
    }

    @Test
    fun `buildAuthBrowserIntent keeps Custom Tab in GrassBag task by default to avoid loopback freeze`() {
        val pluginSource = listOf(
            File("src/main/kotlin/dev/grassbag/grassbag/GrassBagBridgePlugin.kt"),
            File("app/src/main/kotlin/dev/grassbag/grassbag/GrassBagBridgePlugin.kt"),
            File("app/android/app/src/main/kotlin/dev/grassbag/grassbag/GrassBagBridgePlugin.kt"),
        ).firstOrNull { it.isFile }
        assertNotNull("Expected GrassBagBridgePlugin.kt to exist", pluginSource)
        val src = pluginSource!!.readText()
        assertTrue(
            "Expected launchInNewTask default false on buildAuthBrowserIntent",
            src.contains("launchInNewTask: Boolean = false"),
        )
        assertTrue(
            "Expected auth.openWebBrowser to launch in current task first before NEW_TASK fallback",
            src.contains("buildAuthBrowserIntent(uri, launchInNewTask = false)") &&
                src.contains("buildAuthBrowserIntent(uri, launchInNewTask = true)"),
        )
    }
}
