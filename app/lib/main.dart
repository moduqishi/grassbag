import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';

import 'data/grassbag_storage.dart';
import 'services/native_bridge.dart';
import 'state/app_state.dart';
import 'theme/android_glass_tuning.dart';
import 'theme/grassbag_glass.dart';
import 'theme/grassbag_theme.dart';
import 'ui/command/command_palette_shortcut.dart';
import 'ui/common/grassbag_sheets.dart';
import 'ui/onboarding/launch_splash_overlay.dart';
import 'ui/shell/grassbag_shell.dart';
import 'ui_adapter/ui_adapter.dart';

SystemUiOverlayStyle _systemOverlayStyleFor(bool isDark) {
  return SystemUiOverlayStyle(
    statusBarColor: Colors.transparent,
    systemNavigationBarColor: Colors.transparent,
    systemNavigationBarDividerColor: Colors.transparent,
    systemStatusBarContrastEnforced: false,
    systemNavigationBarContrastEnforced: false,
    statusBarIconBrightness: isDark ? Brightness.light : Brightness.dark,
    statusBarBrightness: isDark ? Brightness.dark : Brightness.light,
    systemNavigationBarIconBrightness: isDark ? Brightness.light : Brightness.dark,
  );
}

bool _liquidGlassInitialized = false;

void _ensureLiquidGlassInitialized({
  GrassBagGlassTier tier = GrassBagGlassTier.liquid,
}) {
  if (_liquidGlassInitialized) return;
  if (WidgetsBinding.instance is! WidgetsFlutterBinding) return;
  _liquidGlassInitialized = true;
  // `LiquidGlassWidgets.initialize()` performs ONLY async `FragmentProgram.fromAsset()` disk I/O
  // (zero GPU stall). Start it immediately without an artificial 200ms timer, and skip premium
  // refraction shader warmup when the user is on the `frosted` tier!
  final warmUpMode =
      tier == GrassBagGlassTier.frosted ? GlassWarmUpMode.never : GlassWarmUpMode.auto;
  unawaited(KyantLiquidGlassEngine.warmUp().catchError((_) => null));
  unawaited(
    LiquidGlassWidgets.initialize(
      warmUpMode: warmUpMode,
      enablePerformanceMonitor: false,
    ).catchError((_) {}),
  );
}

/// Strips ambient screen-level `MediaQuery.padding` (status bar & gesture/nav bar insets)
/// from all automatically-constructed scrollbars so interior horizontal/vertical scrollbars
/// inside cards, code blocks, tables, and sheets never shift upward onto text.
class GrassBagScrollBehavior extends MaterialScrollBehavior {
  const GrassBagScrollBehavior();

