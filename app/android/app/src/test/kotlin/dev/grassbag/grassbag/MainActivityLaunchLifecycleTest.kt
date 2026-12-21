package dev.grassbag.grassbag

import android.content.Intent
import android.view.SurfaceHolder
import android.view.View
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.lang.reflect.Proxy
import java.util.concurrent.atomic.AtomicInteger

class MainActivityLaunchLifecycleTest {

    private fun fakeSurfaceHolder(): SurfaceHolder =
        Proxy.newProxyInstance(
            SurfaceHolder::class.java.classLoader,
            arrayOf(SurfaceHolder::class.java)
        ) { _, method, _ ->
            when (method.returnType) {
                Boolean::class.javaPrimitiveType -> false
                Int::class.javaPrimitiveType -> 0
                else -> null
            }
        } as SurfaceHolder

    @Test
    fun `MainActivity never installs a blocking OnPreDrawListener onCreate`() {
        assertFalse(
            "Blocking OnPreDrawListener stalls Android 13-16 BLASTSyncEngine & OEM Shell Transitions",
            LaunchLifecyclePolicy.shouldHoldPreDrawOnCreate()
        )
    }

    @Test
    fun `home navigation uses standard ACTION_MAIN CATEGORY_HOME intent with NEW_TASK`() {
        val spec = LaunchLifecyclePolicy.homeNavigationIntentSpec()
        assertEquals(Intent.ACTION_MAIN, spec.action)
        assertEquals(Intent.CATEGORY_HOME, spec.category)
        assertEquals(Intent.FLAG_ACTIVITY_NEW_TASK, spec.flags)
    }

