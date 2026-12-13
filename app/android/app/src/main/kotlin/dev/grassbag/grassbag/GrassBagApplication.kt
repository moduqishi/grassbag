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
        // The receiver is enabled only on API 28+. Restoring launcher
        // views must never start a container, foreground engine or watchdog.
        if (android.os.Build.VERSION.SDK_INT >= 28 &&
            Application.getProcessName() == "$packageName:mini_cards") return
        runCatching { SafetyGate.init(this) }
        runCatching { AdbPrivilegeController.init(this) }
        RuntimeController.prewarmInBackground(this)
    }
}