  @override
  Widget buildScrollbar(BuildContext context, Widget child, ScrollableDetails details) {
    // ScrollableState supplies its own context here. Reading MediaQuery.of
    // from that context would recreate the ScrollPosition on every IME tick
    // and lose the previous dimensions needed for same-frame anchoring.
    // Only the scrollbar subtree should depend on the stripped padding.
    return Builder(
      builder: (inner) => MediaQuery.removePadding(
        context: inner,
        removeTop: true,
        removeBottom: true,
        removeLeft: true,
        removeRight: true,
        child: super.buildScrollbar(inner, child, details),
      ),
    );
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (!kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS)) {
    // Smoothly align touch input sampling (240Hz/300Hz) with 120Hz/144Hz display VSYNC frames.
    GestureBinding.instance.resamplingEnabled = true;
    // Cap decoded image bitmap memory on mobile (default is 1000 images / 100 MiB) so long
    // chats with pasted photos/deliverables never accumulate VRAM/RAM pressure or GC stalls.
    PaintingBinding.instance.imageCache.maximumSize = 80;
    PaintingBinding.instance.imageCache.maximumSizeBytes = 48 * 1024 * 1024;
  }
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  // Preload lightweight SharedPreferences + warm Startup Snapshot in ONE parallel pass
  // before Frame 0 so the OS splash lifts directly into the user's exact theme/accent/glassTier
  // AND warm sessions/models snapshot with zero post-splash flash!
  // Guard the entire pre-runApp bootstrap with try/catch so a malformed cache or transient
  // platform-channel failure can NEVER prevent `runApp()` from rendering Frame 0.
  final platformDark =
      ui.PlatformDispatcher.instance.platformBrightness == Brightness.dark;
  bool initialDark = platformDark;
  GrassBagGlassTier initialGlassTier = GrassBagGlassTier.liquid;
  try {
    final startupBundle = await GrassBagStorage.instance.preloadStartupBundle();
    final preloaded = startupBundle.prefs;
    if (preloaded != null) {
      if (preloaded['useAppleNativeUi'] is bool) {
        GrassBagAppleNativeUi.enabled.value = preloaded['useAppleNativeUi'] as bool;
      }
      GrassBagController.preloadedInitialPrefs = preloaded;
      final hasExplicitDark = preloaded['isDark'] is bool;
      initialDark = hasExplicitDark ? preloaded['isDark'] as bool : platformDark;
      final accentName = preloaded['accent']?.toString();
      final savedAccent = GrassBagAccent.values.firstWhere(
        (a) => a.name == accentName,
        orElse: () => GrassBagAccent.teal,
      );
      final tierName = preloaded['glassTier']?.toString();
      if (tierName != null) {
        initialGlassTier = GrassBagGlassTier.values.firstWhere(
          (g) => g.name == tierName,
          orElse: () => GrassBagGlassTier.liquid,
        );
      }
      final resolved = GrassBagTokens.resolve(
        savedAccent,
        initialDark ? Brightness.dark : Brightness.light,
      );
      unawaited(
        GrassBagNativeBridge.instance.syncThemeMode(
          initialDark,
          accentPrimary: resolved.primary.toARGB32(),
          accentHi: resolved.primaryHi.toARGB32(),
          bgSolid: resolved.bgSolid.toARGB32(),
          followSystemTheme: !hasExplicitDark,
          activeHostId: preloaded['activeHostId']?.toString(),
        ),
      );
    } else {
      final resolved = GrassBagTokens.resolve(
        GrassBagAccent.teal,
        initialDark ? Brightness.dark : Brightness.light,
      );
      unawaited(
        GrassBagNativeBridge.instance.syncThemeMode(
          initialDark,
          accentPrimary: resolved.primary.toARGB32(),
          accentHi: resolved.primaryHi.toARGB32(),
          bgSolid: resolved.bgSolid.toARGB32(),
          followSystemTheme: true,
        ),
      );
    }
    final preloadedHosts = startupBundle.savedHosts;
    if (preloadedHosts != null) {
      GrassBagController.preloadedInitialHosts = preloadedHosts;
    }
    final preloadedContexts = startupBundle.hostContexts;
    if (preloadedContexts != null) {
      GrassBagController.preloadedInitialHostContexts = preloadedContexts;
    }
    final preloadedSnapshot = startupBundle.startupSnapshot;
    if (preloadedSnapshot != null) {
      GrassBagController.preloadedInitialStartupSnapshot = preloadedSnapshot;
    }
  } catch (e) {
    debugPrint('[GrassBag] preloadStartupBundle fallback: $e');
  }
  SystemChrome.setSystemUIOverlayStyle(_systemOverlayStyleFor(initialDark));

  // Start async FragmentProgram asset loading immediately (pure non-blocking disk I/O, zero
  // GPU stall) so shaders are already ready by the time GrassBagShell mounts!
  if (initialGlassTier != GrassBagGlassTier.solid) {
    _ensureLiquidGlassInitialized(tier: initialGlassTier);
  }

  runApp(
    const ProviderScope(
      child: GrassBagApp(),
    ),
  );
}

class GrassBagApp extends ConsumerStatefulWidget {
  const GrassBagApp({super.key, this.skipLaunchGate = false});

  final bool skipLaunchGate;

  @override
  ConsumerState<GrassBagApp> createState() => _GrassBagAppState();
}