    @Test
    fun `manifest disables predictive back callback opt-in so root double-back avoids ColorOS transition clash`() {
        val manifestCandidates = listOf(
            File("src/main/AndroidManifest.xml"),
            File("app/src/main/AndroidManifest.xml"),
            File("app/android/app/src/main/AndroidManifest.xml")
        )
        val manifest = manifestCandidates.firstOrNull { it.isFile }
        assertTrue("AndroidManifest.xml should be discoverable from unit test cwd", manifest != null)
        val text = manifest!!.readText(Charsets.UTF_8)
        assertTrue(
            "AndroidManifest.xml must explicitly opt out of predictive back callback on targetSdk 36",
            text.contains("android:enableOnBackInvokedCallback=\"false\"")
        )
        assertFalse(
            "AndroidManifest.xml must not enable predictive back callback while root PopScope intercepts Back",
            text.contains("android:enableOnBackInvokedCallback=\"true\"")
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
    fun `onNewIntent only restores FlutterView visibility when Activity is already started`() {
        assertFalse(
            "Stopped Activity must wait for onStart() so SurfaceView is not recreated while paused",
            LaunchLifecyclePolicy.shouldRestoreVisibilityOnNewIntent(isActivityStarted = false)
        )
        assertTrue(
            LaunchLifecyclePolicy.shouldRestoreVisibilityOnNewIntent(isActivityStarted = true)
        )
    }

    @Test
    fun `FlutterView visibility guard restores GONE or INVISIBLE views on resume`() {
        assertFalse(LaunchLifecyclePolicy.shouldRestoreFlutterViewVisibility(View.VISIBLE))
        assertTrue(LaunchLifecyclePolicy.shouldRestoreFlutterViewVisibility(View.INVISIBLE))
        assertTrue(LaunchLifecyclePolicy.shouldRestoreFlutterViewVisibility(View.GONE))
    }

    @Test
    fun `refresh rate application waits for Flutter UI and Shell Transition settle window`() {
        assertEquals(
            LaunchLifecyclePolicy.DEFERRED_REFRESH_APPLY_MS,
            LaunchLifecyclePolicy.refreshRateApplyDelayMs(
                flutterUiReady = false,
                elapsedSinceForegroundMs = 1_000L
            )
        )
        assertEquals(
            LaunchLifecyclePolicy.DEFERRED_REFRESH_APPLY_MS - 100L,
            LaunchLifecyclePolicy.refreshRateApplyDelayMs(
                flutterUiReady = true,
                elapsedSinceForegroundMs = 100L
            )
        )
        assertEquals(
            0L,
            LaunchLifecyclePolicy.refreshRateApplyDelayMs(
                flutterUiReady = true,
                elapsedSinceForegroundMs = LaunchLifecyclePolicy.DEFERRED_REFRESH_APPLY_MS
            )
        )
        assertEquals(
            0L,
            LaunchLifecyclePolicy.refreshRateApplyDelayMs(flutterUiReady = true)
        )

        assertTrue(
            LaunchLifecyclePolicy.shouldApplyDisplayRefreshRate(
                isResumed = true,
                isFinishing = false,
                isDestroyed = false,
                hasWindowFocus = true,
                flutterUiReady = true
            )
        )
        assertFalse(
            LaunchLifecyclePolicy.shouldApplyDisplayRefreshRate(
                isResumed = true,
                isFinishing = false,
                isDestroyed = false,
                hasWindowFocus = true,
                flutterUiReady = false
            )
        )
        assertFalse(
            LaunchLifecyclePolicy.shouldApplyDisplayRefreshRate(
                isResumed = false,
                isFinishing = false,
                isDestroyed = false,
                hasWindowFocus = true,
                flutterUiReady = true
            )
        )
        assertFalse(
            LaunchLifecyclePolicy.shouldApplyDisplayRefreshRate(
                isResumed = true,
                isFinishing = true,
                isDestroyed = false,
                hasWindowFocus = true,
                flutterUiReady = true
            )
        )
        assertFalse(
            LaunchLifecyclePolicy.shouldApplyDisplayRefreshRate(
                isResumed = true,
                isFinishing = false,
                isDestroyed = true,
                hasWindowFocus = true,
                flutterUiReady = true
            )
        )
        assertFalse(
            LaunchLifecyclePolicy.shouldApplyDisplayRefreshRate(
                isResumed = true,
                isFinishing = false,
                isDestroyed = false,
                hasWindowFocus = false,
                flutterUiReady = true
            )
        )
    }

    @Test
    fun `BoundedSurfaceRedrawCallback completes once on normal frame and cancels safety timer`() {
        var scheduledTask: Runnable? = null
        var scheduledDelayMs = -1L
        var cancelledCount = 0
        var capturedDelegateFinish: Runnable? = null

        val delegate = object : SurfaceHolder.Callback2 {
            override fun surfaceCreated(holder: SurfaceHolder) {}
            override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {}
            override fun surfaceDestroyed(holder: SurfaceHolder) {}
            override fun surfaceRedrawNeeded(holder: SurfaceHolder) {}
            override fun surfaceRedrawNeededAsync(holder: SurfaceHolder, drawingFinished: Runnable) {
                capturedDelegateFinish = drawingFinished
            }
        }

        val guard = BoundedSurfaceRedrawCallback(
            delegate = delegate,
            scheduleTimeout = { delayMs, task ->
                scheduledDelayMs = delayMs
                scheduledTask = task
            },
            cancelTimeout = { cancelledCount++ }
        )

        val finishRuns = AtomicInteger(0)
        guard.surfaceRedrawNeededAsync(fakeSurfaceHolder()) { finishRuns.incrementAndGet() }
        assertEquals(LaunchLifecyclePolicy.SURFACE_REDRAW_SYNC_TIMEOUT_MS, scheduledDelayMs)
        assertEquals(0, finishRuns.get())

        // Normal fast Flutter frame completes finishDrawing and cancels timer.
        capturedDelegateFinish!!.run()
        assertEquals(1, finishRuns.get())
        assertEquals(1, cancelledCount)

        // Late timer firing or duplicate flush must be idempotent (never run twice).
        scheduledTask!!.run()
        guard.flushPendingRedrawSync()
        assertEquals(1, finishRuns.get())
    }

    @Test
    fun `BoundedSurfaceRedrawCallback unblocks BLASTSyncEngine when Flutter drops finishDrawing`() {
        var scheduledTask: Runnable? = null
        val delegate = object : SurfaceHolder.Callback2 {
            override fun surfaceCreated(holder: SurfaceHolder) {}
            override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {}
            override fun surfaceDestroyed(holder: SurfaceHolder) {}
            override fun surfaceRedrawNeeded(holder: SurfaceHolder) {}
            override fun surfaceRedrawNeededAsync(holder: SurfaceHolder, drawingFinished: Runnable) {
                // Simulates Flutter 3.41 SurfaceHolderCallbackCompat returning early when flutterRenderer == null.
            }
        }

        val guard = BoundedSurfaceRedrawCallback(
            delegate = delegate,
            scheduleTimeout = { _, task -> scheduledTask = task },
            cancelTimeout = {}
        )

        val finishRuns = AtomicInteger(0)
        guard.surfaceRedrawNeededAsync(fakeSurfaceHolder()) { finishRuns.incrementAndGet() }
        assertEquals(0, finishRuns.get())

        // Bounded deadline guarantees ViewRootImpl finishDrawing runs even if Flutter never notifies.
        scheduledTask!!.run()
        assertEquals(1, finishRuns.get())
    }

    @Test
    fun `BoundedSurfaceRedrawCallback flushes pending sync on surfaceDestroyed and supersedes prior sync`() {
        var destroyedForwarded = false
        val delegate = object : SurfaceHolder.Callback2 {
            override fun surfaceCreated(holder: SurfaceHolder) {}
            override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {}
            override fun surfaceDestroyed(holder: SurfaceHolder) {
                destroyedForwarded = true
            }
            override fun surfaceRedrawNeeded(holder: SurfaceHolder) {}
            override fun surfaceRedrawNeededAsync(holder: SurfaceHolder, drawingFinished: Runnable) {
                // Intentionally stays pending until surface teardown or superseding sync.
            }
        }

        val guard = BoundedSurfaceRedrawCallback(
            delegate = delegate,
            scheduleTimeout = { _, _ -> },
            cancelTimeout = {}
        )

        val firstRuns = AtomicInteger(0)
        val secondRuns = AtomicInteger(0)
        val holder = fakeSurfaceHolder()

        guard.surfaceRedrawNeededAsync(holder) { firstRuns.incrementAndGet() }
        // A second redraw sync supersedes and immediately completes the first.
        guard.surfaceRedrawNeededAsync(holder) { secondRuns.incrementAndGet() }
        assertEquals(1, firstRuns.get())
        assertEquals(0, secondRuns.get())

        // Tearing down the surface flushes the pending second sync immediately.
        guard.surfaceDestroyed(holder)
        assertTrue(destroyedForwarded)
        assertEquals(1, secondRuns.get())
    }
}
