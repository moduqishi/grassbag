package dev.grassbag.grassbag

import android.app.Application

/**
 * Custom Application entrypoint that initializes SafetyGate, AdbPrivilegeController
 * (including live Accessibility auto-heal watchdog & saved-keypair wireless ADB auto-connect),
 * and kicks off off-main-thread local container prewarming ahead of MainActivity.onCreate.
 */
class GrassBagApplication : Application() {
    override fun onCreate() {
        super.onCreate()
        runCatching { SafetyGate.init(this) }
        runCatching { AdbPrivilegeController.init(this) }
        RuntimeController.prewarmInBackground(this)
    }
}
