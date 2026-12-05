import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';

import 'data/grassbag_storage.dart';
import 'services/native_bridge.dart';
import 'state/app_state.dart';
import 'theme/grassbag_glass.dart';
import 'theme/grassbag_theme.dart';
import 'ui/common/grassbag_sheets.dart';
import 'ui/onboarding/launch_splash_overlay.dart';
import 'ui/shell/grassbag_shell.dart';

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
  unawaited(
    LiquidGlassWidgets.initialize(
      warmUpMode: warmUpMode,
      enablePerformanceMonitor: false,
    ).catchError((_) {}),
  );
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  // Preload ONLY tiny SharedPreferences (~1-3ms) before Frame 0 so the OS splash lifts
  // directly into GrassBagShell (for returning users) with exact saved theme/host polarity,
  // while GLSL shader compilation warms up AFTER Frame 0 is already visible!
  final results = await Future.wait<Object?>([
    GrassBagStorage.instance.loadPrefs(),
    GrassBagStorage.instance.loadSavedHosts(),
  ]);
  final platformDark =
      ui.PlatformDispatcher.instance.platformBrightness == Brightness.dark;
  final preloaded = results[0];
  final bool initialDark;
  GrassBagGlassTier initialGlassTier = GrassBagGlassTier.liquid;
  if (preloaded is Map<String, dynamic>) {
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
    initialDark = platformDark;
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
  SystemChrome.setSystemUIOverlayStyle(_systemOverlayStyleFor(initialDark));
  final preloadedHosts = results[1];
  if (preloadedHosts is List<Map<String, dynamic>>) {
    GrassBagController.preloadedInitialHosts = preloadedHosts;
  }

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

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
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
    final glassOpticalStrength =
        ref.watch(appProvider.select((s) => s.glassOpticalStrength));
    _syncSystemOverlay(isDark);
    if (glassTier != GrassBagGlassTier.solid && !_liquidGlassInitialized) {
      _ensureLiquidGlassInitialized(tier: glassTier);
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
    final reduceSystemMotion =
        accessibility.disableAnimations || accessibility.reduceMotion;

    return GrassBagGlassTierScope(
      tier: glassTier,
      opticalStrength: glassOpticalStrength,
      child: LiquidGlassWidgets.wrap(
        brightnessResolver: Theme.maybeBrightnessOf,
        adaptiveQuality: glassTier == GrassBagGlassTier.liquid && !kIsWeb,
        adaptiveConfig: const GlassAdaptiveScopeConfig(
          initialQuality: GlassQuality.premium,
          maxQuality: GlassQuality.premium,
          minQuality: GlassQuality.standard,
          frostStep: true,
          targetFrameMs: 12,
        ),
        theme: GrassBagGlassConfig.themeDataFor(
          lightTokens,
          darkTokens,
          glassTier,
          opticalStrength: glassOpticalStrength,
        ),
        child: AnnotatedRegion<SystemUiOverlayStyle>(
          value: overlayStyle,
          child: MaterialApp(
            navigatorKey: grassBagNavigatorKey,
            title: 'GrassBag',
            debugShowCheckedModeBanner: false,
            theme: activeTheme,
            darkTheme: activeTheme,
            themeMode: isDark ? ThemeMode.dark : ThemeMode.light,
            themeAnimationDuration: reduceSystemMotion
                ? Duration.zero
                : const Duration(milliseconds: 220),
            themeAnimationCurve: Curves.easeOutCubic,
            builder: (context, child) {
              return GlassAccessibilityScope(
                child: Builder(
                  builder: (ctx) {
                    final a11y = GlassAccessibilityData.of(ctx);
                    final highContrast = MediaQuery.highContrastOf(ctx);
                    final forceSolid = highContrast || a11y.reduceTransparency;
                    final host = GrassBagGlobalToastHost(
                      child: child ?? const SizedBox.shrink(),
                    );
                    if (!forceSolid) return host;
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
    );
  }
}
