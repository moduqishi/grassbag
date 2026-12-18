# Keep GrassBag Android components & Flutter native bridge classes intact under R8/ProGuard.
-keep class dev.grassbag.grassbag.GrassBagAccessibilityService { *; }
-keep class dev.grassbag.grassbag.GrassBagEngineService { *; }
-keep class dev.grassbag.grassbag.MainActivity { *; }
-keep class dev.grassbag.grassbag.GrassBagBridgePlugin { *; }
-keep class dev.grassbag.grassbag.SafetyGate { *; }
-keep class dev.grassbag.grassbag.RuntimeController { *; }
-keep class dev.grassbag.grassbag.PhoneControlDaemon { *; }
-keep class dev.grassbag.grassbag.DroidBridgeDaemon { *; }
-keep class dev.grassbag.grassbag.AdbPrivilegeController { *; }
-keep class dev.grassbag.grassbag.GrassBagNotificationActionReceiver { *; }
-keep interface dev.grassbag.grassbag.IPrivilegedVirtualDisplayHost { *; }
-keep class dev.grassbag.grassbag.IPrivilegedVirtualDisplayHost$* { *; }
-keep class dev.grassbag.grassbag.PrivilegedVirtualDisplayCore { *; }
-keep class dev.grassbag.grassbag.PrivilegedVirtualDisplayService { *; }
-keep class dev.grassbag.grassbag.PrivilegedVirtualDisplayMain { *; }
-keep class dev.grassbag.grassbag.PrivilegedDisplayBridgeProvider { *; }
-keep class rikka.shizuku.** { *; }
-keep class moe.shizuku.** { *; }
-keepclassmembers class io.flutter.embedding.android.FlutterActivity {
    io.flutter.embedding.android.FlutterActivityAndFragmentDelegate delegate;
}
-keepclassmembers class io.flutter.embedding.android.FlutterActivityAndFragmentDelegate {
    android.view.ViewTreeObserver$OnPreDrawListener activePreDrawListener;
    io.flutter.embedding.android.FlutterView flutterView;
}