class _GrassBagAppState extends ConsumerState<GrassBagApp>
    with WidgetsBindingObserver {
  bool? _lastOverlayDark;
  final _miniAppWindow = MiniAppHomeObserver();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    GrassBagAppleNativeUi.ensureMacWindowTracking();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangePlatformBrightness() {
    ref.read(appProvider.notifier).syncSystemBrightness(
          ui.PlatformDispatcher.instance.platformBrightness,
        );
  }

  @override
  void didChangeAccessibilityFeatures() {
    if (mounted) {
      setState(() {});
    }
  }

  @override
  void didHaveMemoryPressure() {
    super.didHaveMemoryPressure();
    ref.read(appProvider.notifier).handleMemoryPressure(severe: true);
  }

  void _syncSystemOverlay(bool isDark) {
    if (_lastOverlayDark == isDark) return;
    _lastOverlayDark = isDark;
    SystemChrome.setSystemUIOverlayStyle(_systemOverlayStyleFor(isDark));
  }

  @override
  Widget build(BuildContext context) {
    final accent = ref.watch(appProvider.select((s) => s.accent));
    final isDark = ref.watch(appProvider.select((s) => s.isDark));
    final glassTier = ref.watch(appProvider.select((s) => s.glassTier));
    final thermalLevel = ref.watch(
      appProvider.select((s) => s.effectiveThermalReliefLevel),
    );
    final effectiveGlassTier = GrassBagGlassConfig.applyThermalRelief(
      glassTier,
      levelOverride: thermalLevel,
    );
    final glassOpticalStrength =
        ref.watch(appProvider.select((s) => s.glassOpticalStrength));
    _syncSystemOverlay(isDark);
    if (effectiveGlassTier != GrassBagGlassTier.solid && !_liquidGlassInitialized) {
      _ensureLiquidGlassInitialized(tier: effectiveGlassTier);
    }

    final accessibility = ui.PlatformDispatcher.instance.accessibilityFeatures;
    final platformHighContrast = accessibility.highContrast;
    final lightTokens = GrassBagTokens.resolve(
      accent,
      Brightness.light,
      highContrast: platformHighContrast,
    );
    final darkTokens = GrassBagTokens.resolve(
      accent,
      Brightness.dark,
      highContrast: platformHighContrast,
    );
    final activeTheme = (isDark ? darkTokens : lightTokens).toMaterialTheme();
    final overlayStyle = _systemOverlayStyleFor(isDark);

    return GrassBagUiAdapterScope(
      backend: FlutterImpellerUiBackend.instance,
      child: GrassBagGlassTierScope(
        tier: effectiveGlassTier,
        thermalLevel: thermalLevel,
        opticalStrength: glassOpticalStrength,
        child: LiquidGlassWidgets.wrap(
          brightnessResolver: Theme.maybeBrightnessOf,
          theme: GrassBagGlassConfig.themeDataFor(
            lightTokens,
            darkTokens,
            effectiveGlassTier,
            opticalStrength: glassOpticalStrength,
          ),
          child: AnnotatedRegion<SystemUiOverlayStyle>(
            value: overlayStyle,
            child: MaterialApp(
              navigatorKey: grassBagNavigatorKey,
              navigatorObservers: [_miniAppWindow],
              title: 'GrassBag',
              debugShowCheckedModeBanner: false,
              scrollBehavior: const GrassBagScrollBehavior(),
              theme: activeTheme,
              darkTheme: activeTheme,
              themeMode: isDark ? ThemeMode.dark : ThemeMode.light,
              // Instant appearance/accent switching (matching native iOS/macOS) eliminates
              // AnimatedTheme's mid-lerp `t = 0.5` `isDark` boolean flip flash across Liquid Glass shaders!
              themeAnimationDuration: Duration.zero,
              builder: (context, child) {
                return GlassAccessibilityScope(
                  child: Builder(
                    builder: (ctx) {
                      final a11y = GlassAccessibilityData.of(ctx);
                      final highContrast = MediaQuery.highContrastOf(ctx);
                      final forceSolid = highContrast || a11y.reduceTransparency;
                      final host = CommandPaletteShortcutHost(
                        navigatorKey: grassBagNavigatorKey,
                        child: GbPageRoot(
                          child: GrassBagGlobalToastHost(
                            child: child ?? const SizedBox.shrink(),
                          ),
                        ),
                      );
                      if (!forceSolid) {
                        if (!GrassBagGlassConfig.useKyantLiquidEngine) return host;
                        return Consumer(
                          child: host,
                          builder: (context, ref, child) => AndroidGlassTuningScope(
                            value: effectiveGlassTier == GrassBagGlassTier.liquid
                                ? ref.watch(appProvider.select((s) => s.androidGlassTuning))
                                : AndroidGlassTuning.defaults,
                            child: child!,
                          ),
                        );
                      }
                      // Route OS High Contrast / Reduce Transparency cleanly to `solid`
                      // BEFORE `AdaptiveGlass` runs its white-washing fallback slab on Dark mode,
                      // and elevate token border/text contrast when High Contrast is active.
                      final hcLight = GrassBagTokens.resolve(
                        accent,
                        Brightness.light,
                        highContrast: highContrast,
                      );
                      final hcDark = GrassBagTokens.resolve(
                        accent,
                        Brightness.dark,
                        highContrast: highContrast,
                      );
                      Widget wrapped = GrassBagGlassTierScope(
                        tier: GrassBagGlassTier.solid,
                        child: GlassTheme(
                          data: GrassBagGlassConfig.themeDataFor(
                            hcLight,
                            hcDark,
                            GrassBagGlassTier.solid,
                          ),
                          child: host,
                        ),
                      );
                      if (highContrast && !platformHighContrast) {
                        wrapped = Theme(
                          data: (isDark ? hcDark : hcLight).toMaterialTheme(),
                          child: wrapped,
                        );
                      }
                      return wrapped;
                    },
                  ),
                );
              },
              home: widget.skipLaunchGate ? const GrassBagShell() : const GrassBagAppGate(),
            ),
          ),
        ),
      ),
    );
  }
}
