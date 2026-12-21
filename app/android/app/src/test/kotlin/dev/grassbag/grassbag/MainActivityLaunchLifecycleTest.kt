package dev.grassbag.grassbag

import android.content.Intent
import android.view.View
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class MainActivityLaunchLifecycleTest {

    @Test
    fun `MainActivity never installs a blocking OnPreDrawListener onCreate`() {
        assertFalse(
            "Blocking OnPreDrawListener stalls Android 13-16 BLASTSyncEngine & OEM Shell Transitions",
            LaunchLifecyclePolicy.shouldHoldPreDrawOnCreate()
        )
    }

    @Test
    fun `duplicate launcher guard finishes only non-root launcher or brought-to-front instances`() {
        // Normal root launch: never finish.
        assertFalse(
            LaunchLifecyclePolicy.shouldFinishDuplicateLauncherInstance(
                isTaskRoot = true,
                action = Intent.ACTION_MAIN,
                hasLauncherCategory = true,
                flags = 0
            )
        )
        assertFalse(
            LaunchLifecyclePolicy.shouldFinishDuplicateLauncherInstance(
                isTaskRoot = true,
                action = Intent.ACTION_MAIN,
                hasLauncherCategory = true,
                flags = Intent.FLAG_ACTIVITY_BROUGHT_TO_FRONT
            )
        )

        // Duplicate non-root launcher relaunch (e.g., APK installer "Open" -> Home -> desktop icon): finish.
        assertTrue(
            LaunchLifecyclePolicy.shouldFinishDuplicateLauncherInstance(
                isTaskRoot = false,
                action = Intent.ACTION_MAIN,
                hasLauncherCategory = true,
                flags = 0
            )
        )
        assertTrue(
            LaunchLifecyclePolicy.shouldFinishDuplicateLauncherInstance(
                isTaskRoot = false,
                action = null,
                hasLauncherCategory = false,
                flags = Intent.FLAG_ACTIVITY_BROUGHT_TO_FRONT
            )
        )

        // Legitimate external share / deep-link / shortcut wake intents on non-root stack: keep alive.
        assertFalse(
            LaunchLifecyclePolicy.shouldFinishDuplicateLauncherInstance(
                isTaskRoot = false,
                action = Intent.ACTION_SEND,
                hasLauncherCategory = false,
                flags = 0
            )
        )
        assertFalse(
            LaunchLifecyclePolicy.shouldFinishDuplicateLauncherInstance(
                isTaskRoot = false,
                action = Intent.ACTION_VIEW,
                hasLauncherCategory = false,
                flags = 0
            )
        )
        assertFalse(
            LaunchLifecyclePolicy.shouldFinishDuplicateLauncherInstance(
                isTaskRoot = false,
                action = MiniAppHome.WAKE,
                hasLauncherCategory = false,
                flags = 0
            )
        )
    }

    @Test
    fun `FlutterView visibility guard restores GONE or INVISIBLE views on resume`() {
        assertFalse(LaunchLifecyclePolicy.shouldRestoreFlutterViewVisibility(View.VISIBLE))
        assertTrue(LaunchLifecyclePolicy.shouldRestoreFlutterViewVisibility(View.INVISIBLE))
        assertTrue(LaunchLifecyclePolicy.shouldRestoreFlutterViewVisibility(View.GONE))
    }

    @Test
    fun `refresh rate application defers until Flutter UI is ready and requires active focused state`() {
        assertEquals(0L, LaunchLifecyclePolicy.refreshRateApplyDelayMs(flutterUiReady = true))
        assertEquals(
            LaunchLifecyclePolicy.DEFERRED_REFRESH_APPLY_MS,
            LaunchLifecyclePolicy.refreshRateApplyDelayMs(flutterUiReady = false)
        )

        assertTrue(
            LaunchLifecyclePolicy.shouldApplyDisplayRefreshRate(
                isResumed = true,
                isFinishing = false,
                isDestroyed = false,
                hasWindowFocus = true
            )
        )
        assertFalse(
            LaunchLifecyclePolicy.shouldApplyDisplayRefreshRate(
                isResumed = false,
                isFinishing = false,
                isDestroyed = false,
                hasWindowFocus = true
            )
        )
        assertFalse(
            LaunchLifecyclePolicy.shouldApplyDisplayRefreshRate(
                isResumed = true,
                isFinishing = true,
                isDestroyed = false,
                hasWindowFocus = true
            )
        )
        assertFalse(
            LaunchLifecyclePolicy.shouldApplyDisplayRefreshRate(
                isResumed = true,
                isFinishing = false,
                isDestroyed = true,
                hasWindowFocus = true
            )
        )
        assertFalse(
            LaunchLifecyclePolicy.shouldApplyDisplayRefreshRate(
                isResumed = true,
                isFinishing = false,
                isDestroyed = false,
                hasWindowFocus = false
            )
        )
    }
}
